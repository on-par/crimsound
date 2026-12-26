// The MCP server's door: a Unix socket in the user's own folder, for programs on this Mac that this user runs. It has no
// address on any network. What the lines say is none of its business.
//
// Who gets in:
// - The socket's folder belongs to the user, is no link and is closed to everyone else (0700), and so is the socket (0600).
// - Of every connection the system is asked whose it is, and one of another user is closed before a byte of it is read.
// - The socket is there only between daw_gate_start and daw_gate_stop, or until the app ends.
//
// One thread serves all connections and never waits for one of them. It and the UI thread share what is behind `gate`,
// and hold it only while they copy. The folder is locked while the socket is there, so of two apps only one has it, and
// neither can take a socket away that the other has just made.
#include "mac.h"
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <poll.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

void app_wake_ui(void); // window.m

enum {
    MOST_LINKS = 8,
    MOST_LINE = 262144,     // bytes, without its end
    MOST_WAITING = 64,      // lines of one connection that the app has not taken yet
    MOST_UNSENT = 4 << 20,  // bytes of answers that nobody reads
    HELLO_MS = 10000,       // for the first line
    PIECE = 65536,
};

typedef struct {
    int fd; // -1 if there is none
    uint32_t id;
    uint8_t *in, *out;
    size_t in_len, out_len, out_at;
    uint32_t waiting;
    bool said, closing;
    uint64_t since;
} Link;

typedef struct Note {
    struct Note *next;
    uint32_t link;
    bool first, gone;
    size_t len;
    uint8_t text[];
} Note;

static pthread_mutex_t gate = PTHREAD_MUTEX_INITIALIZER;
static Link links[MOST_LINKS];
static Note *notes, **notes_end = &notes;
static uint32_t last_id;
static bool stops;

// Of the UI thread. The other one reads them while it runs.
static pthread_t server;
static bool on;
static int listener = -1, folder = -1, wakes[2] = {-1, -1};
static char place[sizeof((struct sockaddr_un *)0)->sun_path];
static struct stat made;

static uint64_t now_ms(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000; }

static void shut(int *fd) {
    if (*fd >= 0) close(*fd);
    *fd = -1;
}

static bool set_up(int fd) {
    int yes = 1;
    return fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 && fcntl(fd, F_SETFL, O_NONBLOCK) == 0 && setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof yes) == 0;
}

// Behind `gate`

static bool add_note(uint32_t link, const uint8_t *text, size_t len, bool first, bool gone) {
    Note *n = malloc(sizeof *n + len);
    if (!n) return false;
    *n = (Note){.link = link, .first = first, .gone = gone, .len = len};
    if (len) memcpy(n->text, text, len);
    *notes_end = n;
    notes_end = &n->next;
    return true;
}

// What a connection still wanted is no longer wanted: nobody would hear of it.
static void drop_link(Link *l) {
    if (l->fd < 0) return;
    shut(&l->fd);
    free(l->in);
    free(l->out);
    l->in = l->out = NULL;
    for (Note **at = &notes; *at;) {
        Note *n = *at;
        if (n->link != l->id) {
            at = &n->next;
            continue;
        }
        *at = n->next;
        free(n);
    }
    notes_end = &notes;
    while (*notes_end) notes_end = &(*notes_end)->next;
    if (l->said) add_note(l->id, NULL, 0, false, true);
}

// False if the connection has to go.
static bool take_lines(Link *l, size_t fresh) {
    size_t from = 0;
    for (size_t i = l->in_len - fresh; i < l->in_len; i++) {
        if (l->in[i] != '\n') continue;
        size_t len = i - from;
        if (len > 0 && l->in[from + len - 1] == '\r') len--;
        if (len > MOST_LINE) return false;
        if (len > 0 && !l->closing) {
            if (l->waiting == MOST_WAITING || !add_note(l->id, l->in + from, len, !l->said, false)) return false;
            l->waiting++;
            l->said = true;
        }
        from = i + 1;
    }
    memmove(l->in, l->in + from, l->in_len - from);
    l->in_len -= from;
    return l->in_len <= MOST_LINE + 1;
}

