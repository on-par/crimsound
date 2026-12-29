#import "files.h"
#import "player.h"
#import "project_folder.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

// As in src/files/files.blood, where they are explained.
enum { Started = 1, Opened, NotOpened, There, Gone, Written, Changed, Failed, Answered, Audio, Copied, Cancelled, Returned, Version, Folder, Named };
enum { Pick = 1, Last, OpenCopy, Accept, Look, Write, Ask, GetAudio, Copy, Draft, Resolved, Share, Leave, AskName, Menu };

static NSString *const Bookmark = @"project.bookmark", *const Name = @"project.name";

/// A folder the user chose, open to this app for as long as this lives.
@interface Place : NSObject
@property(nonatomic, readonly) NSURL *url;
/// What `project.json` held when it was last read or written here.
@property(atomic) NSData *there;
@end

@implementation Place {
    BOOL _scoped;
}
- (instancetype)initWithURL:(NSURL *)url {
    if ((self = [super init])) {
        _url = url;
        _scoped = [url startAccessingSecurityScopedResource];
    }
    return self;
}
- (void)dealloc { if (_scoped) [_url stopAccessingSecurityScopedResource]; }
@end

@interface ProjectFiles () <UIDocumentPickerDelegate>
@end

static __weak ProjectFiles *current;
/// The names of takes that no project has: those that were cut off, and last the one being recorded.
static NSString *const Taking = @"takes.recording";

static NSArray<NSString *> *cut_off(void) { return [NSUserDefaults.standardUserDefaults stringArrayForKey:Taking] ?: @[]; }

static void forget_take(NSString *name) {
    NSMutableArray *names = [cut_off() mutableCopy];
    [names removeObject:name];
    [NSUserDefaults.standardUserDefaults setObject:names forKey:Taking];
}

/// Where recordings are until their project's folder has them.
static NSURL *takes_folder(void) {
    NSFileManager *files = NSFileManager.defaultManager;
    NSURL *support = [files URLForDirectory:NSApplicationSupportDirectory inDomain:NSUserDomainMask appropriateForURL:nil create:YES error:NULL];
    NSURL *takes = [support URLByAppendingPathComponent:@"Takes" isDirectory:YES];
    [files createDirectoryAtURL:takes withIntermediateDirectories:YES attributes:nil error:NULL];
    return takes;
}

static BOOL is_there(NSURL *url) { return url && [NSFileManager.defaultManager fileExistsAtPath:url.path]; }

@implementation ProjectFiles {
    __weak UIViewController *_controller;
    BOOL (^_send)(uint32_t, int32_t, NSData *);
    NSMutableArray *_news;
    /// The folder worked on, and the one that was opened but not accepted yet.
    Place *_place, *_candidate;
    /// Where the open project was before it was moved. The engine may still read from there.
    NSMutableArray<Place *> *_before;
    /// The one whose project file is being read for Blood. One at a time, so that Blood never goes by another
    /// answer than the one `write` compares with.
    Place *_looking;
    NSURL *_copy;
    NSFileVersion *_version;
    /// Audio has a queue of its own, as a long download must not hold up saving.
    dispatch_queue_t _work, _fetch;
    NSFileCoordinator *_opening, *_fetching;
}

- (instancetype)initWithController:(UIViewController *)controller send:(BOOL (^)(uint32_t, int32_t, NSData *))send {
    if (!(self = [super init])) return nil;
    _controller = controller;
    _send = send;
    _news = [NSMutableArray array];
    _before = [NSMutableArray array];
    _work = dispatch_queue_create("crimsound.files", DISPATCH_QUEUE_SERIAL);
    _fetch = dispatch_queue_create("crimsound.audio", DISPATCH_QUEUE_SERIAL);
    current = self;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserver:self selector:@selector(returned) name:UIApplicationWillEnterForegroundNotification object:nil];
    [center addObserver:self selector:@selector(flush) name:UIApplicationDidBecomeActiveNotification object:nil];
    // A project named for a test comes before the last one.
    BOOL named = player_project_is_named(), known = !named && [NSUserDefaults.standardUserDefaults dataForKey:Bookmark] != nil;
    [self tell:Started a:known text:named ? nil : [NSData dataWithContentsOfURL:self.draft]];
    [self offerLostTake];
    return self;
}

