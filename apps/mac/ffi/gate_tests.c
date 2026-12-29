// Tests of gate.m: apps/mac/scripts/test-gate.sh builds and runs them. They are not in the app.
#undef getpeereid
#include "daw_mac.h"
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

#define LINE 262144
static atomic_int wakes, strangers;

void app_wake_ui(void) { atomic_fetch_add(&wakes, 1); }
void daw_log(const char *level, const char *op, int32_t status, const char *detail) { (void)level, (void)op, (void)status, (void)detail; }
int test_peer(int fd, uid_t *uid, gid_t *gid) {
    int status = getpeereid(fd, uid, gid);
    if (atomic_load(&strangers)) *uid += 1;
    return status;
}

static int failed;
#define CHECK(x) do { if (!(x)) { fprintf(stderr, "gate_tests.c:%d: %s\n", __LINE__, #x); failed = 1; } } while (0)

static char dir[80], sock[100];
static uint8_t room[LINE];

static int32_t start(const char *path) { return daw_gate_start((const uint8_t *)path, strlen(path)); }

static int knock(void) {
    struct sockaddr_un at = {.sun_family = AF_UNIX};
    strlcpy(at.sun_path, sock, sizeof at.sun_path);
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (connect(fd, (struct sockaddr *)&at, sizeof at) == 0) return fd;
    close(fd);
    return -1;
}

static void put(int fd, const char *text) { CHECK(write(fd, text, strlen(text)) == (ssize_t)strlen(text)); }

// The next note, waiting for up to 3 seconds. 0 if none came.
static int64_t next(uint32_t *link, uint32_t *first) {
    for (int i = 0; i < 300; i++) {
        int64_t n = daw_gate_next(link, first, room, sizeof room);
        if (n != 0) return n;
        usleep(10000);
    }
    return 0;
}

// What arrives at `fd` within 3 seconds: its length, 0 after a hang-up, or -1.
static ssize_t hear(int fd, char *out, size_t cap) {
    struct pollfd p = {.fd = fd, .events = POLLIN};
    if (poll(&p, 1, 3000) <= 0) return -1;
    ssize_t n = read(fd, out, cap - 1);
    out[n > 0 ? n : 0] = 0;
    return n < 0 ? 0 : n;
}

static uint32_t clients(void) { uint32_t n = 0; daw_gate_state(&n); return n; }
static mode_t mode(const char *path) { struct stat st; return lstat(path, &st) == 0 ? st.st_mode & 07777 : 0xffff; }
static bool there(const char *path) { struct stat st; return lstat(path, &st) == 0; }

static void folders(void) {
    char other[100], file[100];
    snprintf(other, sizeof other, "%s-real", dir);
    // A link in the folder's place.
    mkdir(other, 0700);
    symlink(other, dir);
    CHECK(start(sock) == DAW_ERR_GATE_FOLDER);
    unlink(dir);
    // A file there.
    close(open(dir, O_CREAT | O_WRONLY, 0600));
    CHECK(start(sock) == DAW_ERR_GATE_FOLDER);
    unlink(dir);
    // A folder of another user.
    CHECK(start("/usr/gate.sock") == DAW_ERR_GATE_FOLDER);
    CHECK(start("/no/such/place/gate.sock") == ENOENT);
    // Paths that cannot be.
    char long_path[200] = "/tmp/";
    memset(long_path + 5, 'a', 99);
    CHECK(start(long_path) == DAW_ERR_GATE_PATH);
    CHECK(start("") == DAW_ERR_GATE_PATH && start("gate.sock") == DAW_ERR_GATE_PATH && start("/gate.sock") == DAW_ERR_GATE_PATH && start("/tmp/") == DAW_ERR_GATE_PATH);
    CHECK(daw_gate_start((const uint8_t *)"/tmp/a\0b/c", 10) == DAW_ERR_GATE_PATH);
    uint32_t n;
    CHECK(daw_gate_state(&n) == DAW_GATE_OFF && !there(dir));
    // Something in the socket's place that is none stays.
    mkdir(dir, 0755);
    close(open(sock, O_CREAT | O_WRONLY, 0600));
    CHECK(start(sock) == DAW_ERR_GATE_FOLDER && there(sock));
    unlink(sock);
    snprintf(file, sizeof file, "%s/keep", other);
    close(open(file, O_CREAT | O_WRONLY, 0600));
    symlink(file, sock);
    CHECK(start(sock) == DAW_ERR_GATE_FOLDER && there(file));
    unlink(sock);
    // Its own folder is closed to others, even if it was open.
    CHECK(start(sock) == 0 && mode(dir) == 0700 && mode(sock) == 0600);
    daw_gate_stop();
    CHECK(!there(sock));
}

static void stale(void) {
    // One that nobody answers on is taken away.
    struct sockaddr_un at = {.sun_family = AF_UNIX};
    strlcpy(at.sun_path, sock, sizeof at.sun_path);
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    CHECK(bind(fd, (struct sockaddr *)&at, sizeof at) == 0);
    close(fd);
    CHECK(there(sock) && start(sock) == 0);
    daw_gate_stop();
    // One that is answered stays.
    fd = socket(AF_UNIX, SOCK_STREAM, 0);
    CHECK(bind(fd, (struct sockaddr *)&at, sizeof at) == 0 && listen(fd, 4) == 0);
    CHECK(start(sock) == DAW_ERR_GATE_TAKEN && there(sock));
    close(fd);
    unlink(sock);
    // Another app has the folder.
    int lock = open(dir, O_RDONLY);
    CHECK(flock(lock, LOCK_EX | LOCK_NB) == 0 && start(sock) == DAW_ERR_GATE_TAKEN);
    close(lock);
}