static bool read_link(Link *l) {
    // Room for the longest line, its end, and as much again as is read at once.
    ssize_t n = read(l->fd, l->in + l->in_len, PIECE);
    if (n == 0) return false;
    if (n < 0) return errno == EAGAIN || errno == EINTR;
    l->in_len += (size_t)n;
    return take_lines(l, (size_t)n);
}

static bool write_link(Link *l) {
    while (l->out_at < l->out_len) {
        ssize_t n = write(l->fd, l->out + l->out_at, l->out_len - l->out_at);
        if (n < 0) return errno == EAGAIN || errno == EINTR;
        l->out_at += (size_t)n;
    }
    free(l->out);
    l->out = NULL;
    l->out_at = l->out_len = 0;
    return !l->closing;
}

// The thread

static void admit(void) {
    for (;;) {
        int fd = accept(listener, NULL, NULL);
        if (fd < 0) {
            // It would be told of the same one again and again.
            if (errno == EMFILE || errno == ENFILE) poll(NULL, 0, 200);
            return;
        }
        uid_t uid = (uid_t)-1;
        gid_t gid = (gid_t)-1;
        bool known = getpeereid(fd, &uid, &gid) == 0;
        if (!known || uid != geteuid()) {
            if (known) daw_log("warn", "gate.admit", EPERM, "a program of another user was turned away");
            close(fd);
            continue;
        }
        pthread_mutex_lock(&gate);
        Link *l = NULL;
        for (int i = 0; i < MOST_LINKS && !l; i++) if (links[i].fd < 0) l = &links[i];
        uint8_t *in = l && set_up(fd) ? malloc(MOST_LINE + 2 + PIECE) : NULL;
        if (in) {
            if (++last_id == 0) last_id = 1;
            *l = (Link){.fd = fd, .id = last_id, .in = in, .since = now_ms()};
        }
        pthread_mutex_unlock(&gate);
        if (!in) close(fd);
    }
}

static void *serve(void *unused) {
    (void)unused;
    pthread_setname_np("daw.gate");
    uint32_t heard = 0;
    for (;;) {
        struct pollfd at[2 + MOST_LINKS];
        uint32_t ids[MOST_LINKS];
        at[0] = (struct pollfd){.fd = wakes[0], .events = POLLIN};
        at[1] = (struct pollfd){.fd = listener, .events = POLLIN};
        int wait = -1;
        pthread_mutex_lock(&gate);
        bool ends = stops;
        for (int i = 0; i < MOST_LINKS; i++) {
            Link *l = &links[i];
            ids[i] = l->id;
            at[2 + i] = (struct pollfd){.fd = l->fd, .events = (short)(POLLIN | (l->out || l->closing ? POLLOUT : 0))};
            if (l->fd >= 0 && !l->said) wait = 1000;
        }
        pthread_mutex_unlock(&gate);
        if (ends) return NULL;
        if (poll(at, 2 + MOST_LINKS, wait) < 0 && errno != EINTR) {
            daw_log("error", "gate.poll", errno, "the MCP server stopped");
            return NULL;
        }
        uint8_t skip[64];
        if (at[0].revents) while (read(wakes[0], skip, sizeof skip) > 0) {}
        pthread_mutex_lock(&gate);
        bool news = false;
        uint64_t now = now_ms();
        for (int i = 0; i < MOST_LINKS; i++) {
            Link *l = &links[i];
            if (l->fd < 0 || l->id != ids[i]) continue;
            Note **before = notes_end;
            short seen = at[2 + i].revents;
            bool stays = (l->said || now - l->since < HELLO_MS) && !(seen & (POLLERR | POLLNVAL));
            // Also after a hang-up: until read says that nothing is left.
            if (stays && (seen & (POLLIN | POLLHUP))) stays = read_link(l);
            if (stays && (l->out || l->closing)) stays = write_link(l);
            if (!stays) drop_link(l);
            news = news || notes_end != before || !stays;
        }
        pthread_mutex_unlock(&gate);
        if (at[1].revents) admit();
        uint32_t clients = 0;
        pthread_mutex_lock(&gate);
        for (int i = 0; i < MOST_LINKS; i++) if (links[i].fd >= 0 && links[i].said) clients++;
        pthread_mutex_unlock(&gate);
        if (news || clients != heard) app_wake_ui();
        heard = clients;
    }
}

