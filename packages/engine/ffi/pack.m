// The pack Plus: recorded instruments that the person downloads once. scripts/plus.py makes the file, a release on GitHub
// has it, and packages/dsp/pack.blood reads it. It is checked against its hash when it arrives, put in its place in one
// step, and mapped into memory. It is never unmapped, as a voice may be reading it.
#include "internal.h"
#include "daw_audio.h"
#include "pack.h"
#import <CommonCrypto/CommonDigest.h>
#import <Foundation/Foundation.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

// A pack that changes gets a new name, so that an app never finds one it was not made for.
#define PACK_NAME @"plus-1.bank"
#define PACK_URL @"https://github.com/on-par/crimsound/releases/download/sounds-plus-1/plus-1.bank"
#define PACK_BYTES 133190516
#define PACK_SHA256 "1a8f881ca9ee83b2868c8550fa0b9d278254be54109aff2c27c3152c0fded676"

typedef struct {
    size_t bytes;
    const uint8_t *at;
} Mapped;

static _Atomic(const Mapped *) mapped;
static _Atomic uint32_t state, why;
static _Atomic uint64_t arrived;

const uint8_t *pack_bytes(size_t *bytes) {
    const Mapped *m = atomic_load_explicit(&mapped, memory_order_acquire);
    *bytes = m ? m->bytes : 0;
    return m ? m->at : NULL;
}

static dispatch_queue_t pack_queue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("crimsound.pack", dispatch_queue_attr_make_with_qos_class(NULL, QOS_CLASS_UTILITY, 0)); });
    return queue;
}

// Reads a byte of every page, so that the audio thread does not wait for the disk.
static void touch(const Mapped *m) {
    size_t page = (size_t)getpagesize();
    static _Atomic uint8_t kept; // or the compiler leaves the reading out
    uint8_t sum = 0;
    for (size_t i = 0; i < m->bytes; i += page) sum ^= m->at[i];
    atomic_store(&kept, sum);
}

void pack_warm(void) {
    const Mapped *m = atomic_load_explicit(&mapped, memory_order_acquire);
    if (m) dispatch_async(pack_queue(), ^{ touch(m); });
}

static NSURL *pack_folder(void) {
    NSURL *base = [NSFileManager.defaultManager URLForDirectory:NSApplicationSupportDirectory inDomain:NSUserDomainMask appropriateForURL:nil create:YES error:NULL];
    return [base URLByAppendingPathComponent:@"CrimSound/Packs" isDirectory:YES];
}

