// BattyTestBootstrap.h

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// NULL when `+[CNContactStore initialize]`, which opens the user's address book, is replaced in
/// this process or the class isn't loaded; otherwise why it isn't replaced.
const char *_Nullable BattyContactsGuardProblem(void);

/// This process's own folder in the user's temporary folder, removed when the process ends.
NSString *BattyTestFolder(void);

/// The name of the folder of the process `pid` that started `start` microseconds after 1970.
NSString *BattyTestFolderName(pid_t pid, int64_t start);

/// Makes the folder and marks it as made under this name.
BOOL BattyMakeTestFolder(NSString *path);

/// Removes the folders in `parent` that `BattyMakeTestFolder` made for a process that has ended, and
/// returns their names. A killed process leaves its folder; the next run removes it with this.
NSArray<NSString *> *BattyRemoveFoldersOfDeadRuns(NSString *parent);

/// The same for one folder, `name` in `parent`, both open. Returns whether it was removed. Leaves
/// `folder` open, and unlocked unless someone else holds its lock.
BOOL BattyRemoveFolderOfDeadRun(int parent, int folder, const char *name);

/// Notes what this process makes in some folders, but not in `own`, an existing folder inside one of
/// them. The paths must be free of links. It doesn't see what a program that it started makes.
NS_SWIFT_NONISOLATED @interface BattyFolderWatch : NSObject
- (instancetype)initWithFolders:(NSArray<NSString *> *)folders own:(NSString *)own NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
/// Ends the watch and returns what the process made there and that still exists, outermost first.
- (NSArray<NSString *> *)stop;
@end

NS_ASSUME_NONNULL_END
