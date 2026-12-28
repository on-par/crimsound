// Several threads for the work of one block. The thread that renders hands out numbered jobs that do not depend on each
// other, takes jobs itself, and goes on once all are done. It takes no lock and makes no system call but to wake a helper
// that sleeps, and it only ever waits for a job that a helper is in the middle of: one that wakes up late finds nothing left.
//
// There are two pools. The live one's helpers are realtime threads that share the device's workgroup, so that the system
// runs them beside its audio thread. An export has one of its own, of ordinary threads, for as long as it takes.
#include "internal.h"
#include "host_time.h"
#include <mach/mach.h>
#include <mach/semaphore.h>
#include <mach/thread_policy.h>
#include <os/workgroup.h>
#include <pthread.h>
#include <stdio.h>
#include <sched.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <unistd.h>

#define STACK_BYTES (2u << 20) // plugins run on it
#define AWAKE_NS 30000         // that a helper looks for more before it sleeps: the next jobs of the block come soon
#define PATIENCE 4000          // looks at an ordinary thread that is not done yet before giving way to others
#define WORTH 0.08f            // of a block's time that its jobs take together, below which one thread does them
#define WORTH_OFFLINE 0.04f    // the same for an export, which does not mind the power
#define KEPT_BLOCKS 200        // for which the helpers stay in use after the last block that was worth it

typedef struct {
    struct Pool *pool;
    uint32_t ix; // from 1; 0 is the thread that renders
    pthread_t thread;
    semaphore_t sem;
    _Atomic bool asleep, ready;
    _Atomic uint32_t followed; // the change of workgroup it has taken part in
} Helper;

struct Pool {
    // The jobs handed out now: a number that rises with every set, how many there are, and the next to be taken. Being
    // one word, a helper that comes late cannot take a job of another set by mistake.
    _Atomic uint64_t ticket;
    _Atomic uint32_t left; // jobs not done yet
    PoolJob *job;
    void *ctx;
    _Atomic bool quits;
    bool realtime;
    uint32_t count;
    Helper helpers[POOL_MOST - 1];
};

static _Atomic(Pool *) live;
static Pool *offline; // the bounce's worker thread
static _Atomic uint32_t wish;
static _Thread_local uint32_t here;

// The device's workgroup, changed under the lock by the main thread and followed by helpers as they wake up.
static pthread_mutex_t group_lock = PTHREAD_MUTEX_INITIALIZER;
static os_workgroup_t group;
static uint64_t period_ns = 10666667;
static _Atomic uint32_t group_change;

// Since the last block began, and the busiest since they were asked for.
static _Atomic uint64_t busy_ns[POOL_MOST];
static _Atomic float loads[POOL_MOST];
static uint32_t kept; // audio thread only
static _Atomic uint64_t offline_ns; // that the jobs of an export's chunk took together
static uint32_t offline_kept;       // the bounce's worker thread

#define GET(x) atomic_load_explicit(&(x), memory_order_relaxed)

uint32_t pool_here(void) { return here; }

static uint64_t since(uint64_t begun) { return AudioConvertHostTimeToNanos(AudioGetCurrentHostTime() - begun); }

static bool has_jobs(const Pool *p) {
    uint64_t t = atomic_load(&p->ticket);
    return (t & 0xffff) < (t >> 16 & 0xffff);
}

static bool take(Pool *p, uint32_t *job) {
    uint64_t t = atomic_load_explicit(&p->ticket, memory_order_acquire);
    while ((t & 0xffff) < (t >> 16 & 0xffff))
        if (atomic_compare_exchange_weak_explicit(&p->ticket, &t, t + 1, memory_order_acq_rel, memory_order_acquire)) {
            *job = (uint32_t)(t & 0xffff);
            return true;
        }
    return false;
}

static void work_on(Pool *p, uint32_t ix) {
    uint32_t job;
    uint64_t begun = AudioGetCurrentHostTime();
    // `job` and `ctx` stay as they are until every job that was taken is done.
    while (take(p, &job)) {
        p->job(p->ctx, job);
        uint64_t now = AudioGetCurrentHostTime();
        atomic_fetch_add_explicit(p->realtime ? &busy_ns[ix] : &offline_ns, AudioConvertHostTimeToNanos(now - begun), memory_order_relaxed);
        begun = now;
        atomic_fetch_sub_explicit(&p->left, 1, memory_order_release);
    }
}

static void set_realtime(void) {
    pthread_mutex_lock(&group_lock);
    uint64_t period = AudioConvertNanosToHostTime(period_ns);
    pthread_mutex_unlock(&group_lock);
    thread_time_constraint_policy_data_t policy = {
        .period = (uint32_t)period, .computation = (uint32_t)(period / 2), .constraint = (uint32_t)period, .preemptible = 1,
    };
    kern_return_t r = thread_policy_set(pthread_mach_thread_np(pthread_self()), THREAD_TIME_CONSTRAINT_POLICY, (thread_policy_t)&policy, THREAD_TIME_CONSTRAINT_POLICY_COUNT);
    if (r != KERN_SUCCESS) daw_log("warn", "pool.realtime", r, "a helper of the audio thread runs as an ordinary one");
}