static void talking(void) {
    char got[200];
    uint32_t link = 0, first = 0, again = 0;
    CHECK(start(sock) == 0);
    int fd = knock();
    CHECK(fd >= 0 && clients() == 0);
    put(fd, "hel");
    usleep(30000);
    put(fd, "lo\r\n\n\r\nsecond\nthi");
    CHECK(next(&link, &first) == 5 && first == 1 && memcmp(room, "hello", 5) == 0 && link != 0);
    CHECK(next(&again, &first) == 6 && first == 0 && again == link && clients() == 1);
    daw_gate_send(link, (const uint8_t *)"answer", 6);
    CHECK(hear(fd, got, sizeof got) == 7 && strcmp(got, "answer\n") == 0);
    daw_gate_send(link + 100, (const uint8_t *)"lost", 4);
    daw_gate_send(link, (const uint8_t *)"last", 4);
    daw_gate_close(link);
    CHECK(hear(fd, got, sizeof got) == 5 && hear(fd, got, sizeof got) == 0);
    CHECK(next(&again, &first) == -1 && again == link && clients() == 0);
    close(fd);
    // A new one is somebody else.
    fd = knock();
    put(fd, "x\n");
    CHECK(next(&again, &first) == 1 && first == 1 && again != link);
    // What it still wanted goes with it.
    put(fd, "y\nz\n");
    close(fd);
    for (int i = 0; i < 300 && clients() > 0; i++) usleep(10000);
    CHECK(next(&link, &first) == -1 && link == again && daw_gate_next(&link, &first, room, sizeof room) == 0);
    daw_gate_stop();
}

static void strange(void) {
    char got[10];
    uint32_t link, first;
    CHECK(start(sock) == 0);
    atomic_store(&strangers, 1);
    int fd = knock();
    signal(SIGPIPE, SIG_IGN);
    (void)!write(fd, "let me in\n", 10);
    CHECK(hear(fd, got, sizeof got) == 0 && clients() == 0 && daw_gate_next(&link, &first, room, sizeof room) == 0);
    close(fd);
    atomic_store(&strangers, 0);
    daw_gate_stop();
}

static void limits(void) {
    char got[10];
    uint32_t link, first;
    CHECK(start(sock) == 0);
    // Eight, and no more.
    int fds[9];
    for (int i = 0; i < 8; i++) {
        fds[i] = knock();
        put(fds[i], "hello\n");
        CHECK(next(&link, &first) == 5);
    }
    CHECK(clients() == 8);
    fds[8] = knock();
    CHECK(hear(fds[8], got, sizeof got) == 0 && clients() == 8);
    for (int i = 0; i < 9; i++) close(fds[i]);
    for (int i = 0; i < 8; i++) CHECK(next(&link, &first) == -1);
    // The longest line, and one byte more.
    static char line[LINE + 2];
    memset(line, 'a', sizeof line);
    for (int more = 0; more < 2; more++) {
        int fd = knock();
        line[LINE + more] = '\n';
        (void)!write(fd, line, LINE + 1 + (size_t)more);
        line[LINE + more] = 'a';
        if (!more) CHECK(next(&link, &first) == LINE);
        else CHECK(hear(fd, got, sizeof got) == 0);
        close(fd);
        if (!more) CHECK(next(&link, &first) == -1);
    }
    // One that never ends.
    int fd = knock();
    size_t sent = 0;
    for (ssize_t n; sent < 64 << 20 && (n = write(fd, line, LINE)) > 0;) sent += (size_t)n;
    CHECK(sent < 2 << 20 && hear(fd, got, sizeof got) == 0);
    close(fd);
    // 64 lines may wait, and not 65.
    fd = knock();
    for (int i = 0; i < 64; i++) put(fd, "a\n");
    usleep(100000);
    CHECK(clients() == 1);
    put(fd, "a\n");
    CHECK(hear(fd, got, sizeof got) == 0 && next(&link, &first) == -1 && daw_gate_next(&link, &first, room, sizeof room) == 0);
    close(fd);
    // One that never reads its answers.
    fd = knock();
    put(fd, "a\n");
    CHECK(next(&link, &first) == 1);
    for (int i = 0; i < 40; i++) daw_gate_send(link, (const uint8_t *)line, LINE);
    CHECK(next(&link, &first) == -1 && clients() == 0);
    close(fd);
    daw_gate_stop();
}

static void stopping(void) {
    char got[10];
    CHECK(start(sock) == 0 && start(sock) == 0);
    int fd = knock();
    put(fd, "a\n");
    usleep(50000);
    daw_gate_stop();
    CHECK(hear(fd, got, sizeof got) == 0 && !there(sock) && knock() == -1 && clients() == 0);
    uint32_t link, first;
    CHECK(daw_gate_next(&link, &first, room, sizeof room) == 0);
    close(fd);
    daw_gate_stop();
    // Turned on and off quickly, and somebody else's file in its place stays.
    for (int i = 0; i < 50; i++) { CHECK(start(sock) == 0); fd = knock(); daw_gate_stop(); close(fd); }
    CHECK(start(sock) == 0);
    unlink(sock);
    close(open(sock, O_CREAT | O_WRONLY, 0600));
    daw_gate_stop();
    CHECK(there(sock));
    unlink(sock);
    CHECK(atomic_load(&wakes) > 0);
}

int main(int argc, char **argv) {
    alarm(60);
    if (argc < 2) return 2;
    snprintf(dir, sizeof dir, "%s", argv[1]);
    snprintf(sock, sizeof sock, "%s/gate.sock", dir);
    folders();
    stale();
    talking();
    strange();
    limits();
    stopping();
    puts(failed ? "gate: FAILED" : "gate: ok");
    return failed;
}
