#import <UIKit/UIKit.h>

/// Picks, reads and writes project folders, and asks the user, as src/files/files.blood wishes.
@interface ProjectFiles : NSObject
/// `send` gives Blood news and returns NO if it cannot take any now. They wait for the next `flush` then.
- (instancetype)initWithController:(UIViewController *)controller send:(BOOL (^)(uint32_t news, int32_t a, NSData *text))send;
- (void)flush;
@end