static void nudge(void) {
    uint8_t one = 1;
    // A full pipe wakes it as well.
    if (wakes[1] >= 0) (void)!write(wakes[1], &one, 1);
}

// Starting and stopping, on the UI thread

// The folder, opened and locked, or a DAW_ERR_* or errno below 0.
static int own_folder(const char *path) {
    if (mkdir(path, 0700) != 0 && errno != EEXIST) return -errno;
    int fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return errno == ELOOP || errno == ENOTDIR ? DAW_ERR_GATE_FOLDER : -errno;
    struct stat st;
    int32_t status = 0;
    if (fstat(fd, &st) != 0 || st.st_uid != geteuid()) status = DAW_ERR_GATE_FOLDER;
    else if (flock(fd, LOCK_EX | LOCK_NB) != 0) status = DAW_ERR_GATE_TAKEN;
    else if ((st.st_mode & 07777) != 0700 && fchmod(fd, 0700) != 0) status = DAW_ERR_GATE_FOLDER;
    if (status == 0) return fd;
    close(fd);
    return status;
}

// Takes a socket away that an app left behind which did not end well. One that is answered stays, and so does whatever
// is no socket of this user.
static int32_t clear_place(const struct sockaddr_un *at) {
    struct stat st;
    if (lstat(at->sun_path, &st) != 0) return errno == ENOENT ? 0 : errno;
    if (!S_ISSOCK(st.st_mode) || st.st_uid != geteuid()) return DAW_ERR_GATE_FOLDER;
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return errno;
    int failed = !set_up(fd) ? errno : connect(fd, (const struct sockaddr *)at, sizeof *at) != 0 ? errno : 0;
    close(fd);
    if (failed != ECONNREFUSED) return DAW_ERR_GATE_TAKEN;
    return unlink(at->sun_path) == 0 ? 0 : errno;
}

static int32_t open_gate(const uint8_t *path, size_t len) {
    struct sockaddr_un at = {.sun_family = AF_UNIX};
    if (len == 0 || len >= sizeof at.sun_path || memchr(path, 0, len) || path[0] != '/') return DAW_ERR_GATE_PATH;
    memcpy(at.sun_path, path, len);
    char dir[sizeof at.sun_path];
    memcpy(dir, at.sun_path, sizeof dir);
    char *cut = strrchr(dir, '/');
    if (cut == dir || cut[1] == 0) return DAW_ERR_GATE_PATH;
    *cut = 0;
    folder = own_folder(dir);
    if (folder < 0) {
        int32_t status = folder;
        folder = -1;
        return status <= DAW_ERR_GATE_FOLDER ? status : -status;
    }
    int32_t status = clear_place(&at);
    if (status != 0) return status;
    listener = socket(AF_UNIX, SOCK_STREAM, 0);
    if (listener < 0 || !set_up(listener) || bind(listener, (struct sockaddr *)&at, sizeof at) != 0) return errno;
    memcpy(place, at.sun_path, sizeof place);
    // Nobody can connect before it listens, and the folder is closed to others anyway.
    if (chmod(place, 0600) != 0 || lstat(place, &made) != 0 || listen(listener, 16) != 0) return errno;
    if (pipe(wakes) != 0) return errno;
    for (int i = 0; i < 2; i++) if (fcntl(wakes[i], F_SETFD, FD_CLOEXEC) != 0 || fcntl(wakes[i], F_SETFL, O_NONBLOCK) != 0) return errno;
    for (int i = 0; i < MOST_LINKS; i++) links[i] = (Link){.fd = -1};
    stops = false;
    return pthread_create(&server, NULL, serve, NULL);
}

static void clean_up(void) {
    struct stat st;
    // Only its own: somebody may have put something else there.
    if (place[0] && lstat(place, &st) == 0 && st.st_ino == made.st_ino && st.st_dev == made.st_dev) unlink(place);
    memset(place, 0, sizeof place);
    memset(&made, 0, sizeof made);
    shut(&listener);
    shut(&wakes[0]);
    shut(&wakes[1]);
    shut(&folder); // and with it the lock
}

