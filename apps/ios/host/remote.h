// What the remote control needs of UIKit.
#import <Foundation/Foundation.h>

// Calls `look` on the main thread whenever there may be news from the Mac, and twice a second.
void remote_begin(void (^look)(void));
