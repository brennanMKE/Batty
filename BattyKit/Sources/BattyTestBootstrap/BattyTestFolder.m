// BattyTestFolder.m

#import <CoreServices/CoreServices.h>
#import <Foundation/Foundation.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#import <objc/runtime.h>
#include <sys/attr.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/xattr.h>
#include <unistd.h>

#import "BattyTestBootstrap.h"
#import "BattyTestFolder.h"

// The folder's name must stay short: a socket's path has room for 103 characters, and the user's
// temporary folder takes 49 of them.
static NSString *const namePrefix = @"batty-ut-";
static const char *const markName = "co.sstools.batty.unit-test-run";

static NSString *userFolder = nil;
static NSString *testFolder = nil;
static int openTestFolder = -1;
static pid_t testProcess = 0;
static dispatch_group_t startWork = nil;
static BattyFolderWatch *watch = nil;

// Microseconds since 1970 at which the process started: 0 when there is no such process, -1 when
// the system doesn't say.
static int64_t BattyProcessStart(pid_t pid) {
    struct kinfo_proc info = {0};
    size_t size = sizeof(info);
    int query[] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, pid};
    if (sysctl(query, 4, &info, &size, NULL, 0) != 0) {
        return -1;
    }
    if (size == 0) {
        return 0;
    }
    struct timeval start = info.kp_proc.p_starttime;
    return size == sizeof(info) && start.tv_sec > 0 ? (int64_t)start.tv_sec * 1000000 + start.tv_usec : -1;
}

NSString *BattyTestFolderName(pid_t pid, int64_t start) {
    return [NSString stringWithFormat:@"%@%d-%llx", namePrefix, pid, (unsigned long long)start];
}

BOOL BattyMakeTestFolder(NSString *path) {
    const char *name = path.lastPathComponent.UTF8String;
    return mkdir(path.fileSystemRepresentation, 0700) == 0
        && setxattr(path.fileSystemRepresentation, markName, name, strlen(name), 0, XATTR_NOFOLLOW) == 0;
}

// Everything that has to be true before a folder is removed, asked of the open folder and not of its
// path. The name says whose it is, and the mark says that this file made it under that name. The
// lock doesn't depend on clocks or process lists: a process holds its own folder's until it ends.
static BOOL BattyIsFolderOfDeadRun(int folder, const char *name, dev_t volume) {
    int pid = 0;
    unsigned long long start = 0;
    if (sscanf(name + namePrefix.length, "%d-%llx", &pid, &start) != 2 || pid <= 0 || start == 0
        || start > INT64_MAX || strcmp(BattyTestFolderName(pid, (int64_t)start).UTF8String, name) != 0) {
        return NO;
    }
    struct stat info;
    if (fstat(folder, &info) != 0 || info.st_uid != geteuid() || info.st_dev != volume) {
        return NO;
    }
    char mark[64];
    ssize_t length = fgetxattr(folder, markName, mark, sizeof(mark), 0, 0);
    if (length != (ssize_t)strlen(name) || memcmp(mark, name, (size_t)length) != 0) {
        return NO;
    }
    int64_t running = BattyProcessStart(pid);
    return running >= 0 && running != (int64_t)start && flock(folder, LOCK_EX | LOCK_NB) == 0;
}