/// A take that was being recorded when the app was ended is a file that can be played, but in no project. One is asked
/// about at a time.
- (void)offerLostTake {
    NSString *name = cut_off().firstObject;
    if (!name) return;
    NSURL *take = [takes_folder() URLByAppendingPathComponent:name isDirectory:NO];
    if (!is_there(take)) { forget_take(name); [self offerLostTake]; return; }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"A recording was cut off" message:[NSString stringWithFormat:@"CrimSound was ended while it recorded “%@”. What it had until then can still be saved.", name.stringByDeletingPathExtension] preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Save or Share..." style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) { (void)action; [self share:take.path]; }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Delete" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        (void)action;
        [NSFileManager.defaultManager removeItemAtURL:take error:NULL];
        forget_take(name);
        [self offerLostTake];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Not Now" style:UIAlertActionStyleCancel handler:nil]];
    [self show:alert];
}

// News for Blood

- (void)tell:(uint32_t)news a:(int32_t)a text:(NSData *)text {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self->_news addObject:@[@(news), @(a), text ?: NSData.data]];
        [self flush];
    });
}

- (void)flush {
    dispatch_async(dispatch_get_main_queue(), ^{
        while (self->_news.count) {
            NSArray *first = self->_news[0];
            if (!self->_send([first[0] unsignedIntValue], [first[1] intValue], first[2])) return;
            [self->_news removeObjectAtIndex:0];
        }
    });
}

- (void)returned { [self tell:Returned a:0 text:nil]; }

static NSData *utf8(NSString *text) { return [text dataUsingEncoding:NSUTF8StringEncoding]; }

static NSData *joined(NSString *name, NSData *rest) {
    NSMutableData *all = [utf8(name) mutableCopy];
    [all appendBytes:"" length:1];
    if (rest) [all appendData:rest];
    return all;
}

static NSData *reason(NSError *error) { return utf8(error.localizedDescription ?: @"The files could not be reached."); }

/// Does file work that goes on for a while when the user leaves the app.
- (void)work:(void (^)(void))block {
    UIApplication *app = UIApplication.sharedApplication;
    __block UIBackgroundTaskIdentifier task = [app beginBackgroundTaskWithExpirationHandler:^{ [app endBackgroundTask:task]; task = UIBackgroundTaskInvalid; }];
    dispatch_async(_work, ^{
        block();
        dispatch_async(dispatch_get_main_queue(), ^{ if (task != UIBackgroundTaskInvalid) [app endBackgroundTask:task]; });
    });
}

// Wishes from Blood

- (void)wish:(uint32_t)what a:(NSData *)a b:(NSData *)b {
    NSString *text = [[NSString alloc] initWithData:a encoding:NSUTF8StringEncoding] ?: @"";
    NSArray<NSString *> *parts = [text componentsSeparatedByString:@"\0"];
    switch (what) {
        case Pick: [self stopOpening]; [self pick]; break;
        case Last: [self openLast]; break;
        case OpenCopy: [self open:_copy]; break;
        case Accept: [self accept]; break;
        case Look: [self look]; break;
        case Write: [self write:b keep:text]; break;
        case Ask: [self ask:parts menu:NO]; break;
        case Menu: [self ask:parts menu:YES]; break;
        case GetAudio: [self getAudio:parts]; break;
        case Copy: [self copy:b name:parts[0] files:[parts subarrayWithRange:NSMakeRange(1, parts.count - 1)]]; break;
        case Draft: [self keep:b]; break;
        case Resolved: [self resolve]; break;
        case Share: [self share:text]; break;
        case Leave: [self leave]; break;
        case AskName: [self askName:parts]; break;
    }
}

- (void)show:(UIViewController *)shown {
    UIViewController *top = _controller;
    while (top.presentedViewController) top = top.presentedViewController;
    // UIKit refuses while another one is on its way in or out.
    if (!top.view.window || top.isBeingDismissed || top.isBeingPresented) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 5), dispatch_get_main_queue(), ^{ [self show:shown]; });
        return;
    }
    [top presentViewController:shown animated:YES completion:nil];
}

/// `menu` for a list that comes up from the bottom, with nothing to read first.
- (void)ask:(NSArray<NSString *> *)parts menu:(BOOL)menu {
    if (parts.count < 3) return;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:parts[0] message:parts[1].length ? parts[1] : nil preferredStyle:menu ? UIAlertControllerStyleActionSheet : UIAlertControllerStyleAlert];
    // Where it would hang from on a screen that is wide enough for that.
    alert.popoverPresentationController.sourceView = _controller.view;
    alert.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(_controller.view.bounds), CGRectGetMidY(_controller.view.bounds), 1, 1);
    for (NSUInteger i = 2; i < parts.count; i++) {
        BOOL loses = [parts[i] hasPrefix:@"!"];
        UIAlertActionStyle style = i + 1 == parts.count ? UIAlertActionStyleCancel : loses ? UIAlertActionStyleDestructive : UIAlertActionStyleDefault;
        [alert addAction:[UIAlertAction actionWithTitle:loses ? [parts[i] substringFromIndex:1] : parts[i] style:style handler:^(UIAlertAction *action) {
            (void)action;
            [self tell:Answered a:(int32_t)i - 2 text:nil];
        }]];
    }
    [self show:alert];
}

