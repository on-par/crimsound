// The connection itself is in packages/remote-link.
#import "remote.h"
#import <UIKit/UIKit.h>
#include <stdatomic.h>
#include "link.h"

static void (^look_now)(void);
static atomic_bool due;

static void look(void) {
    atomic_store(&due, false);
    // The phone stands beside a microphone, and nobody touches it during a take.
    UIApplication.sharedApplication.idleTimerDisabled = crl_state() == 2;
    look_now();
}

static void news(void) {
    if (!atomic_exchange(&due, true)) dispatch_async(dispatch_get_main_queue(), ^{ look(); });
}

void remote_begin(void (^now)(void)) {
    look_now = now;
    crl_on_news(news);
    [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *t) { (void)t; look(); }];
    // iOS stops the app soon after, or lets it go on while it plays, but then the surface takes no events. Either way
    // nobody serves the connection, which would only hold up the Mac.
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:nil usingBlock:^(NSNotification *n) { (void)n; crl_rest(1); }];
    [nc addObserverForName:UIApplicationWillEnterForegroundNotification object:nil queue:nil usingBlock:^(NSNotification *n) { (void)n; crl_rest(0); }];
}