// The names that start with `prefix`, each with its final NUL. Read before anything is removed, and
// not made into strings: a name needn't be valid UTF-8. The user's temporary folder can hold hundreds
// of thousands.
static NSArray<NSData *> *BattyNames(int folder, const char *prefix) {
    NSMutableArray<NSData *> *names = [NSMutableArray array];
    int list = openat(folder, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    DIR *items = list < 0 ? NULL : fdopendir(list);
    if (items == NULL) {
        if (list >= 0) {
            close(list);
        }
        return names;
    }
    struct dirent *entry;
    while ((entry = readdir(items)) != NULL) {
        if (strncmp(entry->d_name, prefix, strlen(prefix)) == 0 && strcmp(entry->d_name, ".") != 0
            && strcmp(entry->d_name, "..") != 0) {
            [names addObject:[NSData dataWithBytes:entry->d_name length:strlen(entry->d_name) + 1]];
        }
    }
    closedir(items);
    return names;
}

static void BattyClearFlags(int parent, const char *name) {
    struct attrlist list = {.bitmapcount = ATTR_BIT_MAP_COUNT, .commonattr = ATTR_CMN_FLAGS};
    uint32_t none = 0;
    setattrlistat(parent, name, &list, &none, sizeof(none), FSOPT_NOFOLLOW);
}

// Each step names one item in a folder that is open, so a folder that is swapped for a link meanwhile
// leads nowhere else. Another volume isn't touched.
static void BattyEmptyFolder(int folder, dev_t volume) {
    @autoreleasepool {
        for (NSData *data in BattyNames(folder, "")) {
            const char *name = data.bytes;
            struct stat info;
            if (fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) != 0 || info.st_dev != volume) {
                continue;
            }
            if (!S_ISDIR(info.st_mode)) {
                // A file with another name elsewhere keeps its flags.
                if (unlinkat(folder, name, 0) != 0 && info.st_flags != 0 && info.st_nlink == 1) {
                    BattyClearFlags(folder, name);
                    unlinkat(folder, name, 0);
                }
                continue;
            }
            if (info.st_flags != 0) {
                BattyClearFlags(folder, name);
            }
            if ((info.st_mode & S_IRWXU) != S_IRWXU) {
                fchmodat(folder, name, S_IRWXU, AT_SYMLINK_NOFOLLOW);
            }
            int inner = openat(folder, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
            struct stat opened;
            if (inner >= 0 && fstat(inner, &opened) == 0 && opened.st_dev == volume && opened.st_ino == info.st_ino) {
                BattyEmptyFolder(inner, volume);
            }
            if (inner >= 0) {
                close(inner);
            }
            unlinkat(folder, name, AT_REMOVEDIR);
        }
    }
}

BOOL BattyRemoveFolderOfDeadRun(int parent, int folder, const char *name) {
    struct stat info;
    if (fstat(parent, &info) != 0 || !BattyIsFolderOfDeadRun(folder, name, info.st_dev)) {
        return NO;
    }
    BattyEmptyFolder(folder, info.st_dev);
    BOOL removed = unlinkat(parent, name, AT_REMOVEDIR) == 0;
    // A child between fork and exec shares the lock, and closing the folder here doesn't end it.
    flock(folder, LOCK_UN);
    return removed;
}

NSArray<NSString *> *BattyRemoveFoldersOfDeadRuns(NSString *parent) {
    NSMutableArray<NSString *> *removed = [NSMutableArray array];
    int all = open(parent.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (all < 0) {
        return removed;
    }
    for (NSData *data in BattyNames(all, namePrefix.UTF8String)) {
        const char *name = data.bytes;
        int folder = openat(all, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        if (folder < 0) {
            continue;
        }
        if (BattyRemoveFolderOfDeadRun(all, folder, name)) {
            [removed addObject:@(name)];
        }
        close(folder);
    }
    close(all);
    return removed;
}

@implementation BattyFolderWatch {
    FSEventStreamRef _stream;
    dispatch_queue_t _queue;
    NSSet<NSString *> *_folders;
    NSMutableSet<NSString *> *_made;
    NSString *_own;
    NSString *_last;
    dispatch_semaphore_t _lastSeen;
}

static void BattyNoteEvents(ConstFSEventStreamRef stream, void *context, size_t count, void *paths,
                            const FSEventStreamEventFlags *flags, const FSEventStreamEventId *ids) {
    [(__bridge BattyFolderWatch *)context note:(__bridge NSArray *)paths flags:flags];
}

// Folders that macOS makes in a temporary folder when a program first needs them, and keeps. What is
// in them counts: Foundation's itemReplacementDirectory, for one, is the caller's to remove.
- (BOOL)isKeptByTheSystem:(NSString *)path {
    NSString *name = path.lastPathComponent;
    return [_folders containsObject:path.stringByDeletingLastPathComponent]
        && ([name isEqualToString:@"TemporaryItems"] || [name hasPrefix:@"com.apple."]);
}

- (void)note:(NSArray<NSString *> *)paths flags:(const FSEventStreamEventFlags *)flags {
    FSEventStreamEventFlags appeared = kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRenamed;
    for (NSUInteger index = 0; index < paths.count; index++) {
        NSString *path = paths[index];
        if ([path isEqualToString:_last]) {
            dispatch_semaphore_signal(_lastSeen);
        } else if ((flags[index] & kFSEventStreamEventFlagOwnEvent) != 0 && (flags[index] & appeared) != 0
                   && ![_folders containsObject:path] && ![path isEqualToString:_own] && ![path hasPrefix:[_own stringByAppendingString:@"/"]]) {
            [_made addObject:path];
        }
    }
}

- (instancetype)initWithFolders:(NSArray<NSString *> *)folders own:(NSString *)own {
    self = [super init];
    _folders = [NSSet setWithArray:folders];
    _made = [NSMutableSet set];
    _own = [own copy];
    _last = [own stringByAppendingPathComponent:[@"last-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    _lastSeen = dispatch_semaphore_create(0);
    _queue = dispatch_queue_create("batty-test-folder-watch", DISPATCH_QUEUE_SERIAL);
    FSEventStreamContext context = {.info = (__bridge void *)self};
    _stream = FSEventStreamCreate(NULL, BattyNoteEvents, &context, (__bridge CFArrayRef)folders,
                                  kFSEventStreamEventIdSinceNow, 0.2,
                                  kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents
                                      | kFSEventStreamCreateFlagMarkSelf);
    if (_stream != NULL) {
        FSEventStreamSetDispatchQueue(_stream, _queue);
        FSEventStreamStart(_stream);
    }
    return self;
}

- (void)dealloc {
    [self stop];
}

- (NSArray<NSString *> *)stop {
    if (_stream == NULL) {
        return @[];
    }
    // Events arrive in order but late on a busy Mac, and a flush only asks for those that the
    // system has already. When this file's event is here, all earlier ones are.
    close(open(_last.fileSystemRepresentation, O_CREAT | O_WRONLY | O_CLOEXEC, 0600));
    if (dispatch_semaphore_wait(_lastSeen, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC)) != 0) {
        fputs("BattyTestBootstrap: macOS reported no file events, so what was left behind may be missing\n", stderr);
    }
    FSEventStreamStop(_stream);
    FSEventStreamInvalidate(_stream);
    FSEventStreamRelease(_stream);
    _stream = NULL;
    __block NSArray<NSString *> *made = nil;
    dispatch_sync(_queue, ^{
        made = [self->_made.allObjects sortedArrayUsingSelector:@selector(compare:)];
    });
    int64_t start = BattyProcessStart(getpid());
    NSMutableArray<NSString *> *left = [NSMutableArray array];
    for (NSString *path in made) {
        struct stat info;
        if (lstat(path.fileSystemRepresentation, &info) != 0
            || (S_ISDIR(info.st_mode) && [self isKeptByTheSystem:path])
            || (int64_t)info.st_birthtimespec.tv_sec * 1000000 + info.st_birthtimespec.tv_nsec / 1000 < start) {
            continue;
        }
        if (left.lastObject == nil || ![path hasPrefix:[left.lastObject stringByAppendingString:@"/"]]) {
            [left addObject:path];
        }
    }
    return left;
}

@end

NSString *BattyTestFolder(void) {
    return testFolder;
}

// The linker takes this one instead of Foundation's for all code in the test bundle, Batty's and
// its packages'. TMPDIR doesn't do it: macOS reads that only in other programs, such as Python.
NSString *NSTemporaryDirectory(void) {
    return [testFolder stringByAppendingString:@"/"];
}

static NSURL *BattyTemporaryDirectory(id self, SEL _cmd) {
    return [NSURL fileURLWithPath:testFolder isDirectory:YES];
}

// tools/check-report.py fails the run for this line.
static void BattyReportLeftBehind(NSString *path) {
    fprintf(stderr, "\nBattyTestBootstrap: left behind: %s\n", path.fileSystemRepresentation);
}

static void BattyLeaveTestFolder(void) {
    // A child made with fork and no exec has the handler too.
    if (getpid() != testProcess) {
        return;
    }
    @autoreleasepool {
        // The next run goes on with what this one doesn't finish.
        dispatch_group_wait(startWork, dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC));
        for (NSString *path in [watch stop]) {
            BattyReportLeftBehind(path);
        }
        fchmod(openTestFolder, S_IRWXU);
        struct stat info;
        // Again when a thread that is still running wrote something meanwhile.
        for (int attempt = 0; attempt < 3 && fstat(openTestFolder, &info) == 0; attempt++) {
            BattyEmptyFolder(openTestFolder, info.st_dev);
            if (rmdir(testFolder.fileSystemRepresentation) == 0 || errno == ENOENT) {
                return;
            }
        }
        BattyReportLeftBehind(testFolder);
    }
}

void BattyMoveIntoTestFolder(void) {
    char base[PATH_MAX], resolved[PATH_MAX];
    size_t length = confstr(_CS_DARWIN_USER_TEMP_DIR, base, sizeof(base));
    if (length == 0 || length > sizeof(base) || realpath(base, resolved) == NULL) {
        fputs("BattyTestBootstrap: no temporary folder\n", stderr);
        abort();
    }
    testProcess = getpid();
    userFolder = [@(base) stringByStandardizingPath];
    int64_t start = BattyProcessStart(testProcess);
    testFolder = [userFolder stringByAppendingPathComponent:BattyTestFolderName(testProcess, start)];
    Method method = class_getInstanceMethod([NSFileManager class], @selector(temporaryDirectory));
    if (method == NULL || start <= 0 || !BattyMakeTestFolder(testFolder)) {
        fprintf(stderr, "BattyTestBootstrap: can't use %s: %s\n", testFolder.fileSystemRepresentation, strerror(errno));
        abort();
    }
    // Open until the process ends, however it ends, and closed in the programs that it starts.
    openTestFolder = open(testFolder.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (openTestFolder < 0 || flock(openTestFolder, LOCK_EX | LOCK_NB) != 0) {
        fprintf(stderr, "BattyTestBootstrap: can't lock %s: %s\n", testFolder.fileSystemRepresentation, strerror(errno));
        abort();
    }
    method_setImplementation(method, (IMP)BattyTemporaryDirectory);
    setenv("TMPDIR", NSTemporaryDirectory().fileSystemRepresentation, 1);
    atexit(BattyLeaveTestFolder);

    NSString *watched = @(resolved);
    NSString *own = [watched stringByAppendingPathComponent:testFolder.lastPathComponent];
    startWork = dispatch_group_create();
    dispatch_group_async(startWork, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        watch = [[BattyFolderWatch alloc] initWithFolders:@[watched, @"/private/tmp"] own:own];
        BattyRemoveFoldersOfDeadRuns(userFolder);
    });
}
