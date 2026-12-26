// A project's folder on disk: reading `project.json`, replacing it so that it is whole at every moment, and copying a
// project. Foundation only, so that scripts/test-files.sh can run it on the Mac. May block: a provider downloads first.
#import <Foundation/Foundation.h>

typedef NS_ENUM(NSInteger, FolderResult) { FolderDone, FolderChanged, FolderMissing, FolderFailed };

/// The project file in `folder`: `FolderDone` with its bytes, or none in `data` if the folder is there without one,
/// `FolderMissing` if the folder is not there, or `FolderFailed` with an error.
FolderResult folder_read(NSURL *folder, NSFileCoordinator *coordinator, NSData **data, NSError **error);

/// Replaces the project file, but only if it still holds `expected`, nil for no file: else `FolderChanged`. What it
/// held is first kept beside it as `keep`, under a new name if `fresh` and there is one of that name already.
/// Whenever this is cut off, `project.json` holds all of the old text or all of the new.
FolderResult folder_write(NSURL *folder, NSData *expected, NSData *text, NSString *keep, BOOL fresh, NSError **error);

/// Waits until an audio file is on the device: `FolderDone`, `FolderMissing` or `FolderFailed`.
FolderResult folder_fetch(NSURL *folder, NSString *file, NSFileCoordinator *coordinator, NSError **error);

/// Builds a project in `to`, which must not exist, from `text` and the audio files that `folder` has. Files that are
/// nowhere are left out. One that cannot be downloaded now fails, and nothing is left at `to`. `folder` may be nil.
BOOL folder_copy(NSURL *folder, NSData *text, NSArray<NSString *> *files, NSURL *to, NSError **error);
