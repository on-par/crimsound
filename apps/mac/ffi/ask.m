// Asking someone else's program or service for text: starts a program with something on its input and gives back what
// it writes, or posts to a web service, whose keys are in the keychain. What is asked and answered is none of its
// business. One question at a time, and a small one beside it for whether a program is signed in.
//
// A program runs in an empty folder of its own, in a group of its own, so that stopping it stops what it started. It
// gets no shell: its arguments are passed as they are. Only the UI thread calls in here; what the UI reads is behind
// `gate`. Questions, answers and keys are never logged, and a key never leaves this file but for its service.
#include "mac.h"
#import <Foundation/Foundation.h>
#import <Security/Security.h>
#include <fcntl.h>
#include <os/lock.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

void app_wake_ui(void); // window.m

#define ASK_SERVICE @"dev.blood.daw.compose"
enum { ASKED = 2, MOST_OUT = 4 << 20, MOST_ERRORS = 64 << 10, MOST_ARGS = 64 };

typedef struct {
    int32_t state, status;
    uint64_t run; // what an earlier question still says is late
    pid_t pid;    // 0 once it has been waited for
} Slot;

static os_unfair_lock gate = OS_UNFAIR_LOCK_INIT;
static Slot slots[ASKED];
static NSData *outs[ASKED], *errors[ASKED];
static NSURLSessionTask *posts[ASKED];

static NSString *string_of(const uint8_t *text, size_t len) { return [[NSString alloc] initWithBytes:text length:len encoding:NSUTF8StringEncoding]; }

// Texts that each end in a NUL.
static NSArray<NSString *> *list_of(const uint8_t *text, size_t len) {
    NSMutableArray *all = [NSMutableArray array];
    size_t from = 0;
    for (size_t i = 0; i < len; i++) {
        if (text[i]) continue;
        [all addObject:string_of(text + from, i - from) ?: @""];
        from = i + 1;
    }
    return all;
}

