#import <UIKit/UIKit.h>

/// Picks, reads and writes project folders, and asks the user, as src/files/files.blood wishes.
@interface ProjectFiles : NSObject
/// `send` gives Blood news and returns NO if it cannot take any now. They wait for the next `flush` then.
- (instancetype)initWithController:(UIViewController *)controller send:(BOOL (^)(uint32_t news, int32_t a, NSData *text))send;
- (void)flush;
@end

// Besides crimsound_files_wish, called by src/record on the main thread. Recordings are made on the iPhone itself, and
// brought into the project's folder afterwards, which may be slow or out of reach.
// The path of a new file for a take of a track of this name. Its length, or below 0.
int64_t crimsound_files_take_path(const uint8_t *track, size_t track_len, uint8_t *out, size_t cap);
// The take is in the project's text now, or there was nothing in it. Until then the user is asked at the next start.
void crimsound_files_take_kept(void);