typedef struct {
    os_workgroup_t in;
    os_workgroup_join_token_s token;
} Membership;

// Between blocks, when the device has changed.
static void follow_group(Helper *h, Membership *m) {
    uint32_t change = atomic_load(&group_change);
    if (change == atomic_load(&h->followed)) return;
    if (m->in) os_workgroup_leave(m->in, &m->token);
    pthread_mutex_lock(&group_lock);
    m->in = group;
    pthread_mutex_unlock(&group_lock);
    if (m->in) {
        int err = os_workgroup_join(m->in, &m->token);
        if (err) {
            daw_log("warn", "pool.join", err, "a helper of the audio thread is not in the device's workgroup");
            m->in = nil;
        }
    }
    set_realtime();
    atomic_store(&h->followed, change);
}

static void *help(void *ctx) {
    Helper *h = ctx;
    Pool *p = h->pool;
    here = h->ix;
    pthread_setname_np(p->realtime ? "CrimSound audio helper" : "CrimSound export helper");
    engine_flush_denormals();
    buses_greet();
    if (p->realtime) {
        set_realtime();
        diag_helper(h->ix, true);
    }
    Membership member = {0};
    atomic_store(&h->ready, true);
    while (!atomic_load(&p->quits)) {
        if (p->realtime) follow_group(h, &member);
        if (has_jobs(p)) {
            if (p->realtime) work_on(p, h->ix);
            else @autoreleasepool { work_on(p, h->ix); }
        }
        for (uint64_t begun = AudioGetCurrentHostTime(); !has_jobs(p) && since(begun) < AWAKE_NS;) __builtin_arm_yield();
        if (has_jobs(p)) continue;
        // Said first and looked at once more after that, so that no jobs come unseen in between.
        atomic_store(&h->asleep, true);
        if ((has_jobs(p) || atomic_load(&p->quits)) && atomic_exchange(&h->asleep, false)) continue;
        semaphore_wait(h->sem);
    }
    if (p->realtime) diag_helper(h->ix, false);
    if (member.in) os_workgroup_leave(member.in, &member.token);
    return NULL;
}

static void wake(Helper *h) {
    if (atomic_exchange(&h->asleep, false)) semaphore_signal(h->sem);
}

void pool_run(Pool *p, PoolJob *job, void *ctx, uint32_t count) {
    if (!p || p->count == 0 || count < 2) {
        uint64_t begun = AudioGetCurrentHostTime();
        for (uint32_t i = 0; i < count; i++) job(ctx, i);
        // An export has the engine to itself: it is detached from the device.
        atomic_fetch_add_explicit(engine_detached() ? &offline_ns : &busy_ns[0], since(begun), memory_order_relaxed);
        return;
    }
    p->job = job;
    p->ctx = ctx;
    atomic_store_explicit(&p->left, count, memory_order_relaxed);
    uint64_t set = (atomic_load_explicit(&p->ticket, memory_order_relaxed) >> 32) + 1;
    atomic_store(&p->ticket, set << 32 | (uint64_t)count << 16);
    for (uint32_t i = 0; i < p->count && i + 1 < count; i++) wake(&p->helpers[i]);
    work_on(p, 0);
    for (uint32_t looks = 0; atomic_load_explicit(&p->left, memory_order_acquire) != 0; looks++) {
        if (!p->realtime && looks > PATIENCE) sched_yield();
        else __builtin_arm_yield();
    }
}

static void pool_free(Pool *p) {
    if (!p) return;
    atomic_store(&p->quits, true);
    for (uint32_t i = 0; i < p->count; i++) {
        wake(&p->helpers[i]);
        pthread_join(p->helpers[i].thread, NULL);
        semaphore_destroy(mach_task_self(), p->helpers[i].sem);
    }
    free(p);
}

// With fewer helpers than asked for if the system gives no more. NULL for a single thread.
static Pool *pool_new(uint32_t threads, bool realtime) {
    if (threads > POOL_MOST) threads = POOL_MOST;
    Pool *p = threads > 1 ? calloc(1, sizeof *p) : NULL;
    if (!p) return NULL;
    p->realtime = realtime;
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setstacksize(&attr, STACK_BYTES);
    if (!realtime) pthread_attr_set_qos_class_np(&attr, QOS_CLASS_USER_INITIATED, 0);
    for (uint32_t i = 0; i + 1 < threads; i++) {
        Helper *h = &p->helpers[i];
        h->pool = p;
        h->ix = i + 1;
        kern_return_t r = semaphore_create(mach_task_self(), &h->sem, SYNC_POLICY_FIFO, 0);
        int err = r == KERN_SUCCESS ? pthread_create(&h->thread, &attr, help, h) : r;
        if (err) {
            if (r == KERN_SUCCESS) semaphore_destroy(mach_task_self(), h->sem);
            daw_log("warn", "pool.start", err, "the mix is worked out on fewer threads");
            break;
        }
        p->count++;
        // One after the other: what they set up for themselves is shared until then.
        while (!atomic_load(&h->ready)) sched_yield();
    }
    pthread_attr_destroy(&attr);
    return p;
}

