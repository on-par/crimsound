#import "project_folder.h"
#import <fcntl.h>

static NSURL *project_of(NSURL *folder) { return [folder URLByAppendingPathComponent:@"project.json" isDirectory:NO]; }

static BOOL is_absent(NSError *error) {
    return ([error.domain isEqual:NSCocoaErrorDomain] && (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError)) ||
           ([error.domain isEqual:NSPOSIXErrorDomain] && error.code == ENOENT);
}

static BOOL is_there(NSURL *url) { return [NSFileManager.defaultManager fileExistsAtPath:url.path]; }

static void give(NSError **out, NSError *error) { if (out) *out = error; }

/// The bytes of a file, or nil without an error if it is not there.
static NSData *bytes_at(NSURL *url, NSError **error) {
    NSError *problem = nil;
    NSData *data = [NSData dataWithContentsOfURL:url options:0 error:&problem];
    give(error, data || is_absent(problem) ? nil : problem);
    return data;
}

FolderResult folder_read(NSURL *folder, NSFileCoordinator *coordinator, NSData **data, NSError **error) {
    __block NSData *found = nil;
    __block NSError *problem = nil;
    NSError *refused = nil;
    [coordinator coordinateReadingItemAtURL:project_of(folder) options:0 error:&refused byAccessor:^(NSURL *url) {
        NSError *e = nil;
        found = bytes_at(url, &e);
        problem = e;
    }];
    if (refused && !is_absent(refused)) problem = refused;
    if (data) *data = found;
    give(error, problem);
    if (problem) return FolderFailed;
    return found || is_there(folder) ? FolderDone : FolderMissing;
}

/// Puts all of `data` in the place of `url` in one step. It is written and flushed elsewhere on the same disk first.
static BOOL put(NSData *data, NSURL *url, NSError **error) {
    NSFileManager *files = NSFileManager.defaultManager;
    NSURL *aside = [files URLForDirectory:NSItemReplacementDirectory inDomain:NSUserDomainMask appropriateForURL:url create:YES error:error];
    if (!aside) return NO;
    NSURL *whole = [aside URLByAppendingPathComponent:url.lastPathComponent isDirectory:NO];
    BOOL done = [data writeToURL:whole options:0 error:error];
    if (done) {
        int fd = open(whole.fileSystemRepresentation, O_RDONLY);
        done = fd >= 0 && (fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0);
        if (!done) give(error, [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:nil]);
        if (fd >= 0) close(fd);
    }
    if (done) {
        done = is_there(url) ? [files replaceItemAtURL:url withItemAtURL:whole backupItemName:nil options:0 resultingItemURL:NULL error:error]
                             : [files moveItemAtURL:whole toURL:url error:error];
    }
    [files removeItemAtURL:aside error:NULL];
    return done;
}

FolderResult folder_write(NSURL *folder, NSData *expected, NSData *text, NSString *keep, BOOL fresh, NSError **error) {
    if (!is_there(folder)) return FolderMissing;
    NSURL *kept = [folder URLByAppendingPathComponent:keep isDirectory:NO];
    for (int n = 2; fresh && is_there(kept); n++) kept = [folder URLByAppendingPathComponent:[NSString stringWithFormat:@"%@-%d", keep, n] isDirectory:NO];
    __block FolderResult result = FolderFailed;
    __block NSError *problem = nil;
    NSError *refused = nil;
    NSFileCoordinator *coordinator = [NSFileCoordinator new];
    [coordinator coordinateWritingItemAtURL:project_of(folder) options:NSFileCoordinatorWritingForReplacing
                           writingItemAtURL:kept options:NSFileCoordinatorWritingForReplacing error:&refused byAccessor:^(NSURL *url, NSURL *beside) {
        NSError *e = nil;
        NSData *there = bytes_at(url, &e);
        if (e) { problem = e; return; }
        if (there != expected && ![there isEqualToData:expected]) { result = FolderChanged; return; }
        if ((!there || put(there, beside, &e)) && put(text, url, &e)) result = FolderDone;
        problem = e;
    }];
    give(error, problem ?: refused);
    return result;
}

