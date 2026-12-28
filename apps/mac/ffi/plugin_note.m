// Which plugin was at work when the app ended without meaning to. A small file says so while one is loaded, and the
// handler of a crash writes into it whose code was running. The next launch reads it: see `read_notes` in the app.
#include "plugins.h"
#include <dlfcn.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
#include <pthread.h>
#include <signal.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <sys/ucontext.h>
#include <unistd.h>

#define IMAGES 512
#define FRAMES 64

static int file = -1;
static char file_path[1024];
static char loading[64]; // main thread
static _Atomic bool is_loading;

// Code that came with a plugin, by where it lies. Only grows, and its count is written last.
static struct {
    uintptr_t from, to;
    char id[64];
} images[IMAGES];
static _Atomic uint32_t image_count;

static bool is_system(const char *path) { return strncmp(path, "/System/", 8) == 0 || strncmp(path, "/usr/lib/", 9) == 0; }

static void code_came(const struct mach_header *mh, intptr_t slide) {
    (void)slide;
    if (!atomic_load(&is_loading)) return;
    uint32_t n = atomic_load(&image_count);
    Dl_info of;
    unsigned long size = 0;
    if (n >= IMAGES || !dladdr(mh, &of) || !of.dli_fname || is_system(of.dli_fname) || !getsegmentdata((const struct mach_header_64 *)mh, "__TEXT", &size)) return;
    images[n].from = (uintptr_t)mh;
    images[n].to = (uintptr_t)mh + size;
    strlcpy(images[n].id, loading, sizeof images[n].id);
    atomic_store(&image_count, n + 1);
}

// From here on nothing may allocate or wait: it runs in the handler.
static void put_note(const char *how, const char *id) {
    size_t a = strnlen(how, 32), b = strnlen(id, 64);
    if (file < 0 || !b) return;
    pwrite(file, how, a, 0);
    pwrite(file, id, b, (off_t)a);
    ftruncate(file, (off_t)(a + b));
}

static const char *owner_of(uintptr_t pc) {
    pc &= 0x00007fffffffffff; // without a signature
    uint32_t n = atomic_load(&image_count);
    for (uint32_t i = 0; i < n; i++)
        if (pc >= images[i].from && pc < images[i].to) return images[i].id;
    return NULL;
}

static const char *blame(const ucontext_t *at) {
#if defined(__arm64__)
    uintptr_t pc = (uintptr_t)__darwin_arm_thread_state64_get_pc(at->uc_mcontext->__ss);
    uintptr_t fp = (uintptr_t)__darwin_arm_thread_state64_get_fp(at->uc_mcontext->__ss);
    uintptr_t lr = (uintptr_t)__darwin_arm_thread_state64_get_lr(at->uc_mcontext->__ss);
#else
    uintptr_t pc = at->uc_mcontext->__ss.__rip, fp = at->uc_mcontext->__ss.__rbp, lr = 0;
#endif
    const char *id = owner_of(pc);
    if (!id) id = owner_of(lr);
    pthread_t self = pthread_self();
    uintptr_t top = (uintptr_t)pthread_get_stackaddr_np(self), bottom = top - pthread_get_stacksize_np(self);
    for (int i = 0; !id && i < FRAMES && fp >= bottom && fp + 2 * sizeof(uintptr_t) <= top && fp % sizeof(uintptr_t) == 0; i++) {
        const uintptr_t *frame = (const uintptr_t *)fp;
        id = owner_of(frame[1]);
        if (frame[0] <= fp) break;
        fp = frame[0];
    }
    return id ? id : plugins_inside(self);
}

static void on_crash(int signal, siginfo_t *info, void *context) {
    const char *id = context ? blame(context) : NULL;
    if (id) put_note("running ", id);
#ifdef NO_CRASH_REPORTS // for the tests, which crash all the time
    kill(getpid(), SIGKILL);
#endif
    // One that was only sent, as by a failed check in a library, does not come again by itself.
    if (!info || info->si_code <= 0 || info->si_code == SI_USER) raise(signal);
    // The handler is gone by now, so that what went wrong happens again and the system makes its report.
}

void plugin_loading(const char *id) {
    if (id) {
        strlcpy(loading, id, sizeof loading);
        put_note("loading ", id);
    }
    atomic_store(&is_loading, id != NULL);
    if (!id && file >= 0) ftruncate(file, 0);
}

int32_t daw_plugin_note(const uint8_t *folder, size_t len) {
    if (file >= 0 || !len || len + 32 > sizeof file_path) return DAW_ERR_LIMIT;
    snprintf(file_path, sizeof file_path, "%.*s/%d", (int)len, (const char *)folder, getpid());
    file = open(file_path, O_RDWR | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
    if (file < 0) return errno;
    // Another instance that starts now leaves it alone.
    flock(file, LOCK_EX | LOCK_NB);
    static bool watched;
    if (!watched) {
        _dyld_register_func_for_add_image(code_came);
        const int ends[] = {SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGABRT, SIGTRAP};
        struct sigaction act = {.sa_sigaction = on_crash, .sa_flags = SA_SIGINFO | SA_RESETHAND};
        sigemptyset(&act.sa_mask);
        for (size_t i = 0; i < sizeof ends / sizeof *ends; i++) sigaction(ends[i], &act, NULL);
        watched = true;
    }
    return 0;
}

void plugin_note_close(void) {
    if (file < 0) return;
    close(file);
    file = -1;
    unlink(file_path);
}
