// Runs on the Mac, from scripts/test-files.sh. A save is cut off as the system ends an app, with SIGKILL: once at
// each step of it, and many times wherever it happens to be.
#import "project_folder.h"
#import <objc/runtime.h>
#import <sys/wait.h>

static int steps, last_step;

static void step(void) { if (++steps == last_step) kill(getpid(), SIGKILL); }

/// Counts a step before and after each call that changes the disk.
static void cut_at(Class class, SEL name) {
    Method method = class_getInstanceMethod(class, name);
    IMP was = method_getImplementation(method);
    // All of them return a BOOL and take at most six arguments, each a pointer wide.
    typedef BOOL (*Call)(id, SEL, void *, void *, void *, void *, void *, void *);
    method_setImplementation(method, imp_implementationWithBlock(^BOOL(id self, void *a, void *b, void *c, void *d, void *e, void *f) {
        step();
        BOOL done = ((Call)was)(self, name, a, b, c, d, e, f);
        step();
        return done;
    }));
}

static void check(BOOL holds, NSString *what) {
    if (holds) return;
    fprintf(stderr, "failed: %s\n", what.UTF8String);
    exit(1);
}

static NSData *text(char letter, NSUInteger length) {
    NSMutableData *data = [NSMutableData dataWithLength:length];
    memset(data.mutableBytes, letter, length);
    return data;
}

static NSData *in_folder(NSURL *folder, NSString *name) { return [NSData dataWithContentsOfURL:[folder URLByAppendingPathComponent:name]]; }

static NSURL *fresh_folder(NSURL *root, NSString *name, NSData *project) {
    NSURL *folder = [root URLByAppendingPathComponent:name isDirectory:YES];
    [NSFileManager.defaultManager removeItemAtURL:folder error:NULL];
    [NSFileManager.defaultManager createDirectoryAtURL:[folder URLByAppendingPathComponent:@"audio"] withIntermediateDirectories:YES attributes:nil error:NULL];
    if (project) [project writeToURL:[folder URLByAppendingPathComponent:@"project.json"] atomically:NO];
    return folder;
}

static BOOL killed(pid_t child) {
    int status = 0;
    waitpid(child, &status, 0);
    return WIFSIGNALED(status) && WTERMSIG(status) == SIGKILL;
}

/// This program again, which saves `new_text` over `old_text`: Foundation does not work in a fork without exec.
static pid_t saver(const char *self, NSURL *folder, int cut) {
    pid_t child = fork();
    if (child == 0) {
        char number[16];
        snprintf(number, sizeof number, "%d", cut);
        execl(self, self, "save", folder.fileSystemRepresentation, number, NULL);
        _exit(9);
    }
    return child;
}

enum { ProjectSize = 3000000 };

