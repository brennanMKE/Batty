// BattyTestFolder.m

#import <CoreServices/CoreServices.h>
#import <Foundation/Foundation.h>
#include <dirent.h>
#include <errno.h>
#include <fts.h>
#import <objc/runtime.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/xattr.h>

#import "BattyTestBootstrap.h"
#import "BattyTestFolder.h"

// The folder's name must stay short: a socket's path has room for 103 characters, and the user's
// temporary folder takes 49 of them.
static NSString *const namePrefix = @"batty-ut-";
static const char *const markName = "co.sstools.batty.unit-test-run";

static NSString *userFolder = nil;
static NSString *testFolder = nil;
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

// Everything that has to be true before a folder is removed. The name says whose it is, and the
// mark says that this file made it under that name.
static BOOL BattyIsFolderOfDeadRun(NSString *parent, NSString *name) {
    if (![name hasPrefix:namePrefix]) {
        return NO;
    }
    int pid = 0;
    unsigned long long start = 0;
    if (sscanf(name.UTF8String + namePrefix.length, "%d-%llx", &pid, &start) != 2 || pid <= 0 || start == 0
        || start > INT64_MAX || ![BattyTestFolderName(pid, (int64_t)start) isEqualToString:name]) {
        return NO;
    }
    const char *path = [parent stringByAppendingPathComponent:name].fileSystemRepresentation;
    struct stat info;
    if (lstat(path, &info) != 0 || !S_ISDIR(info.st_mode) || info.st_uid != geteuid()) {
        return NO;
    }
    char mark[64];
    ssize_t length = getxattr(path, markName, mark, sizeof(mark), 0, XATTR_NOFOLLOW);
    if (length != (ssize_t)strlen(name.UTF8String) || memcmp(mark, name.UTF8String, (size_t)length) != 0) {
        return NO;
    }
    int64_t running = BattyProcessStart(pid);
    return running >= 0 && running != (int64_t)start;
}

// NSFileManager stops at a folder without read or write permission, which some tests make. Links
// aren't followed, and another volume isn't entered.
static BOOL BattyRemoveTree(NSString *path) {
    char *const roots[] = {(char *)path.fileSystemRepresentation, NULL};
    FTS *tree = fts_open(roots, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, NULL);
    if (tree == NULL) {
        return NO;
    }
    FTSENT *entry;
    while ((entry = fts_read(tree)) != NULL) {
        if (entry->fts_info == FTS_D) {
            // Before fts opens it, and before anything in it goes.
            if (entry->fts_statp->st_flags != 0) {
                lchflags(entry->fts_accpath, 0);
            }
            if ((entry->fts_statp->st_mode & S_IRWXU) != S_IRWXU) {
                chmod(entry->fts_accpath, S_IRWXU);
            }
        } else if (entry->fts_info == FTS_DP || entry->fts_info == FTS_DNR) {
            rmdir(entry->fts_accpath);
        } else if (unlink(entry->fts_accpath) != 0 && errno != ENOENT) {
            lchflags(entry->fts_accpath, 0);
            unlink(entry->fts_accpath);
        }
    }
    fts_close(tree);
    struct stat info;
    return lstat(path.fileSystemRepresentation, &info) != 0 && errno == ENOENT;
}

NSArray<NSString *> *BattyRemoveFoldersOfDeadRuns(NSString *parent) {
    NSMutableArray<NSString *> *removed = [NSMutableArray array];
    // readdir and not NSFileManager: the user's temporary folder can hold hundreds of thousands of names.
    DIR *folder = opendir(parent.fileSystemRepresentation);
    if (folder == NULL) {
        return removed;
    }
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    const char *prefix = namePrefix.UTF8String;
    struct dirent *entry;
    while ((entry = readdir(folder)) != NULL) {
        if (strncmp(entry->d_name, prefix, strlen(prefix)) == 0) {
            [names addObject:@(entry->d_name)];
        }
    }
    closedir(folder);
    for (NSString *name in names) {
        if (BattyIsFolderOfDeadRun(parent, name) && BattyRemoveTree([parent stringByAppendingPathComponent:name])) {
            [removed addObject:name];
        }
    }
    return removed;
}

@implementation BattyFolderWatch {
    FSEventStreamRef _stream;
    dispatch_queue_t _queue;
    NSMutableSet<NSString *> *_made;
}

static void BattyNoteEvents(ConstFSEventStreamRef stream, void *context, size_t count, void *paths,
                            const FSEventStreamEventFlags *flags, const FSEventStreamEventId *ids) {
    NSMutableSet<NSString *> *made = (__bridge NSMutableSet *)context;
    NSArray<NSString *> *changed = (__bridge NSArray *)paths;
    FSEventStreamEventFlags appeared = kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRenamed;
    for (size_t index = 0; index < count; index++) {
        if ((flags[index] & kFSEventStreamEventFlagOwnEvent) != 0 && (flags[index] & appeared) != 0) {
            [made addObject:changed[index]];
        }
    }
}

- (instancetype)initWithFolders:(NSArray<NSString *> *)folders except:(NSString *)excluded {
    self = [super init];
    _made = [NSMutableSet set];
    _queue = dispatch_queue_create("batty-test-folder-watch", DISPATCH_QUEUE_SERIAL);
    FSEventStreamContext context = {.info = (__bridge void *)_made};
    _stream = FSEventStreamCreate(NULL, BattyNoteEvents, &context, (__bridge CFArrayRef)folders,
                                  kFSEventStreamEventIdSinceNow, 1,
                                  kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents
                                      | kFSEventStreamCreateFlagMarkSelf);
    if (_stream != NULL) {
        if (excluded != nil) {
            FSEventStreamSetExclusionPaths(_stream, (__bridge CFArrayRef)@[excluded]);
        }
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
    FSEventStreamFlushSync(_stream);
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
        dispatch_group_wait(startWork, dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC));
        for (NSString *path in [watch stop]) {
            BattyReportLeftBehind(path);
        }
        // Again when a thread that is still running wrote something meanwhile.
        for (int attempt = 0; attempt < 3; attempt++) {
            if (BattyRemoveTree(testFolder)) {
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
    method_setImplementation(method, (IMP)BattyTemporaryDirectory);
    setenv("TMPDIR", NSTemporaryDirectory().fileSystemRepresentation, 1);
    atexit(BattyLeaveTestFolder);

    NSString *watched = @(resolved);
    NSString *excluded = [watched stringByAppendingPathComponent:testFolder.lastPathComponent];
    startWork = dispatch_group_create();
    dispatch_group_async(startWork, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        watch = [[BattyFolderWatch alloc] initWithFolders:@[watched, @"/private/tmp"] except:excluded];
        BattyRemoveFoldersOfDeadRuns(userFolder);
    });
}
