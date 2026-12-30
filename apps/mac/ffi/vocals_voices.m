// Which voice sings: the ways the singer that came with the setup can sound, and what the user has added: other
// DiffSinger singers in Vocals/bank, and converters (RVC v2 as ONNX) in Vocals/voices. A voice is named by what
// render.py takes: "sing:BANK:TIMBRE:MODE", or the path of a converter. The last choice is remembered.
// Everything here belongs to the main thread.
#include "mac.h"
#import <Cocoa/Cocoa.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

NSURL *vocals_home(void); // vocals_setup.m
NSPopUpButton *vocals_voice_menu(NSRect frame); // for song.m, and the others for vocals.m
NSString *vocals_voice(void);
void vocals_add_converter(void (^then)(NSString *voice)); // nil if none was added

static NSString *const CHOICE = @"vocalVoice", *const FIRST = @"sing:Chiaki:natural:", *const ADD = @"add";

static NSArray<NSString *> *names_in(NSURL *folder) {
    NSArray *all = [NSFileManager.defaultManager contentsOfDirectoryAtPath:folder.path error:nil] ?: @[];
    return [all sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
}

static bool is_singer(NSURL *folder) {
    return [NSFileManager.defaultManager fileExistsAtPath:[folder URLByAppendingPathComponent:@"dsconfig.yaml"].path];
}

// What a singer's own configuration calls its modes, such as soft or power: the list under "speakers:".
static NSArray<NSString *> *modes_of(NSURL *singer) {
    NSString *text = [NSString stringWithContentsOfURL:[singer URLByAppendingPathComponent:@"dsconfig.yaml"] encoding:NSUTF8StringEncoding error:nil];
    NSMutableArray *modes = [NSMutableArray array];
    BOOL inside = NO;
    for (NSString *raw in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSString *line = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (!line.length) continue;
        if (inside && [line hasPrefix:@"- "]) {
            NSString *path = [[line substringFromIndex:2] stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@" '\""]];
            [modes addObject:[path stringByReplacingOccurrencesOfString:@"\\" withString:@"/"].lastPathComponent];
        } else inside = [line isEqualToString:@"speakers:"];
    }
    return modes;
}

static void add_item(NSMenu *menu, NSString *title, NSString *voice) {
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title action:nil keyEquivalent:@""];
    item.representedObject = voice;
    [menu addItem:item];
}

// As render.py's TIMBRES.
static NSArray<NSString *> *timbre_names(void) { return @[@"natural", @"soft", @"powerful"]; }

// As render.py's LOW: a man's voice, which sings a high melody an octave lower.
static NSString *title_of(NSString *singer, NSString *mode) {
    BOOL low = [singer isEqualToString:@"Lem"] && [mode isEqualToString:@"Quoll"];
    return [NSString stringWithFormat:low ? @"%@: %@ (male, low)" : @"%@: %@", singer, mode];
}

static void fill(NSPopUpButton *button) {
    NSMenu *menu = [NSMenu new];
    NSArray<NSString *> *timbres = @[@"CHiAKi: Natural", @"CHiAKi: Soft and breathy", @"CHiAKi: Powerful"];
    for (NSUInteger i = 0; i < timbres.count; i++) add_item(menu, timbres[i], [NSString stringWithFormat:@"sing:Chiaki:%@:", timbre_names()[i]]);
    NSURL *banks = [vocals_home() URLByAppendingPathComponent:@"bank"];
    for (NSString *name in names_in(banks)) {
        NSURL *singer = [banks URLByAppendingPathComponent:name];
        if ([name isEqualToString:@"Chiaki"] || [name containsString:@":"] || !is_singer(singer)) continue;
        NSArray<NSString *> *modes = modes_of(singer);
        if (modes.count < 2) add_item(menu, name, [NSString stringWithFormat:@"sing:%@:natural:", name]);
        else for (NSString *mode in modes) add_item(menu, title_of(name, mode), [NSString stringWithFormat:@"sing:%@:natural:%@", name, mode]);
    }
    NSURL *converters = [vocals_home() URLByAppendingPathComponent:@"voices"];
    for (NSString *name in names_in(converters))
        if ([name.pathExtension.lowercaseString isEqualToString:@"onnx"])
            add_item(menu, [name.stringByDeletingPathExtension stringByAppendingString:@" (converted)"], [converters URLByAppendingPathComponent:name].path);
    [menu addItem:NSMenuItem.separatorItem];
    add_item(menu, @"Add a Voice…", ADD);
    button.menu = menu;
    NSInteger at = [button indexOfItemWithRepresentedObject:vocals_voice()];
    [button selectItemAtIndex:MAX(at, 0)];
}