FolderResult folder_fetch(NSURL *folder, NSString *file, NSFileCoordinator *coordinator, NSError **error) {
    __block FolderResult result = FolderMissing;
    NSError *refused = nil;
    NSURL *audio = [[folder URLByAppendingPathComponent:@"audio" isDirectory:YES] URLByAppendingPathComponent:file isDirectory:NO];
    [coordinator coordinateReadingItemAtURL:audio options:NSFileCoordinatorReadingWithoutChanges error:&refused byAccessor:^(NSURL *url) {
        NSNumber *plain = nil;
        if ([url getResourceValue:&plain forKey:NSURLIsRegularFileKey error:NULL] && plain.boolValue) result = FolderDone;
    }];
    give(error, refused);
    return refused && !is_absent(refused) ? FolderFailed : result;
}

BOOL folder_keep(NSURL *folder, NSURL *take, NSError **error) {
    NSFileManager *files = NSFileManager.defaultManager;
    if (!is_there(folder)) { give(error, [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileNoSuchFileError userInfo:nil]); return NO; }
    NSURL *audio = [folder URLByAppendingPathComponent:@"audio" isDirectory:YES];
    if (!is_there(audio) && ![files createDirectoryAtURL:audio withIntermediateDirectories:YES attributes:nil error:error]) return NO;
    __block BOOL done = NO;
    __block NSError *problem = nil;
    NSError *refused = nil;
    [[NSFileCoordinator new] coordinateWritingItemAtURL:[audio URLByAppendingPathComponent:take.lastPathComponent isDirectory:NO] options:0 error:&refused byAccessor:^(NSURL *url) {
        NSError *e = nil;
        if (is_there(url)) {
            // From a time when the app was ended before the recording could be removed here.
            done = [files contentsEqualAtPath:url.path andPath:take.path];
            if (!done) problem = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileWriteFileExistsError userInfo:nil];
            return;
        }
        NSURL *aside = [files URLForDirectory:NSItemReplacementDirectory inDomain:NSUserDomainMask appropriateForURL:url create:YES error:&e];
        NSURL *whole = [aside URLByAppendingPathComponent:take.lastPathComponent isDirectory:NO];
        done = aside && [files copyItemAtURL:take toURL:whole error:&e] && [files moveItemAtURL:whole toURL:url error:&e];
        if (aside) [files removeItemAtURL:aside error:NULL];
        problem = e;
    }];
    if (done) [files removeItemAtURL:take error:NULL];
    else give(error, problem ?: refused);
    return done;
}

BOOL folder_copy(NSURL *folder, NSURL *takes, NSData *text, NSArray<NSString *> *names, NSURL *to, NSError **error) {
    NSFileManager *files = NSFileManager.defaultManager;
    NSURL *audio = [to URLByAppendingPathComponent:@"audio" isDirectory:YES];
    BOOL done = [files createDirectoryAtURL:audio withIntermediateDirectories:YES attributes:nil error:error];
    for (NSString *name in names) {
        if (!done) break;
        NSURL *take = name.length ? [takes URLByAppendingPathComponent:name isDirectory:NO] : nil;
        if (take && is_there(take)) {
            done = [files copyItemAtURL:take toURL:[audio URLByAppendingPathComponent:name isDirectory:NO] error:error];
            continue;
        }
        if (!folder) continue;
        NSError *problem = nil;
        FolderResult got = folder_fetch(folder, name, [NSFileCoordinator new], &problem);
        if (got == FolderMissing) continue;
        NSURL *from = [[folder URLByAppendingPathComponent:@"audio" isDirectory:YES] URLByAppendingPathComponent:name isDirectory:NO];
        __block BOOL copied = NO;
        __block NSError *failed = problem;
        if (got == FolderDone) {
            NSError *refused = nil;
            [[NSFileCoordinator new] coordinateReadingItemAtURL:from options:NSFileCoordinatorReadingWithoutChanges error:&refused byAccessor:^(NSURL *url) {
                NSError *e = nil;
                copied = [files copyItemAtURL:url toURL:[audio URLByAppendingPathComponent:name isDirectory:NO] error:&e];
                failed = e;
            }];
            if (refused) failed = refused;
        }
        done = copied;
        if (!done) give(error, failed);
    }
    // Last, so that a folder with a project.json is a whole project.
    done = done && [text writeToURL:project_of(to) options:NSDataWritingAtomic error:error];
    if (!done) [files removeItemAtURL:to error:NULL];
    return done;
}