- (void)askName:(NSArray<NSString *> *)parts {
    if (parts.count < 4) return;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:parts[0] message:parts[1] preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = parts[2];
        field.autocapitalizationType = UITextAutocapitalizationTypeWords;
        field.clearButtonMode = UITextFieldViewModeWhileEditing;
        field.accessibilityLabel = @"Name";
    }];
    __weak UIAlertController *asked = alert;
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:^(UIAlertAction *action) {
        (void)action;
        [self tell:Cancelled a:0 text:nil];
    }]];
    UIAlertAction *go = [UIAlertAction actionWithTitle:parts[3] style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        (void)action;
        NSString *name = asked.textFields.firstObject.text;
        // Folder names end at 255 bytes, and a provider may add to them.
        while ([name lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > 200) name = [name substringToIndex:[name rangeOfComposedCharacterSequenceAtIndex:name.length - 1].location];
        [self tell:Named a:0 text:utf8(name.length ? name : parts[2])];
    }];
    [alert addAction:go];
    alert.preferredAction = go;
    [self show:alert];
}

// Opening

- (void)pick {
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeFolder]];
    picker.delegate = self;
    [self show:picker];
}

- (void)documentPicker:(UIDocumentPickerViewController *)picker didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    (void)picker;
    if (_copy) {
        // The copy that was built has been moved to where the user wants it.
        [NSFileManager.defaultManager removeItemAtURL:_copy.URLByDeletingLastPathComponent error:NULL];
        _copy = urls.firstObject;
        [self tell:Copied a:0 text:nil];
    } else [self open:urls.firstObject];
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)picker {
    (void)picker;
    if (_copy) [NSFileManager.defaultManager removeItemAtURL:_copy.URLByDeletingLastPathComponent error:NULL];
    _copy = nil;
    [self tell:Cancelled a:0 text:nil];
}

- (void)stopOpening {
    [_opening cancel];
    _candidate = nil;
}

- (void)open:(NSURL *)url {
    [self stopOpening];
    _copy = nil;
    Place *place = [[Place alloc] initWithURL:url];
    _candidate = place;
    NSFileCoordinator *coordinator = _opening = [NSFileCoordinator new];
    NSString *name = url.lastPathComponent ?: @"";
    [self work:^{
        NSData *data = nil;
        NSError *error = nil;
        FolderResult result = folder_read(url, coordinator, &data, &error);
        place.there = data;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self->_candidate != place) return; // the user has chosen another one since
            if (data) [self tell:Opened a:0 text:joined(name, data)];
            else [self tell:NotOpened a:0 text:joined(name, result == FolderDone ? utf8(@"There is no project here: it has no project.json.") : result == FolderMissing ? utf8(@"The folder is not there.") : reason(error))];
        });
    }];
}

/// The folder of the last time, wherever it has been moved since, or nil.
- (NSURL *)remembered {
    NSData *bookmark = [NSUserDefaults.standardUserDefaults dataForKey:Bookmark];
    return bookmark ? [NSURL URLByResolvingBookmarkData:bookmark options:0 relativeToURL:nil bookmarkDataIsStale:NULL error:NULL] : nil;
}

- (void)openLast {
    NSURL *url = [self remembered];
    if (url) { [self open:url]; return; }
    NSString *name = [NSUserDefaults.standardUserDefaults stringForKey:Name] ?: @"The last project";
    [self tell:NotOpened a:0 text:joined(name, utf8(@"Its folder was moved, renamed or deleted, or its provider is not there."))];
}

- (void)accept {
    if (!_candidate) {
        // The same folder, read again after it was changed elsewhere. Blood drops news of its audio until it is told the path.
        if (_place) [self tellFolder];
        return;
    }
    // The engine has let go of the old folder: Blood saw to that in the event that wished for this.
    [_before removeAllObjects];
    _place = _candidate;
    _looking = nil;
    _candidate = nil;
    [_fetching cancel];
    NSURL *url = _place.url;
    NSError *error = nil;
    NSData *bookmark = [url bookmarkDataWithOptions:0 includingResourceValuesForKeys:nil relativeToURL:nil error:&error];
    if (!bookmark) NSLog(@"CrimSound: this project will not be opened again by itself: %@", error);
    [NSUserDefaults.standardUserDefaults setObject:bookmark forKey:Bookmark];
    [NSUserDefaults.standardUserDefaults setObject:url.lastPathComponent forKey:Name];
    [self tellFolder];
    [self work:^{ [self findVersion:url]; }];
}