// The voice chosen last, if it is still there and still has that way to sound.
NSString *vocals_voice(void) {
    NSString *voice = [NSUserDefaults.standardUserDefaults stringForKey:CHOICE];
    NSArray<NSString *> *parts = [voice componentsSeparatedByString:@":"];
    if ([voice hasPrefix:@"sing:"]) return parts.count == 4 && [timbre_names() containsObject:parts[2]] && is_singer([[vocals_home() URLByAppendingPathComponent:@"bank"] URLByAppendingPathComponent:parts[1]]) ? voice : FIRST;
    return voice && [NSFileManager.defaultManager fileExistsAtPath:voice] ? voice : FIRST;
}

static void keep(NSString *voice) { [NSUserDefaults.standardUserDefaults setObject:voice forKey:CHOICE]; }

static void ask_for(NSString *message, BOOL folders, void (^then)(NSURL *chosen)) {
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.message = message;
    panel.prompt = @"Add";
    panel.canChooseDirectories = folders;
    UTType *onnx = [UTType typeWithFilenameExtension:@"onnx"];
    // A folder is no .onnx file: with that type alone the panel lets no folder be chosen, and Add stays grey.
    if (onnx) panel.allowedContentTypes = folders ? @[onnx, UTTypeFolder] : @[onnx];
    app_ask_file(panel, then);
}

// Copies what was chosen to the voices. Returns its place there, or nil and says why.
static NSURL *copy_in(NSURL *from, NSString *folder) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *into = [vocals_home() URLByAppendingPathComponent:folder];
    NSURL *to = [into URLByAppendingPathComponent:[from.lastPathComponent stringByReplacingOccurrencesOfString:@":" withString:@"-"]];
    if ([to.path isEqualToString:from.path]) return to;
    NSError *error = nil;
    [fm createDirectoryAtURL:into withIntermediateDirectories:YES attributes:nil error:&error];
    if ([fm fileExistsAtPath:to.path]) {
        NSAlert *there = [NSAlert new];
        there.messageText = @"There is already a voice of this name";
        there.informativeText = @"CrimSound will use the one that is there. To add the other one, give it a new name first.";
        app_ask(there, nil);
        return to;
    }
    if ([fm copyItemAtURL:from toURL:to error:&error]) return to;
    [fm removeItemAtURL:to error:nil];
    app_ask([NSAlert alertWithError:error], nil);
    return nil;
}

void vocals_add_converter(void (^then)(NSString *voice)) {
    ask_for(@"Choose a trusted RVC v2 ONNX voice you have permission to use.", NO, ^(NSURL *file) {
        NSString *voice = file ? copy_in(file, @"voices").path : nil;
        if (voice) keep(voice);
        then(voice);
    });
}

static void add_voice(NSURL *chosen) {
    if ([chosen.pathExtension.lowercaseString isEqualToString:@"onnx"]) {
        NSURL *file = copy_in(chosen, @"voices");
        if (file) keep(file.path);
        return;
    }
    // Unpacking often leaves a folder around the singer's.
    NSURL *singer = chosen;
    if (!is_singer(singer)) for (NSString *name in names_in(chosen)) if (is_singer([chosen URLByAppendingPathComponent:name])) { singer = [chosen URLByAppendingPathComponent:name]; break; }
    if (!is_singer(singer)) {
        NSAlert *no = [NSAlert new];
        no.messageText = @"This folder has no DiffSinger singer";
        no.informativeText = @"Choose the folder with the file dsconfig.yaml in it. If the singer came as a zip file, open it in the Finder first.";
        app_ask(no, nil);
        return;
    }
    singer = copy_in(singer, @"bank");
    if (!singer) return;
    NSArray<NSString *> *modes = modes_of(singer);
    keep([NSString stringWithFormat:@"sing:%@:natural:%@", singer.lastPathComponent, modes.count > 1 ? modes[0] : @""]);
}

@interface VoiceMenu : NSPopUpButton
@end
@implementation VoiceMenu
- (void)chosen {
    NSString *voice = self.selectedItem.representedObject;
    if ([voice isEqualToString:ADD]) {
        ask_for(@"Choose the folder of a DiffSinger singer, or an RVC v2 ONNX voice. Add only voices you trust and have permission to use.", YES, ^(NSURL *file) {
            if (file) add_voice(file);
            fill(self);
        });
    } else if (voice) keep(voice);
}
@end

NSPopUpButton *vocals_voice_menu(NSRect frame) {
    VoiceMenu *button = [[VoiceMenu alloc] initWithFrame:frame pullsDown:NO];
    fill(button);
    button.target = button;
    button.action = @selector(chosen);
    button.accessibilityLabel = @"Voice";
    return button;
}