int32_t daw_gate_start(const uint8_t *path, size_t len) {
    static bool asked;
    if (on) return 0;
    // However the app ends, unless it is killed.
    if (!asked) atexit(daw_gate_stop);
    asked = true;
    int32_t status = open_gate(path, len);
    if (status != 0) clean_up();
    on = status == 0;
    daw_log(on ? "info" : "warn", "gate.start", status, on ? "the MCP server listens" : "the MCP server cannot listen");
    return status;
}

void daw_gate_stop(void) {
    if (!on) return;
    on = false;
    pthread_mutex_lock(&gate);
    stops = true;
    pthread_mutex_unlock(&gate);
    nudge();
    pthread_join(server, NULL);
    for (int i = 0; i < MOST_LINKS; i++) drop_link(&links[i]);
    while (notes) {
        Note *n = notes;
        notes = n->next;
        free(n);
    }
    notes_end = &notes;
    clean_up();
    daw_log("info", "gate.stop", 0, "the MCP server is off");
}

int32_t daw_gate_state(uint32_t *clients) {
    *clients = 0;
    if (!on) return DAW_GATE_OFF;
    pthread_mutex_lock(&gate);
    for (int i = 0; i < MOST_LINKS; i++) if (links[i].fd >= 0 && links[i].said) (*clients)++;
    pthread_mutex_unlock(&gate);
    return DAW_GATE_ON;
}

int64_t daw_gate_next(uint32_t *link, uint32_t *first, uint8_t *out, size_t cap) {
    pthread_mutex_lock(&gate);
    Note *n = notes;
    if (n) {
        notes = n->next;
        if (!notes) notes_end = &notes;
        for (int i = 0; i < MOST_LINKS; i++) if (links[i].fd >= 0 && links[i].id == n->link && links[i].waiting > 0) links[i].waiting--;
    }
    pthread_mutex_unlock(&gate);
    if (!n) return 0;
    *link = n->link;
    *first = n->first;
    // MOST_LINE is what the app has room for.
    int64_t len = n->gone || n->len > cap ? -1 : (int64_t)n->len;
    if (len > 0) memcpy(out, n->text, n->len);
    free(n);
    return len;
}

void daw_gate_send(uint32_t link, const uint8_t *text, size_t len) {
    pthread_mutex_lock(&gate);
    for (int i = 0; i < MOST_LINKS; i++) {
        Link *l = &links[i];
        if (l->fd < 0 || l->id != link || l->closing) continue;
        size_t left = l->out_len - l->out_at;
        uint8_t *all = left + len + 1 <= MOST_UNSENT ? malloc(left + len + 1) : NULL;
        if (!all) {
            drop_link(l);
            break;
        }
        if (left) memcpy(all, l->out + l->out_at, left);
        if (len) memcpy(all + left, text, len);
        all[left + len] = '\n';
        free(l->out);
        l->out = all;
        l->out_at = 0;
        l->out_len = left + len + 1;
    }
    pthread_mutex_unlock(&gate);
    nudge();
}

void daw_gate_close(uint32_t link) {
    pthread_mutex_lock(&gate);
    for (int i = 0; i < MOST_LINKS; i++) if (links[i].fd >= 0 && links[i].id == link) links[i].closing = true;
    pthread_mutex_unlock(&gate);
    nudge();
}

int64_t daw_gate_helper(uint8_t *out, size_t cap) {
    char path[PATH_MAX], real[PATH_MAX];
    uint32_t size = sizeof path;
    if (_NSGetExecutablePath(path, &size) != 0 || !realpath(path, real)) return 0;
    static const char name[] = "crimsound-mcp";
    size_t len = (size_t)(strrchr(real, '/') + 1 - real);
    if (len + sizeof name - 1 > cap) return 0;
    memcpy(out, real, len);
    memcpy(out + len, name, sizeof name - 1);
    return (int64_t)(len + sizeof name - 1);
}
