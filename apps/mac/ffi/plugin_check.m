// Has a plugin tried where it can do no harm: by crimsound-plugin-check, a program of its own beside this one, whose code is
// in ../checker. If it crashes or does not come to an end, the app only hears of it.
//
// It must never be this program that is started. Once it was, took itself for the app and started more of its kind.
#include "plugins.h"
#include "vst3_host.h"
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <signal.h>
#include <spawn.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

void app_wake_ui(void); // window.m
extern char **environ;

// Marks the checkers. Whatever has it in its environment starts none.
#define CHECK_ENV "CRIMSOUND_CHECKING"
#ifndef MOST_CHECKS
#define MOST_CHECKS 500   // in all, until the app is started again
#endif
#define CHECKER "crimsound-plugin-check"
#define CHECKS 4          // at once
#ifndef CHECK_SECONDS
#define CHECK_SECONDS 30  // after which a plugin counts as hung
#endif
#define MOST_REPORT (4 * 1024 * 1024)

// The app's side

typedef struct {
    pid_t pid; // 0 while it is free
    int fd;
    uint32_t ticket;
    uint64_t until_ms;
    bool hung, done;
    int32_t verdict;
    CFMutableDataRef text;
} Check;

static Check checks[CHECKS];
static uint32_t tickets;

static void read_report(Check *c) {
    uint8_t part[4096];
    ssize_t n;
    while ((n = read(c->fd, part, sizeof part)) > 0 || (n < 0 && errno == EINTR))
        if (n > 0 && CFDataGetLength(c->text) < MOST_REPORT) CFDataAppendBytes(c->text, part, n);
}

static void look_after(Check *c) {
    read_report(c);
    int how = 0;
    pid_t gone = waitpid(c->pid, &how, WNOHANG);
    if (gone == 0 || (gone < 0 && errno == EINTR)) {
        if (!c->hung && plugin_now_ms() > c->until_ms) {
            c->hung = true;
            kill(-c->pid, SIGKILL);
            kill(c->pid, SIGKILL);
        }
        return;
    }
    read_report(c);
    close(c->fd);
    c->done = true;
    c->verdict = c->hung ? DAW_CHECK_HUNG : gone > 0 && WIFEXITED(how) && WEXITSTATUS(how) == 0 ? DAW_CHECK_DONE : DAW_CHECK_CRASHED;
}

int32_t daw_plugin_check(const uint8_t *place, size_t len) {
    if (getenv(CHECK_ENV)) return -1;
    if (tickets >= MOST_CHECKS) {
        daw_log("warn", "plugin.check", DAW_ERR_LIMIT, "no more are tried until the next launch");
        return -1;
    }
    @autoreleasepool {
        Check *c = NULL;
        for (int i = 0; i < CHECKS && !c; i++) if (!checks[i].pid) c = &checks[i];
        NSString *what = [[NSString alloc] initWithBytes:place length:len encoding:NSUTF8StringEncoding];
        if (!c || !what.length) return 0;
        char self[PATH_MAX], real[PATH_MAX], checker[PATH_MAX];
        uint32_t room = sizeof self;
        int ends[2];
        if (_NSGetExecutablePath(self, &room) != 0 || !realpath(self, real)) return -1;
        snprintf(checker, sizeof checker, "%.*s%s", (int)(strrchr(real, '/') + 1 - real), real, CHECKER);
        if (access(checker, X_OK) != 0) {
            daw_log("warn", "plugin.check", errno, "crimsound-plugin-check is missing beside the app: no plugin can be used");
            return -1;
        }
        if (pipe(ends) != 0) {
            daw_log("warn", "plugin.check", errno, "no process can be started for it");
            return -1;
        }
        fcntl(ends[0], F_SETFD, FD_CLOEXEC);
        fcntl(ends[0], F_SETFL, O_NONBLOCK);
        posix_spawn_file_actions_t files;
        posix_spawnattr_t how;
        posix_spawn_file_actions_init(&files);
        posix_spawnattr_init(&how);
        // Nothing of the app's is open there, such as the locks of its sessions.
        posix_spawnattr_setflags(&how, POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF);
        posix_spawnattr_setpgroup(&how, 0);
        sigset_t all;
        sigfillset(&all);
        posix_spawnattr_setsigdefault(&how, &all);
        posix_spawn_file_actions_addopen(&files, 0, "/dev/null", O_RDONLY, 0);
        posix_spawn_file_actions_adddup2(&files, ends[1], 1);
        posix_spawn_file_actions_adddup2(&files, 2, 2);
        char *const args[] = {checker, (char *)what.UTF8String, NULL};
        size_t count = 0;
        while (environ[count]) count++;
        char **env = calloc(count + 2, sizeof *env);
        pid_t pid = 0;
        int st = env ? 0 : ENOMEM;
        if (st == 0) {
            memcpy(env, environ, count * sizeof *env);
            env[count] = CHECK_ENV "=1";
            st = posix_spawn(&pid, checker, &files, &how, args, env);
        }
        free(env);
        posix_spawn_file_actions_destroy(&files);
        posix_spawnattr_destroy(&how);
        close(ends[1]);
        if (st != 0) {
            close(ends[0]);
            daw_log("warn", "plugin.check", st, "no process can be started for it");
            return -1;
        }
        *c = (Check){.pid = pid, .fd = ends[0], .ticket = ++tickets, .until_ms = plugin_now_ms() + CHECK_SECONDS * 1000, .text = CFDataCreateMutable(NULL, 0)};
        dispatch_source_t end = dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC, (uintptr_t)pid, DISPATCH_PROC_EXIT, dispatch_get_main_queue());
        dispatch_source_set_event_handler(end, ^{
            app_wake_ui();
            dispatch_source_cancel(end);
        });
        dispatch_resume(end);
        return (int32_t)c->ticket;
    }
}

int64_t daw_plugin_checked(uint32_t *ticket, int32_t *verdict, uint8_t *out, size_t cap) {
    *ticket = 0;
    for (int i = 0; i < CHECKS; i++) {
        Check *c = &checks[i];
        if (!c->pid) continue;
        if (!c->done) look_after(c);
        if (!c->done) continue;
        *ticket = c->ticket;
        *verdict = c->verdict;
        CFIndex n = CFDataGetLength(c->text);
        if (n > (CFIndex)cap) return n;
        if (n) memcpy(out, CFDataGetBytePtr(c->text), (size_t)n);
        CFRelease(c->text);
        *c = (Check){0};
        return n;
    }
    return 0;
}

void plugin_checks_stop(void) {
    for (int i = 0; i < CHECKS; i++) {
        Check *c = &checks[i];
        if (!c->pid) continue;
        if (!c->done) {
            kill(-c->pid, SIGKILL);
            kill(c->pid, SIGKILL);
            waitpid(c->pid, NULL, 0);
            close(c->fd);
        }
        CFRelease(c->text);
        *c = (Check){0};
    }
}