static uint32_t cores_named(const char *name) {
    int n = 0;
    size_t size = sizeof n;
    return sysctlbyname(name, &n, &size, NULL, 0) == 0 && n > 0 ? (uint32_t)n : 0;
}

static uint32_t within(uint32_t n) { return n < 1 ? 1 : n > POOL_MOST ? POOL_MOST : n; }

uint32_t daw_audio_most_cores(void) { return within(cores_named("hw.physicalcpu")); }

// The fast cores: a slow one would have the others wait for it at the end of every block.
uint32_t daw_audio_own_cores(void) {
    uint32_t fast = cores_named("hw.perflevel0.physicalcpu");
    return within(fast ? fast : cores_named("hw.physicalcpu"));
}

void daw_audio_set_cores(uint32_t cores) {
    uint32_t most = daw_audio_most_cores();
    atomic_store(&wish, cores > most ? most : cores);
    uint32_t threads = cores ? (cores > most ? most : cores) : daw_audio_own_cores();
    Pool *was = atomic_load(&live);
    if ((was ? was->count + 1 : 1) == threads) return;
    atomic_store(&live, NULL);
    if (was && !engine_wait_quiescent()) {
        atomic_store(&live, was);
        return;
    }
    pool_free(was);
    Pool *fresh = pool_new(threads, true);
    atomic_store(&live, fresh);
    char line[80];
    snprintf(line, sizeof line, "the mix is worked out on up to %u threads", fresh ? fresh->count + 1 : 1);
    daw_log("info", "pool.start", 0, line);
}

void pool_stop(void) {
    pool_free(atomic_exchange(&live, NULL));
    pool_end_offline();
    pool_set_group(NULL, 0);
}

void pool_begin_offline(void) {
    uint32_t cores = atomic_load(&wish);
    offline_kept = 0;
    // Nothing waits for an export, so that takes what there is.
    offline = pool_new(cores ? cores : daw_audio_most_cores(), false);
}

void pool_end_offline(void) {
    pool_free(offline);
    offline = NULL;
}

void pool_set_group(void *workgroup, double block_seconds) {
    pthread_mutex_lock(&group_lock);
    group = (__bridge os_workgroup_t)workgroup;
    if (block_seconds > 0) period_ns = (uint64_t)(block_seconds * 1e9);
    pthread_mutex_unlock(&group_lock);
    uint32_t change = atomic_fetch_add(&group_change, 1) + 1;
    Pool *p = atomic_load(&live);
    for (uint32_t i = 0; p && i < p->count; i++) {
        for (int k = 0; k < 500 && atomic_load(&p->helpers[i].followed) != change; k++) {
            wake(&p->helpers[i]);
            usleep(1000);
        }
    }
}

Pool *pool_now(bool is_offline) {
    if (is_offline) { // asked for once a chunk
        const uint64_t worth = (uint64_t)(WORTH_OFFLINE * CHUNK * 1e9 / DAW_SAMPLE_RATE);
        if (atomic_exchange_explicit(&offline_ns, 0, memory_order_relaxed) > worth) offline_kept = KEPT_BLOCKS;
        else if (offline_kept) offline_kept--;
        return offline_kept ? offline : NULL;
    }
    return kept ? atomic_load_explicit(&live, memory_order_acquire) : NULL;
}

// A small session stays on one thread: waking others would cost more power than it saves time.
void pool_end_block(uint64_t ns, double block_ns) {
    if (block_ns <= 0) return;
    float all = 0;
    for (uint32_t i = 0; i < POOL_MOST; i++) {
        uint64_t busy = atomic_exchange_explicit(&busy_ns[i], 0, memory_order_relaxed);
        all += (float)((double)busy / block_ns);
        float load = (float)((double)(i ? busy : ns) / block_ns);
        if (load > GET(loads[i])) atomic_store_explicit(&loads[i], load, memory_order_relaxed);
    }
    if (all > WORTH) kept = KEPT_BLOCKS;
    else if (kept) kept--;
}

uint32_t daw_audio_take_loads(float *out, size_t cap) {
    Pool *p = atomic_load(&live);
    uint32_t n = p ? p->count + 1 : 1;
    for (uint32_t i = 0; i < POOL_MOST; i++) {
        float load = atomic_exchange(&loads[i], 0.0f);
        if (i < cap) out[i] = i < n ? load : 0;
    }
    return n;
}