/// The example is open now, and changes to it must not end up in the folder before.
- (void)leave {
    [self stopOpening];
    [_fetching cancel];
    _fetching = nil;
    [_before removeAllObjects];
    _place = _looking = nil;
}

- (void)share:(NSString *)path {
    UIActivityViewController *sheet = [[UIActivityViewController alloc] initWithActivityItems:@[[NSURL fileURLWithPath:path]] applicationActivities:nil];
    [self show:sheet];
}

- (void)tellFolder { [self tell:Folder a:0 text:utf8(_place.url.path)]; }

/// Two devices that save while offline each keep their own: iCloud shows one, and holds on to the other.
- (void)findVersion:(NSURL *)folder {
    NSFileVersion *version = [NSFileVersion unresolvedConflictVersionsOfItemAtURL:[folder URLByAppendingPathComponent:@"project.json"]].firstObject;
    if (!version) return;
    __block NSData *data = nil;
    [[NSFileCoordinator new] coordinateReadingItemAtURL:version.URL options:NSFileCoordinatorReadingWithoutChanges error:NULL byAccessor:^(NSURL *url) { data = [NSData dataWithContentsOfURL:url]; }];
    if (!data) return;
    NSString *when = [NSDateFormatter localizedStringFromDate:version.modificationDate ?: NSDate.date dateStyle:NSDateFormatterMediumStyle timeStyle:NSDateFormatterShortStyle];
    NSString *who = [NSString stringWithFormat:@"%@, %@", version.localizedNameOfSavingComputer ?: @"another device", when];
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_version = version;
        [self tell:Version a:0 text:joined(who, data)];
    });
}

- (void)resolve {
    _copy = nil;
    _version.resolved = YES;
    _version = nil;
}

// Saving

- (void)look {
    if (!_place || ![_place.url checkResourceIsReachableAndReturnError:NULL]) {
        NSURL *url = [self remembered];
        if (url) {
            BOOL moved = ![url.path isEqual:_place.url.path];
            if (_place) [_before addObject:_place];
            _place = [[Place alloc] initWithURL:url];
            if (moved) [self tellFolder];
        }
    }
    Place *place = _place;
    if (!place) { [self tell:Gone a:0 text:nil]; return; }
    if (_looking == place) return;
    _looking = place;
    [self work:^{
        NSData *data = nil;
        NSError *error = nil;
        FolderResult result = folder_read(place.url, [NSFileCoordinator new], &data, &error);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self->_looking != place) return;
            self->_looking = nil;
            place.there = data;
            if (result == FolderDone) [self tell:There a:data != nil text:data];
            else if (result == FolderMissing) [self tell:Gone a:0 text:nil];
            else [self tell:Failed a:0 text:reason(error)];
        });
    }];
}

- (void)write:(NSData *)text keep:(NSString *)keep {
    Place *place = _place;
    NSData *expected = place.there;
    BOOL fresh = ![keep hasSuffix:@".bak"];
    [self work:^{
        NSError *error = nil;
        FolderResult result = folder_write(place.url, expected, text, keep, fresh, &error);
        if (result == FolderDone) place.there = text;
        [self tell:result == FolderDone ? Written : result == FolderFailed ? Failed : Changed a:0 text:result == FolderFailed ? reason(error) : nil];
    }];
}

- (void)copy:(NSData *)text name:(NSString *)name files:(NSArray<NSString *> *)files {
    Place *place = _place;
    [self work:^{
        NSFileManager *manager = NSFileManager.defaultManager;
        NSURL *folder = [[manager.temporaryDirectory URLByAppendingPathComponent:NSUUID.UUID.UUIDString isDirectory:YES] URLByAppendingPathComponent:name isDirectory:YES];
        BOOL reachable = [place.url checkResourceIsReachableAndReturnError:NULL];
        NSError *error = nil;
        if (!folder_copy(place ? (reachable ? place.url : nil) : player_project().URLByDeletingLastPathComponent, takes_folder(), text, files, folder, &error)) { [self tell:Failed a:0 text:reason(error)]; return; }
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_copy = folder;
            UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForExportingURLs:@[folder] asCopy:NO];
            picker.delegate = self;
            // Beside the project. It would begin inside, where the user was last.
            picker.directoryURL = place.url.URLByDeletingLastPathComponent;
            [self show:picker];
        });
    }];
}