// Where programs are, in order. An app that the Finder starts has almost nothing in its PATH.
static NSArray<NSString *> *folders(void) {
    static NSArray *all;
    if (all) return all;
    NSString *home = NSHomeDirectory();
    NSMutableOrderedSet *found = [NSMutableOrderedSet orderedSet];
    const char *path = getenv("PATH");
    for (NSString *part in [@(path ? path : "") componentsSeparatedByString:@":"]) if (part.isAbsolutePath) [found addObject:part];
    for (NSString *part in @[ @".local/bin", @".claude/local", @".opencode/bin", @".bun/bin", @".npm-global/bin", @".volta/bin", @".local/share/mise/shims", @".asdf/shims" ]) [found addObject:[home stringByAppendingPathComponent:part]];
    [found addObjectsFromArray:@[ @"/opt/homebrew/bin", @"/usr/local/bin" ]];
    NSString *nvm = [home stringByAppendingPathComponent:@".nvm/versions/node"];
    NSArray *versions = [[NSFileManager.defaultManager contentsOfDirectoryAtPath:nvm error:nil] sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
    for (NSString *version in versions.reverseObjectEnumerator) [found addObject:[NSString stringWithFormat:@"%@/%@/bin", nvm, version]];
    [found addObjectsFromArray:@[ @"/usr/bin", @"/bin", @"/usr/sbin", @"/sbin" ]];
    all = found.array;
    return all;
}

static bool can_run(NSString *path) {
    BOOL is_folder = NO;
    return [NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&is_folder] && !is_folder && access(path.fileSystemRepresentation, X_OK) == 0;
}

// A name is looked for in the folders. A whole path is taken as it is, and any other path not at all.
static NSString *program_named(NSString *name) {
    if (name.isAbsolutePath) return can_run(name) ? name : nil;
    if (!name.length || [name containsString:@"/"]) return nil;
    for (NSString *folder in folders()) {
        NSString *path = [folder stringByAppendingPathComponent:name];
        if (can_run(path)) return path;
    }
    return nil;
}

int32_t daw_ask_find(const uint8_t *name, size_t len) {
    @autoreleasepool { return program_named(string_of(name, len)) != nil; }
}

int64_t daw_ask_where(const uint8_t *name, size_t len, uint8_t *out, size_t cap) {
    @autoreleasepool {
        NSData *path = [program_named(string_of(name, len)) dataUsingEncoding:NSUTF8StringEncoding];
        if (path.length && out && path.length <= cap) memcpy(out, path.bytes, path.length);
        return (int64_t)path.length;
    }
}

static void finish(uint32_t slot, uint64_t run, int32_t status, NSData *out, NSData *said) {
    os_unfair_lock_lock(&gate);
    bool mine = slots[slot].run == run;
    if (mine) {
        slots[slot].state = DAW_ASK_DONE;
        slots[slot].status = status;
        slots[slot].pid = 0;
        outs[slot] = out;
        errors[slot] = said;
        posts[slot] = nil;
    }
    os_unfair_lock_unlock(&gate);
    if (mine) app_wake_ui();
}

// Takes the slot for a new question. 0 if one is under way.
static uint64_t begin(uint32_t slot) {
    os_unfair_lock_lock(&gate);
    uint64_t run = 0;
    if (slots[slot].state != DAW_ASK_RUNNING) {
        slots[slot].state = DAW_ASK_RUNNING;
        slots[slot].status = 0;
        run = ++slots[slot].run;
        outs[slot] = errors[slot] = nil;
    }
    os_unfair_lock_unlock(&gate);
    return run;
}

static bool open_pipe(int ends[2]) {
    if (pipe(ends) != 0) return false;
    for (int i = 0; i < 2; i++) fcntl(ends[i], F_SETFD, FD_CLOEXEC);
    return true;
}

// Feeds the program and reads it until it has closed both ends or the time is up. False if it was not.
static bool talk(int in, int out, int err, NSData *input, NSMutableData *said, NSMutableData *wrong, double seconds) {
    double ends = NSProcessInfo.processInfo.systemUptime + seconds;
    size_t sent = 0;
    fcntl(in, F_SETFL, O_NONBLOCK);
    fcntl(in, F_SETNOSIGPIPE, 1); // it may leave without reading it all
    if (!input.length) { close(in); in = -1; }
    char room[16384];
    bool good = true;
    while (out >= 0 || err >= 0) {
        double left = ends - NSProcessInfo.processInfo.systemUptime;
        if (left <= 0) { good = false; break; }
        struct pollfd wait[3] = {{in, POLLOUT, 0}, {out, POLLIN, 0}, {err, POLLIN, 0}};
        if (poll(wait, 3, (int)(left * 1000) + 1) < 0 && errno != EINTR) { good = false; break; }
        if (in >= 0 && wait[0].revents) {
            ssize_t n = write(in, (const char *)input.bytes + sent, input.length - sent);
            if (n > 0) sent += (size_t)n;
            if (sent == input.length || (n < 0 && errno != EAGAIN && errno != EINTR)) { close(in); in = -1; }
        }
        for (int i = 1; i < 3; i++) {
            int *from = i == 1 ? &out : &err;
            if (*from < 0 || !wait[i].revents) continue;
            ssize_t n = read(*from, room, sizeof room);
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) { close(*from); *from = -1; continue; }
            NSMutableData *to = i == 1 ? said : wrong;
            if (to.length + (size_t)n <= (i == 1 ? MOST_OUT : MOST_ERRORS)) [to appendBytes:room length:(size_t)n];
            else if (i == 1) { good = false; goto done; }
        }
    }
done:
    if (in >= 0) close(in);
    if (out >= 0) close(out);
    if (err >= 0) close(err);
    return good;
}

