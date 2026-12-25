// One floating window per plugin whose editor is open.
#include "plugins.h"

@interface PluginWindow : NSObject <NSWindowDelegate>
- (instancetype)initWithPlugin:(Plugin *)plugin title:(NSString *)title;
- (void)open;
- (void)close;
- (void)retitle:(NSString *)title;
- (Plugin *)keyPlugin;
@end

static NSMutableDictionary<NSValue *, PluginWindow *> *windows;

static NSValue *key_of(Plugin *p) { return [NSValue valueWithPointer:p]; }

@implementation PluginWindow {
    Plugin *_plugin; // NULL once closed
    NSPanel *_panel;
    NSView *_view;
    id _owner;
}

- (instancetype)initWithPlugin:(Plugin *)plugin title:(NSString *)title {
    if (!(self = [super init])) return nil;
    _plugin = plugin;
    NSWindowStyleMask style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskUtilityWindow;
    _panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 420, 240) styleMask:style backing:NSBackingStoreBuffered defer:NO];
    _panel.title = title;
    _panel.floatingPanel = YES;
    _panel.releasedWhenClosed = NO;
    _panel.delegate = self;
    return self;
}

- (void)open {
    if (_view) {
        [_panel makeKeyAndOrderFront:nil];
        return;
    }
    __weak PluginWindow *weak = self;
    _plugin->kind->open_view(_plugin, ^(NSView *view, id owner, bool resizable) { [weak show:view owner:owner resizable:resizable]; });
    static NSPoint cascade;
    [_panel center];
    cascade = [_panel cascadeTopLeftFromPoint:cascade];
    [_panel makeKeyAndOrderFront:nil];
}

- (void)show:(NSView *)view owner:(id)owner resizable:(bool)resizable {
    if (!_plugin) return; // a view that arrived after its window was closed
    [self stopFollowing];
    _view = view;
    _owner = owner;
    NSRect visible = (_panel.screen ?: NSScreen.mainScreen).visibleFrame;
    if (resizable) {
        NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:view.bounds];
        scroll.documentView = view;
        scroll.hasVerticalScroller = YES;
        scroll.autohidesScrollers = YES;
        _panel.styleMask |= NSWindowStyleMaskResizable;
        _panel.contentView = scroll;
    } else {
        _panel.styleMask &= ~NSWindowStyleMaskResizable;
        NSView *frame = [[NSView alloc] initWithFrame:view.bounds];
        frame.autoresizesSubviews = NO;
        [view setFrameOrigin:NSZeroPoint];
        [frame addSubview:view];
        _panel.contentView = frame;
        view.postsFrameChangedNotifications = YES;
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(viewResized:) name:NSViewFrameDidChangeNotification object:view];
    }
    NSSize size = view.frame.size;
    if (resizable && size.height > visible.size.height * 0.8) size.height = visible.size.height * 0.8;
    [self resizeTo:size];
}

// By name: removing `self` altogether would also cut off the delegate messages, windowWillClose among them.
- (void)stopFollowing {
    [NSNotificationCenter.defaultCenter removeObserver:self name:NSViewFrameDidChangeNotification object:nil];
}

- (void)viewResized:(NSNotification *)note {
    (void)note;
    [self resizeTo:_view.frame.size];
}

// Keeps the title bar where it is.
- (void)resizeTo:(NSSize)size {
    if (size.width < 1 || size.height < 1 || NSEqualSizes(size, _panel.contentView.frame.size)) return;
    NSRect frame = [_panel frameRectForContentRect:(NSRect){NSZeroPoint, size}];
    frame.origin = NSMakePoint(NSMinX(_panel.frame), NSMaxY(_panel.frame) - NSHeight(frame));
    [_panel setFrame:frame display:YES];
}

- (void)windowWillClose:(NSNotification *)note {
    (void)note;
    if (!_plugin) return;
    PluginWindow *keep = self; // the dictionary may hold the last reference
    Plugin *p = _plugin;
    _plugin = NULL;
    [keep stopFollowing];
    plugin_stir(p, true); // the last look at what was done in it
    p->kind->close_view(p);
    _panel.contentView = [[NSView alloc] init];
    _view = nil;
    _owner = nil;
    [windows removeObjectForKey:key_of(p)];
}

- (void)close { [_panel close]; }
- (void)retitle:(NSString *)title { _panel.title = title; }
- (Plugin *)keyPlugin { return _panel.isKeyWindow ? _plugin : NULL; }
@end

int32_t plugin_window_open(Plugin *p, NSString *title) {
    @autoreleasepool {
        if (!windows) windows = [NSMutableDictionary dictionary];
        PluginWindow *w = windows[key_of(p)];
        if (!w) {
            w = [[PluginWindow alloc] initWithPlugin:p title:title];
            windows[key_of(p)] = w;
            plugin_log("info", "plugin.window", 0, p->id, @"opened");
        }
        [w open];
        return 0;
    }
}

bool plugin_window_showing(Plugin *p) { return windows[key_of(p)] != nil; }

void plugin_window_close(Plugin *p) {
    // Views hold on to their plugin, so they must be gone before it is destroyed.
    @autoreleasepool { [windows[key_of(p)] close]; }
}

void plugin_window_retitle(Plugin *p, NSString *title) { [windows[key_of(p)] retitle:title]; }

Plugin *plugin_window_key(void) {
    for (PluginWindow *w in windows.objectEnumerator)
        if (w.keyPlugin) return w.keyPlugin;
    return NULL;
}