- (NSURL *)draft {
    NSURL *support = [NSFileManager.defaultManager URLForDirectory:NSApplicationSupportDirectory inDomain:NSUserDomainMask appropriateForURL:nil create:YES error:NULL];
    return [support URLByAppendingPathComponent:@"draft.json"];
}

- (void)keep:(NSData *)draft {
    NSError *error = nil;
    if (!draft.length) [NSFileManager.defaultManager removeItemAtURL:self.draft error:NULL];
    else if (![draft writeToURL:self.draft options:NSDataWritingAtomic error:&error]) NSLog(@"CrimSound: the change is not kept for the next start: %@", error);
}

// Audio

- (void)getAudio:(NSArray<NSString *> *)names {
    Place *place = _place;
    if (!place) return;
    [_fetching cancel];
    NSFileCoordinator *coordinator = _fetching = [NSFileCoordinator new];
    dispatch_async(_fetch, ^{
        for (NSString *name in names) {
            NSURL *take = name.length ? [takes_folder() URLByAppendingPathComponent:name isDirectory:NO] : nil;
            NSError *stuck = nil;
            int32_t state = 3;
            if (is_there(take) && !folder_keep(place.url, take, &stuck)) NSLog(@"CrimSound: a recording is not in the project's folder yet: %@", stuck);
            else {
                FolderResult result = folder_fetch(place.url, name, coordinator, NULL);
                state = result == FolderDone ? 0 : result == FolderMissing ? 1 : 2;
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                // Not of a project that was closed since, nor of a round that a newer one has replaced.
                if (self->_fetching == coordinator) [self tell:Audio a:state text:joined(place.url.path, utf8(name))];
            });
        }
    });
}
@end

/// Blood calls this in the middle of an event, which must be over before UIKit gets to do anything.
void crimsound_files_wish(uint32_t what, const uint8_t *a, size_t a_len, const uint8_t *b, size_t b_len) {
    NSData *first = [NSData dataWithBytes:a length:a_len], *second = [NSData dataWithBytes:b length:b_len];
    dispatch_async(dispatch_get_main_queue(), ^{ [current wish:what a:first b:second]; });
}

int64_t crimsound_files_take_path(const uint8_t *track, size_t track_len, uint8_t *out, size_t cap) {
    NSString *name = [[NSString alloc] initWithBytes:track length:track_len encoding:NSUTF8StringEncoding];
    while ([name lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > 150) name = [name substringToIndex:[name rangeOfComposedCharacterSequenceAtIndex:name.length - 1].location];
    NSDateFormatter *stamp = [NSDateFormatter new];
    stamp.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    stamp.dateFormat = @"yyyy-MM-dd HH.mm.ss";
    NSString *file = [NSString stringWithFormat:@"%@ %@", name.length ? name : @"Take", [stamp stringFromDate:NSDate.date]];
    NSURL *url = [[takes_folder() URLByAppendingPathComponent:file isDirectory:NO] URLByAppendingPathExtension:@"wav"];
    const char *path = url.fileSystemRepresentation;
    size_t n = strlen(path);
    if (n > cap) return -1;
    memcpy(out, path, n);
    [NSUserDefaults.standardUserDefaults setObject:[cut_off() arrayByAddingObject:url.lastPathComponent] forKey:Taking];
    return (int64_t)n;
}

static int64_t give_path(NSURL *url, uint8_t *out, size_t cap) {
    if (!url) return -1;
    const char *path = url.fileSystemRepresentation;
    size_t n = strlen(path);
    if (n > cap) return -1;
    memcpy(out, path, n);
    return (int64_t)n;
}

int64_t crimsound_files_guide_path(const uint8_t *phrase, size_t phrase_len, uint8_t *out, size_t cap) {
    NSString *name = [[NSString alloc] initWithBytes:phrase length:phrase_len encoding:NSUTF8StringEncoding];
    return give_path([NSBundle.mainBundle URLForResource:name withExtension:@"wav" subdirectory:@"voice"], out, cap);
}

int64_t crimsound_files_guide_copy_path(const uint8_t *file, size_t file_len, uint8_t *out, size_t cap) {
    NSString *name = [[NSString alloc] initWithBytes:file length:file_len encoding:NSUTF8StringEncoding];
    return give_path(name.length ? [takes_folder() URLByAppendingPathComponent:name isDirectory:NO] : nil, out, cap);
}

void crimsound_files_take_kept(void) {
    NSString *last = cut_off().lastObject;
    if (last) forget_take(last);
}