static void run_program(uint32_t slot, uint64_t run, NSString *path, NSArray<NSString *> *args, NSDictionary<NSString *, NSString *> *env, NSData *input, double seconds) {
    NSString *folder = [NSTemporaryDirectory() stringByAppendingPathComponent:[@"crimsound-ask-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    NSData *none = [NSData data];
    int in[2] = {-1, -1}, out[2] = {-1, -1}, err[2] = {-1, -1};
    if (![NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions : @0700} error:nil] || !open_pipe(in) || !open_pipe(out) || !open_pipe(err)) {
        int ends[] = {in[0], in[1], out[0], out[1], err[0], err[1]};
        for (int i = 0; i < 6; i++) if (ends[i] >= 0) close(ends[i]);
        [NSFileManager.defaultManager removeItemAtPath:folder error:nil];
        return finish(slot, run, DAW_ERR_ASK_START, none, none);
    }
    const char *argv[MOST_ARGS + 2] = {path.fileSystemRepresentation};
    size_t count = 1;
    for (NSString *a in args) if (count <= MOST_ARGS) argv[count++] = a.UTF8String;
    const char **envp = calloc(env.count + 1, sizeof *envp);
    size_t vars = 0;
    for (NSString *key in env) envp[vars++] = [NSString stringWithFormat:@"%@=%@", key, env[key]].UTF8String;

    posix_spawn_file_actions_t files;
    posix_spawn_file_actions_init(&files);
    posix_spawn_file_actions_adddup2(&files, in[0], 0);
    posix_spawn_file_actions_adddup2(&files, out[1], 1);
    posix_spawn_file_actions_adddup2(&files, err[1], 2);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations" // its new name is only in macOS 26
    posix_spawn_file_actions_addchdir_np(&files, folder.fileSystemRepresentation);
#pragma clang diagnostic pop
    posix_spawnattr_t how;
    posix_spawnattr_init(&how);
    sigset_t all, nothing;
    sigfillset(&all);
    sigemptyset(&nothing);
    posix_spawnattr_setsigdefault(&how, &all);
    posix_spawnattr_setsigmask(&how, &nothing);
    posix_spawnattr_setpgroup(&how, 0);
    // Not the engine's files either: only what is named above is passed on.
    posix_spawnattr_setflags(&how, POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT);
    pid_t pid = 0;
    int failed = posix_spawn(&pid, argv[0], &files, &how, (char *const *)argv, (char *const *)envp);
    posix_spawn_file_actions_destroy(&files);
    posix_spawnattr_destroy(&how);
    free(envp);
    close(in[0]);
    close(out[1]);
    close(err[1]);
    NSMutableData *said = [NSMutableData data], *wrong = [NSMutableData data];
    int32_t status = DAW_ERR_ASK_START;
    if (failed) {
        close(in[1]);
        close(out[0]);
        close(err[0]);
        daw_log("warn", "ask.start", failed, "the program did not start");
    } else {
        os_unfair_lock_lock(&gate);
        bool mine = slots[slot].run == run;
        if (mine) slots[slot].pid = pid;
        os_unfair_lock_unlock(&gate);
        if (!mine) killpg(pid, SIGKILL); // cancelled before it began
        bool good = talk(in[1], out[0], err[0], input, said, wrong, seconds);
        if (!good) killpg(pid, SIGKILL);
        // It has closed its output and should be about to end. From here on its number may become another's.
        os_unfair_lock_lock(&gate);
        if (slots[slot].run == run) slots[slot].pid = 0;
        os_unfair_lock_unlock(&gate);
        int code = 0;
        for (int i = 0; waitpid(pid, &code, WNOHANG) == 0; i++) {
            if (i == 300) killpg(pid, SIGKILL);
            usleep(10000);
        }
        status = !good ? DAW_ERR_ASK_TIME : WIFEXITED(code) ? WEXITSTATUS(code) : DAW_ERR_ASK_START;
    }
    [NSFileManager.defaultManager removeItemAtPath:folder error:nil];
    finish(slot, run, status, said, wrong);
}

int32_t daw_ask_run(uint32_t slot, const uint8_t *name, size_t name_len, const uint8_t *args_text, size_t args_len, const uint8_t *more, size_t more_len, const uint8_t *unset, size_t unset_len, const uint8_t *text, size_t text_len, double seconds) {
    @autoreleasepool {
        if (slot >= ASKED) return DAW_ERR_LIMIT;
        NSString *path = program_named(string_of(name, name_len));
        if (!path) return DAW_ERR_ASK_MISSING;
        NSArray *args = list_of(args_text, args_len);
        if (args.count > MOST_ARGS) return DAW_ERR_LIMIT;
        NSMutableDictionary *env = [NSProcessInfo.processInfo.environment mutableCopy];
        for (NSString *gone in list_of(unset, unset_len)) [env removeObjectForKey:gone];
        for (NSString *pair in list_of(more, more_len)) {
            NSRange at = [pair rangeOfString:@"="];
            if (at.location != NSNotFound) env[[pair substringToIndex:at.location]] = [pair substringFromIndex:at.location + 1];
        }
        // Many of these programs are scripts that look for node.
        env[@"PATH"] = [folders() componentsJoinedByString:@":"];
        env[@"HOME"] = env[@"HOME"] ?: NSHomeDirectory();
        NSData *input = [NSData dataWithBytes:text length:text_len];
        uint64_t run = begin(slot);
        if (!run) return DAW_ERR_BUSY;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool { run_program(slot, run, path, args, env, input, seconds); }
        });
        return 0;
    }
}

