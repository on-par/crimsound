// The UIKit around the app: one window with Blood's own view controller, and a pinch, which that lacks. What is
// in the window is drawn by Blood. `ui` is Blood's package of that name, which scripts/build-blood.sh puts
// beside the build. Its surface is private to this file, so the file is included instead of compiled by itself.
#include "ios/BloodViewController.m"
#import "files.h"
#import "player.h"
#import "remote.h"
#import "speech.h"
#import "splash.h"

// As in src/app/app.blood and src/files/files.blood.
enum { Pinch = 1024, Remote = 1025, Speech = 1026, FileNews = 1280, PlayerNews = 1536 };

@interface ProjectController : BloodViewController
@end

@implementation ProjectController {
    ProjectFiles *_files;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    // Once it is a pinch, UIKit cancels the touches the surface got, which ends a drag that had begun.
    UIPinchGestureRecognizer *pinch = [[UIPinchGestureRecognizer alloc] initWithTarget:self action:@selector(pinch:)];
    // On the whole view, as a finger may be outside the safe area that the surface keeps to.
    [self.view addGestureRecognizer:pinch];
    __weak BloodSurface *surface = self.view.subviews.firstObject;
    player_begin(^{ [surface send:PlayerNews mods:0 a:0 b:0 text:nil]; });
    remote_begin(^{ [surface send:Remote mods:0 a:0 b:0 text:nil]; });
    speech_begin(^{ [surface send:Speech mods:0 a:0 b:0 text:nil]; });
    _files = [[ProjectFiles alloc] initWithController:self send:^BOOL(uint32_t news, int32_t a, NSData *text) {
        return [surface send:FileNews mods:news a:a b:0 text:text];
    }];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [_files flush];
}

- (void)pinch:(UIPinchGestureRecognizer *)recognizer {
    BOOL first = recognizer.state == UIGestureRecognizerStateBegan;
    if (first) recognizer.scale = 1;
    // With one finger left, the middle would jump to it.
    if (!first && (recognizer.state != UIGestureRecognizerStateChanged || recognizer.numberOfTouches < 2)) return;
    BloodSurface *surface = self.view.subviews.firstObject;
    [surface send:Pinch mods:first a:(int32_t)lrint(MIN(recognizer.scale, 1000) * 65536)
                b:fixed([recognizer locationInView:surface].x) text:nil];
}
@end

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@end
@implementation AppDelegate
@end

@interface SceneDelegate : UIResponder <UIWindowSceneDelegate>
@property(nonatomic) UIWindow *window;
@end

@implementation SceneDelegate
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    (void)session; (void)options;
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    // Blood gets the bytes of this file in blood_ios_open. The app never asks to write them.
    self.window.rootViewController = [[ProjectController alloc] initWithSnapshotURL:player_project()];
    [self.window makeKeyAndVisible];
    splash_over(self.window);
}
@end

int main(int argc, char **argv) {
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass(AppDelegate.class)); }
}