static bool map_file(NSURL *file) {
    int fd = open(file.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return false;
    struct stat about;
    void *at = MAP_FAILED;
    if (fstat(fd, &about) == 0 && about.st_size > 0) at = mmap(NULL, (size_t)about.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
    close(fd);
    Mapped *m = at == MAP_FAILED ? NULL : malloc(sizeof *m);
    if (!m) return false;
    *m = (Mapped){.bytes = (size_t)about.st_size, .at = at};
    (void)madvise(at, m->bytes, MADV_WILLNEED);
    atomic_store_explicit(&mapped, m, memory_order_release);
    pack_warm();
    return true;
}

static bool is_whole(NSURL *file) {
    NSNumber *size = nil;
    return [file getResourceValue:&size forKey:NSURLFileSizeKey error:NULL] && size.unsignedLongLongValue == PACK_BYTES;
}

static bool is_genuine(NSURL *file) {
    if (!is_whole(file)) return false;
    NSInputStream *in = [NSInputStream inputStreamWithURL:file];
    [in open];
    CC_SHA256_CTX sum;
    CC_SHA256_Init(&sum);
    static uint8_t part[1 << 18]; // on the pack's queue only
    NSInteger got;
    while ((got = [in read:part maxLength:sizeof part]) > 0) CC_SHA256_Update(&sum, part, (CC_LONG)got);
    [in close];
    uint8_t hash[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(hash, &sum);
    char said[2 * sizeof hash + 1];
    for (size_t i = 0; i < sizeof hash; i++) snprintf(said + 2 * i, 3, "%02x", hash[i]);
    return got == 0 && strcmp(said, PACK_SHA256) == 0;
}

static void ended(uint32_t reason, int32_t status, const char *detail) {
    if (reason) daw_log("error", "pack.fetch", status, detail);
    atomic_store(&why, reason);
    size_t bytes;
    atomic_store(&state, reason ? DAW_PACK_NONE : pack_bytes(&bytes) ? DAW_PACK_READY : DAW_PACK_NONE);
}

// Its messages come on the pack's queue.
@interface PackFetch : NSObject <NSURLSessionDownloadDelegate>
@end

static NSURLSessionDownloadTask *fetching; // main thread, as is what a fetch that was cut off can go on from
static NSData *rest;

@implementation PackFetch
- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)task didWriteData:(int64_t)some totalBytesWritten:(int64_t)all totalBytesExpectedToWrite:(int64_t)expected {
    (void)session, (void)some, (void)expected;
    if (all > PACK_BYTES) [task cancel];
    atomic_store(&arrived, (uint64_t)all);
}
- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)task didFinishDownloadingToURL:(NSURL *)from {
    (void)session;
    NSHTTPURLResponse *said = (NSHTTPURLResponse *)task.response;
    if (said.statusCode != 200 && said.statusCode != 206) return ended(DAW_PACK_UNREACHED, (int32_t)said.statusCode, "the server did not have the pack");
    if (!is_genuine(from)) return ended(DAW_PACK_DAMAGED, 0, "what arrived is not the pack");
    NSFileManager *files = NSFileManager.defaultManager;
    NSURL *folder = pack_folder(), *place = [folder URLByAppendingPathComponent:PACK_NAME], *beside = [folder URLByAppendingPathComponent:PACK_NAME @".new"];
    NSError *error = nil;
    [files createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:nil error:NULL];
    [files removeItemAtURL:beside error:NULL];
    // It can be fetched again, so it takes no room in a backup.
    if (![files moveItemAtURL:from toURL:beside error:&error] || ![beside setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:&error] || rename(beside.fileSystemRepresentation, place.fileSystemRepresentation) != 0) return ended(DAW_PACK_NO_ROOM, (int32_t)error.code, "the pack could not be saved");
    size_t bytes;
    if (!pack_bytes(&bytes) && !map_file(place)) return ended(DAW_PACK_NO_ROOM, errno, "the pack could not be opened");
    daw_log("info", "pack.fetch", 0, "ready");
    ended(0, 0, "");
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    [session finishTasksAndInvalidate];
    NSData *kept = error.userInfo[NSURLSessionDownloadTaskResumeData];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (fetching != task) return;
        fetching = nil;
        rest = kept;
    });
    if (error) ended(error.code == NSURLErrorCancelled ? 0 : DAW_PACK_UNREACHED, (int32_t)error.code, "the pack could not be downloaded");
}
@end

void daw_midi_pack_open(void) {
    NSURL *place = [pack_folder() URLByAppendingPathComponent:PACK_NAME];
    size_t bytes;
    if (!pack_bytes(&bytes) && is_whole(place) && map_file(place)) atomic_store(&state, DAW_PACK_READY);
}

void daw_midi_pack_fetch(void) {
    if (fetching || atomic_load(&state) != DAW_PACK_NONE) return;
    atomic_store(&why, 0);
    atomic_store(&arrived, 0);
    atomic_store(&state, DAW_PACK_COMING);
    NSOperationQueue *queue = [NSOperationQueue new];
    queue.underlyingQueue = pack_queue();
    NSURLSession *session = [NSURLSession sessionWithConfiguration:NSURLSessionConfiguration.ephemeralSessionConfiguration delegate:[PackFetch new] delegateQueue:queue];
    fetching = rest ? [session downloadTaskWithResumeData:rest] : [session downloadTaskWithURL:[NSURL URLWithString:PACK_URL]];
    rest = nil;
    [fetching resume];
}

void daw_midi_pack_stop(void) {
    [fetching cancelByProducingResumeData:^(NSData *kept) { (void)kept; }];
}

void daw_midi_pack_remove(void) {
    if (atomic_load(&state) != DAW_PACK_READY) return;
    NSURL *place = [pack_folder() URLByAppendingPathComponent:PACK_NAME];
    NSError *error = nil;
    if (![NSFileManager.defaultManager removeItemAtURL:place error:&error] && error.code != NSFileNoSuchFileError) daw_log("error", "pack.remove", (int32_t)error.code, "the pack could not be removed");
    // What is in memory plays on until the program ends, and frees the disk then.
    else atomic_store(&state, DAW_PACK_NONE);
}

void daw_midi_pack_state(DawPack *out) {
    *out = (DawPack){.state = atomic_load(&state), .why = atomic_load(&why), .share = (float)((double)atomic_load(&arrived) / PACK_BYTES), .megabytes = (PACK_BYTES + 500000) / 1000000};
    size_t bytes;
    out->heard = pack_bytes(&bytes) != NULL;
}

int32_t daw_midi_pack_use(const uint8_t *path, size_t len) {
    NSString *name = [[NSString alloc] initWithBytes:path length:len encoding:NSUTF8StringEncoding];
    return name && map_file([NSURL fileURLWithPath:name]) ? 0 : -1;
}