int32_t daw_ask_token(uint8_t *out, size_t cap) {
    static const char letters[] = "abcdefghijklmnopqrstuvwxyz234567";
    int32_t status = SecRandomCopyBytes(kSecRandomDefault, cap, out);
    if (status != errSecSuccess) return status;
    for (size_t i = 0; i < cap; i++) out[i] = (uint8_t)letters[out[i] & 31];
    return 0;
}

// Keys

static NSMutableDictionary *key_query(NSString *name) {
    return [@{(id)kSecClass : (id)kSecClassGenericPassword, (id)kSecAttrService : ASK_SERVICE, (id)kSecAttrAccount : name, (id)kSecAttrSynchronizable : @NO} mutableCopy];
}

int32_t daw_ask_key_set(const uint8_t *name, size_t name_len, const uint8_t *key, size_t key_len) {
    @autoreleasepool {
        NSString *account = string_of(name, name_len);
        if (!account.length) return DAW_ERR_LIMIT;
        NSMutableDictionary *q = key_query(account);
        OSStatus status = SecItemDelete((__bridge CFDictionaryRef)q);
        if (status == errSecItemNotFound) status = 0;
        if (status != 0 || !key_len) return status;
        q[(id)kSecAttrLabel] = @"CrimSound Compose key";
        q[(id)kSecValueData] = [NSData dataWithBytes:key length:key_len];
        status = SecItemAdd((__bridge CFDictionaryRef)q, NULL);
        if (status != 0) daw_log("warn", "ask.key", status, "the keychain did not keep the key");
        return status;
    }
}

int32_t daw_ask_key_has(const uint8_t *name, size_t name_len) {
    @autoreleasepool {
        NSString *account = string_of(name, name_len);
        // Without its data, so that the keychain does not ask.
        return account.length && SecItemCopyMatching((__bridge CFDictionaryRef)key_query(account), NULL) == 0;
    }
}

static NSString *key_named(NSString *name) {
    NSMutableDictionary *q = key_query(name);
    q[(id)kSecReturnData] = @YES;
    CFTypeRef found = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)q, &found) != 0 || !found) return nil;
    return [[NSString alloc] initWithData:(__bridge_transfer NSData *)found encoding:NSUTF8StringEncoding];
}

// Services

@interface AskSession : NSObject <NSURLSessionDelegate, NSURLSessionTaskDelegate>
@end
@implementation AskSession
// A key goes where it was meant to go and nowhere else.
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURLRequest *))done {
    (void)session, (void)task, (void)response, (void)request;
    done(nil);
}
@end

static NSURLSession *web(void) {
    static NSURLSession *session;
    if (!session) {
        NSURLSessionConfiguration *how = NSURLSessionConfiguration.ephemeralSessionConfiguration;
        how.HTTPShouldSetCookies = NO;
        how.HTTPAdditionalHeaders = @{@"User-Agent" : @"CrimSound"};
        session = [NSURLSession sessionWithConfiguration:how delegate:[AskSession new] delegateQueue:nil];
    }
    return session;
}

