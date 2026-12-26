// The helper's end of CrimSound's socket: one connection, one question at a time, and never waiting longer than it is
// told to. What the lines say is none of its business.
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pwd.h>
#include <signal.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

// What cmp_ask gives instead of a length. Only after UNSENT is it certain that the app has not read the line.
enum { UNSENT = -1, LOST = -2, LATE = -3, LONG = -4 };

static int fd = -1;

void cmp_close(void) {
    if (fd >= 0) close(fd);
    fd = -1;
}

// Where the app has its socket. CFFIXED_USER_HOME moves the app's folders in tests, and so this.
int64_t cmp_place(uint8_t *out, size_t cap) {
    static const char below[] = "/Library/Application Support/CrimSound/mcp/gate.sock";
    signal(SIGPIPE, SIG_IGN); // whoever reads the output may be gone
    const char *home = getenv("CFFIXED_USER_HOME");
    if (!home || !*home) {
        struct passwd *me = getpwuid(geteuid());
        home = me ? me->pw_dir : NULL;
    }
    size_t len = home ? strlen(home) : 0;
    if (len == 0 || len + sizeof below - 1 > cap) return -1;
    memcpy(out, home, len);
    memcpy(out + len, below, sizeof below - 1);
    return (int64_t)(len + sizeof below - 1);
}

// 0, or errno.
int32_t cmp_open(const uint8_t *path, size_t len) {
    struct sockaddr_un at = {.sun_family = AF_UNIX};
    cmp_close();
    if (len == 0 || len >= sizeof at.sun_path || memchr(path, 0, len)) return ENAMETOOLONG;
    memcpy(at.sun_path, path, len);
    fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return errno;
    int yes = 1;
    uid_t uid = (uid_t)-1;
    gid_t gid;
    int status = 0;
    if (connect(fd, (struct sockaddr *)&at, sizeof at) != 0) status = errno;
    // Nobody else's program gets to answer for the app.
    else if (getpeereid(fd, &uid, &gid) != 0 || uid != geteuid()) status = EPERM;
    else if (fcntl(fd, F_SETFL, O_NONBLOCK) != 0 || fcntl(fd, F_SETFD, FD_CLOEXEC) != 0 || setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof yes) != 0) status = errno;
    if (status != 0) cmp_close();
    return status;
}

static uint64_t now_ms(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000; }

static int64_t give_up(int64_t why) {
    cmp_close();
    return why;
}

// Sends a line and waits for the one that answers it. Whatever goes wrong ends the connection, so that no late answer
// is ever taken for that to another question.
int64_t cmp_ask(const uint8_t *line, size_t len, uint32_t ms, uint8_t *out, size_t cap) {
    if (fd < 0) return UNSENT;
    // Nothing comes unasked, so if there is something it is the end: the app was closed or has turned the server off.
    struct pollfd p = {.fd = fd, .events = POLLIN};
    if (poll(&p, 1, 0) != 0) return give_up(UNSENT);
    uint64_t until = now_ms() + ms;
    size_t sent = 0, got = 0;
    while (sent < len + 1) {
        ssize_t n = sent < len ? write(fd, line + sent, len - sent) : write(fd, "\n", 1);
        if (n > 0) {
            sent += (size_t)n;
            continue;
        }
        // Without its end no line counts.
        if (errno != EAGAIN && errno != EINTR) return give_up(UNSENT);
        uint64_t now = now_ms();
        p.events = POLLOUT;
        if (now >= until || poll(&p, 1, (int)(until - now)) == 0) return give_up(LATE);
    }
    p.events = POLLIN;
    for (;;) {
        if (got == cap) return give_up(LONG);
        ssize_t n = read(fd, out + got, cap - got);
        if (n > 0) {
            uint8_t *end = memchr(out + got, '\n', (size_t)n);
            got += (size_t)n;
            if (!end) continue;
            // More than was asked for.
            if (end != out + got - 1) return give_up(LOST);
            return end - out;
        }
        if (n == 0 || (errno != EAGAIN && errno != EINTR)) return give_up(LOST);
        uint64_t now = now_ms();
        if (now >= until || poll(&p, 1, (int)(until - now)) == 0) return give_up(LATE);
    }
}
