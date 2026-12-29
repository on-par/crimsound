// Where the recordings of the guide track's voice are: packages/session/voice.
#include "daw_mac.h"
#import <Foundation/Foundation.h>

int64_t daw_guide_path(const uint8_t *phrase, size_t len, uint8_t *out, size_t cap) {
    @autoreleasepool {
        NSString *file = [[[NSString alloc] initWithBytes:phrase length:len encoding:NSUTF8StringEncoding] stringByAppendingPathExtension:@"wav"];
        if (!file) return 0;
        // In the bundle, or in the checkout that the program was built or started in.
        NSString *beside = NSBundle.mainBundle.executablePath.stringByResolvingSymlinksInPath.stringByDeletingLastPathComponent;
        for (NSString *place in @[
            [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"Guide"],
            [beside stringByAppendingPathComponent:@"../packages/session/voice"],
            [NSFileManager.defaultManager.currentDirectoryPath stringByAppendingPathComponent:@"packages/session/voice"]
        ]) {
            NSString *path = [place stringByAppendingPathComponent:file];
            if (![NSFileManager.defaultManager fileExistsAtPath:path]) continue;
            size_t n = strlen(path.fileSystemRepresentation);
            if (n > cap) return 0;
            memcpy(out, path.fileSystemRepresentation, n);
            return (int64_t)n;
        }
        return 0;
    }
}