// In the clear only within this Mac.
static bool may_ask(NSURL *url) {
    NSString *scheme = url.scheme.lowercaseString, *host = url.host.lowercaseString;
    if (!host.length || url.user || url.password) return false;
    return [scheme isEqual:@"https"] || ([scheme isEqual:@"http"] && ([host isEqual:@"localhost"] || [host isEqual:@"127.0.0.1"] || [host isEqual:@"::1"]));
}

int32_t daw_ask_post(uint32_t slot, const uint8_t *address, size_t address_len, const uint8_t *headers_text, size_t headers_len, const uint8_t *key_name, size_t key_len, const uint8_t *text, size_t text_len, double seconds) {
    @autoreleasepool {
        if (slot >= ASKED) return DAW_ERR_LIMIT;
        NSURL *url = [NSURL URLWithString:string_of(address, address_len) ?: @""];
        if (!url || !may_ask(url)) return DAW_ERR_ASK_URL;
        NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:seconds];
        r.HTTPMethod = @"POST";
        r.HTTPBody = [NSData dataWithBytes:text length:text_len];
        NSArray<NSString *> *headers = list_of(headers_text, headers_len);
        NSString *name = string_of(key_name, key_len);
        uint64_t run = begin(slot);
        if (!run) return DAW_ERR_BUSY;
        // The keychain may ask the person something and wait.
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSString *key = name.length ? key_named(name) : nil;
            for (NSString *h in headers) {
                NSRange at = [h rangeOfString:@": "];
                if (at.location == NSNotFound) continue;
                NSString *value = [h substringFromIndex:NSMaxRange(at)];
                if ([value containsString:@"{key}"]) {
                    if (!key.length) continue; // a program on this Mac may need none
                    value = [value stringByReplacingOccurrencesOfString:@"{key}" withString:key];
                }
                [r setValue:value forHTTPHeaderField:[h substringToIndex:at.location]];
            }
            NSURLSessionDataTask *task = [web() dataTaskWithRequest:r completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
                NSInteger code = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
                NSData *said = data.length <= MOST_OUT ? data : [NSData data];
                NSString *why = error ? error.localizedDescription : code >= 200 && code < 300 ? @"" : [NSString stringWithFormat:@"The service answered with status %ld.", (long)code];
                int32_t status = error ? (error.code == NSURLErrorTimedOut ? DAW_ERR_ASK_TIME : DAW_ERR_ASK_START) : code >= 200 && code < 300 ? 0 : (int32_t)code;
                finish(slot, run, status, said ?: [NSData data], [why dataUsingEncoding:NSUTF8StringEncoding]);
            }];
            os_unfair_lock_lock(&gate);
            bool mine = slots[slot].run == run && slots[slot].state == DAW_ASK_RUNNING;
            if (mine) posts[slot] = task;
            os_unfair_lock_unlock(&gate);
            if (mine) [task resume];
        });
        return 0;
    }
}

int32_t daw_ask_state(uint32_t slot, int32_t *status) {
    if (slot >= ASKED) return DAW_ASK_IDLE;
    os_unfair_lock_lock(&gate);
    int32_t state = slots[slot].state;
    *status = slots[slot].status;
    os_unfair_lock_unlock(&gate);
    return state;
}

int64_t daw_ask_read(uint32_t slot, uint32_t which, uint8_t *out, size_t cap) {
    if (slot >= ASKED) return 0;
    @autoreleasepool {
        os_unfair_lock_lock(&gate);
        NSData *text = which ? errors[slot] : outs[slot];
        os_unfair_lock_unlock(&gate);
        if (text.length && out && text.length <= cap) memcpy(out, text.bytes, text.length);
        return (int64_t)text.length;
    }
}

void daw_ask_cancel(uint32_t slot) {
    if (slot >= ASKED) return;
    os_unfair_lock_lock(&gate);
    pid_t pid = slots[slot].pid;
    // Behind the gate, or it might have ended and its number be another's.
    if (pid > 0) killpg(pid, SIGKILL);
    slots[slot].pid = 0;
    slots[slot].run++;
    slots[slot].state = DAW_ASK_IDLE;
    NSURLSessionTask *post = posts[slot];
    posts[slot] = nil;
    outs[slot] = errors[slot] = nil;
    os_unfair_lock_unlock(&gate);
    [post cancel];
}