int main(int argc, char **argv) {
    @autoreleasepool {
        NSData *old = text('o', ProjectSize), *new = text('n', ProjectSize + 1);
        if (argc == 4 && !strcmp(argv[1], "save")) {
            last_step = atoi(argv[3]);
            cut_at(NSData.class, @selector(writeToURL:options:error:));
            cut_at(NSFileManager.class, @selector(replaceItemAtURL:withItemAtURL:backupItemName:options:resultingItemURL:error:));
            cut_at(NSFileManager.class, @selector(moveItemAtURL:toURL:error:));
            cut_at(NSFileManager.class, @selector(removeItemAtURL:error:));
            NSURL *folder = [NSURL fileURLWithPath:@(argv[2]) isDirectory:YES];
            return folder_write(folder, old, new, @"project.json.bak", NO, NULL) == FolderDone ? 0 : 1;
        }
        NSURL *root = [NSURL fileURLWithPath:@(argv[1]) isDirectory:YES];

        // Cut off at each step, until there is none left to cut off at.
        int cuts = 0, before = 0;
        for (int cut = 1;; cut++) {
            NSURL *folder = fresh_folder(root, @"Steps", old);
            if (!killed(saver(argv[0], folder, cut))) {
                check([in_folder(folder, @"project.json") isEqual:new] && [in_folder(folder, @"project.json.bak") isEqual:old], @"a save that is not cut off is done");
                break;
            }
            NSData *project = in_folder(folder, @"project.json"), *backup = in_folder(folder, @"project.json.bak");
            check([project isEqual:old] || [project isEqual:new], [NSString stringWithFormat:@"cut off at step %d, the project is whole", cut]);
            check(!backup || [backup isEqual:old], [NSString stringWithFormat:@"cut off at step %d, the backup is whole", cut]);
            check(![project isEqual:new] || backup, [NSString stringWithFormat:@"cut off at step %d, the old project is kept", cut]);
            cuts++;
            before += [project isEqual:old];
        }
        check(cuts >= 8 && before > 0 && before < cuts, @"saves were cut off before and after the project was replaced");
        printf("cut off at each of %d steps: %d left the old project, %d the new one, all whole\n", cuts, before, cuts - before);

        // Cut off anywhere.
        int olds = 0, news = 0, stopped = 0;
        NSDate *start = NSDate.date;
        killed(saver(argv[0], fresh_folder(root, @"Anywhere", old), 0));
        uint32_t whole = (uint32_t)(-start.timeIntervalSinceNow * 1000000);
        for (int i = 0; i < 150; i++) {
            NSURL *folder = fresh_folder(root, @"Anywhere", old);
            pid_t child = saver(argv[0], folder, 0);
            usleep(whole / 4 + arc4random_uniform(whole));
            kill(child, SIGKILL);
            stopped += killed(child);
            NSData *project = in_folder(folder, @"project.json"), *backup = in_folder(folder, @"project.json.bak");
            check([project isEqual:old] || ([project isEqual:new] && [backup isEqual:old]), @"cut off anywhere, the project is whole");
            if ([project isEqual:old]) olds++; else news++;
        }
        printf("cut off anywhere, %d of 150 in time: %d old, %d new, all whole\n", stopped, olds, news);

        // Only what was expected is replaced, and what is kept never takes the place of what was kept before.
        NSURL *folder = fresh_folder(root, @"Changed", new);
        check(folder_write(folder, old, text('x', 9), @"project.json.bak", NO, NULL) == FolderChanged, @"another file is not replaced");
        check([in_folder(folder, @"project.json") isEqual:new] && !in_folder(folder, @"project.json.bak"), @"nor anything else touched");
        check(folder_write(folder, nil, old, @"project.json.bak", NO, NULL) == FolderChanged, @"nor one where none was expected");
        check(folder_write(folder, new, old, @"project.json.replaced", YES, NULL) == FolderDone, @"the expected one is");
        check(folder_write(folder, old, new, @"project.json.replaced", YES, NULL) == FolderDone, @"twice");
        check([in_folder(folder, @"project.json.replaced") isEqual:new] && [in_folder(folder, @"project.json.replaced-2") isEqual:old], @"both are kept");

        // A place that cannot be written to.
        [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions: @0555} ofItemAtPath:folder.path error:NULL];
        NSError *error = nil;
        check(folder_write(folder, new, old, @"project.json.bak", NO, &error) == FolderFailed && error, @"a failed save says why");
        check([in_folder(folder, @"project.json") isEqual:new], @"and leaves the project");
        [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions: @0755} ofItemAtPath:folder.path error:NULL];

        // Reading, and a folder without a project, or none at all.
        NSData *data = nil;
        check(folder_read(folder, [NSFileCoordinator new], &data, NULL) == FolderDone && [data isEqual:new], @"a project is read");
        check(folder_read(fresh_folder(root, @"Empty", nil), [NSFileCoordinator new], &data, NULL) == FolderDone && !data, @"a folder without one");
        NSURL *nowhere = [root URLByAppendingPathComponent:@"Nowhere"];
        check(folder_read(nowhere, [NSFileCoordinator new], &data, NULL) == FolderMissing, @"no folder");
        check(folder_write(nowhere, nil, old, @"project.json.bak", NO, NULL) == FolderMissing, @"nor is one made");

        // Audio that is there, and a copy with it.
        [text('a', 99) writeToURL:[folder URLByAppendingPathComponent:@"audio/a.wav"] atomically:NO];
        check(folder_fetch(folder, @"a.wav", [NSFileCoordinator new], NULL) == FolderDone, @"audio is there");
        for (NSString *name in @[@"b.wav", @"", @".", @".."]) check(folder_fetch(folder, name, [NSFileCoordinator new], NULL) == FolderMissing, @"audio is missing");
        NSURL *copy = [root URLByAppendingPathComponent:@"Copy"];
        check(folder_copy(folder, nil, old, @[@"a.wav", @"b.wav"], copy, NULL), @"a copy is made");
        check([in_folder(copy, @"project.json") isEqual:old] && [in_folder(copy, @"audio/a.wav") isEqual:text('a', 99)] && !in_folder(copy, @"audio/b.wav"), @"with the audio there is");
        check([in_folder(folder, @"project.json") isEqual:new], @"and the project it was made of is as it was");

        // A recording goes in once, whole, and never over something else.
        NSURL *takes = [root URLByAppendingPathComponent:@"Takes" isDirectory:YES], *take = [takes URLByAppendingPathComponent:@"t.wav"];
        [NSFileManager.defaultManager createDirectoryAtURL:takes withIntermediateDirectories:YES attributes:nil error:NULL];
        [text('t', 5000) writeToURL:take atomically:NO];
        check(!folder_keep(nowhere, take, &error) && in_folder(takes, @"t.wav") && !in_folder(nowhere, @"audio/t.wav"), @"without a folder it stays");
        NSURL *spare = [root URLByAppendingPathComponent:@"Spare"];
        check(folder_copy(nil, takes, old, @[@"t.wav"], spare, NULL) && in_folder(spare, @"audio/t.wav") && in_folder(takes, @"t.wav"), @"a copy has it as well");
        [NSFileManager.defaultManager removeItemAtURL:[folder URLByAppendingPathComponent:@"audio"] error:NULL];
        check(folder_keep(folder, take, NULL) && [in_folder(folder, @"audio/t.wav") isEqual:text('t', 5000)] && !in_folder(takes, @"t.wav"), @"it moves in");
        [text('t', 5000) writeToURL:take atomically:NO];
        check(folder_keep(folder, take, NULL) && !in_folder(takes, @"t.wav"), @"it was there already");
        [text('u', 5000) writeToURL:take atomically:NO];
        check(!folder_keep(folder, take, &error) && error && [in_folder(folder, @"audio/t.wav") isEqual:text('t', 5000)] && in_folder(takes, @"t.wav"), @"another one is not replaced");
        puts("project folder: ok");
    }
    return 0;
}
