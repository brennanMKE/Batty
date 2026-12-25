// BattyTestBootstrap.m

#import <AppKit/AppKit.h>
#import <XCTest/XCTest.h>
#include <dlfcn.h>
#import <objc/runtime.h>

#import "BattyTestBootstrap.h"
#import "BattyTestFolder.h"

static NSPasteboard *privatePasteboard = nil;

// AppKit's own housekeeping must not fail a test, so a use counts only when some frame of its
// stack is neither the system's nor Xcode's. The first frames are this file's. The first use
// of NSApplication in the process asks too, whichever test that happens in.
static BOOL BattyIsUsedOutsideTheSystem(void) {
    BOOL isOutside = NO;
    NSArray<NSNumber *> *addresses = [NSThread callStackReturnAddresses];
    for (NSUInteger index = 2; index < addresses.count; index++) {
        Dl_info info;
        if (dladdr((const void *)addresses[index].unsignedLongValue, &info) == 0 || info.dli_fname == NULL) {
            continue;
        }
        if (info.dli_sname != NULL && strcmp(info.dli_sname, "+[NSApplication initialize]") == 0) {
            return NO;
        }
        const char *image = info.dli_fname;
        if (strncmp(image, "/System/", 8) != 0 && strncmp(image, "/usr/lib/", 9) != 0
            && strstr(image, "/Contents/Developer/") == NULL) {
            isOutside = YES;
        }
    }
    return isOutside;
}

static NSPasteboard *BattyPrivateGeneralPasteboard(id self, SEL _cmd) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // Not pasteboardWithUniqueName: another test process could get the same name.
        NSString *name = [@"batty-test-" stringByAppendingString:NSUUID.UUID.UUIDString];
        privatePasteboard = [NSPasteboard pasteboardWithName:name];
    });
    void (*used)(void) = (void (*)(void))dlsym(RTLD_DEFAULT, "batty_general_pasteboard_used");
    if (used != NULL && BattyIsUsedOutsideTheSystem()) {
        used();
    }
    return privatePasteboard;
}

// The real general pasteboard is the clipboard of whoever is using this Mac. Without the
// replacement a test could read or clear it, so a run that can't install it doesn't start.
static void BattyReplaceGeneralPasteboard(void) {
    Method method = class_getClassMethod([NSPasteboard class], @selector(generalPasteboard));
    if (method == NULL) {
        fputs("BattyTestBootstrap: +[NSPasteboard generalPasteboard] not found\n", stderr);
        abort();
    }
    method_setImplementation(method, (IMP)BattyPrivateGeneralPasteboard);
}

static void BattySkipContactStoreSetUp(id self, SEL _cmd) {
}

// Only the class's own +initialize: the inherited one is NSObject's, which every class uses.
// objc_getClass and object_getClass send no message, so asking doesn't run +initialize.
static Method BattyContactStoreInitialize(void) {
    Class store = objc_getClass("CNContactStore");
    if (store == Nil) {
        return NULL;
    }
    unsigned int count = 0;
    Method *methods = class_copyMethodList(object_getClass(store), &count);
    Method found = NULL;
    for (unsigned int index = 0; index < count; index++) {
        if (method_getName(methods[index]) == @selector(initialize)) {
            found = methods[index];
            break;
        }
    }
    free(methods);
    return found;
}

// To find the tests, XCTest makes the runtime set up every class of every loaded framework.
// One in Apple's ContactsUICore uses CNContactStore, whose +initialize opens the user's address
// book, and macOS could ask the user to allow that. Without the class or the method there is
// nothing to replace.
static void BattyReplaceContactStoreSetUp(void) {
    Method method = BattyContactStoreInitialize();
    if (method != NULL) {
        method_setImplementation(method, (IMP)BattySkipContactStoreSetUp);
    }
}

const char *BattyContactsGuardProblem(void) {
    // Which system frameworks load Contacts differs between versions of macOS. Its public class
    // can't be renamed, so without it there is no contact store that could be set up.
    if (objc_getClass("CNContactStore") == Nil) {
        return NULL;
    }
    Method method = BattyContactStoreInitialize();
    if (method == NULL) {
        return "CNContactStore has no +initialize of its own on this macOS, so nothing was replaced: "
               "check whether a test run still opens the address book another way";
    }
    if (method_getImplementation(method) != (IMP)BattySkipContactStoreSetUp) {
        return "+[CNContactStore initialize] isn't the replacement: the class was loaded after "
               "BattyTestBootstrap, or something else replaced it";
    }
    return NULL;
}

static BOOL (*BattyRunProgram)(id, SEL, NSDictionary *, NSError **) = NULL;

// The rule is Swift, in the test target. Without it no program starts.
static NSString *BattyProgramRefusal(NSDictionary *program) {
    typedef NSString *(*Refusal)(NSString *executable, NSArray *arguments, NSString *directory);
    Refusal refusal = (Refusal)dlsym(RTLD_DEFAULT, "batty_program_refusal");
    if (refusal == NULL) {
        return @"the test target has no batty_program_refusal";
    }
    NSString *executable = program[@"_NSTaskExecutablePath"];
    return refusal(executable ?: @"", program[@"_NSTaskArgumentArray"] ?: @[], program[@"_NSTaskDirectoryPath"] ?: @"");
}

static BOOL BattyGuardedRunProgram(id self, SEL _cmd, NSDictionary *program, NSError **error) {
    NSString *refusal = BattyProgramRefusal(program);
    if (refusal == nil) {
        return BattyRunProgram(self, _cmd, program, error);
    }
    if (error != NULL) {
        *error = [NSError errorWithDomain:@"BattyTestBootstrap" code:1 userInfo:@{NSLocalizedDescriptionKey: refusal}];
    }
    return NO;
}

// Every way to start a program with NSTask, Swift's Process, ends in this private method of its
// one concrete class: Process.run() and the older launch(), and Process.run(_:arguments:), which
// doesn't go through run(). A test that builds a real view must not start the programs of whoever
// is using this Mac, which can outlive the test process, so a run that can't install the check
// doesn't start.
static void BattyGuardPrograms(void) {
    Method run = class_getInstanceMethod(objc_getClass("NSConcreteTask"), NSSelectorFromString(@"launchWithDictionary:error:"));
    if (run == NULL) {
        fputs("BattyTestBootstrap: -[NSConcreteTask launchWithDictionary:error:] not found\n", stderr);
        abort();
    }
    BattyRunProgram = (BOOL (*)(id, SEL, NSDictionary *, NSError **))method_setImplementation(run, (IMP)BattyGuardedRunProgram);
}

// testBundleWillStart: fires on the main thread before XCTest or Swift Testing starts any
// test, which is the only process-wide setup point both share under xcodebuild. The hook
// itself lives in Swift in the test target, found by symbol so this target doesn't depend on it.
@interface BattyTestBundleObserver : NSObject <XCTestObservation>
@end

@implementation BattyTestBundleObserver

// +load runs under dyld's loader lock, so it only swaps methods and registers; the real work
// waits for the hook. The swaps can't wait: under `swift test` the observer never fires, and
// XCTest sets up every class before it calls the observer.
+ (void)load {
    BattyMoveIntoTestFolder();
    BattyReplaceContactStoreSetUp();
    BattyReplaceGeneralPasteboard();
    BattyGuardPrograms();
    [[XCTestObservationCenter sharedTestObservationCenter] addTestObserver:[BattyTestBundleObserver new]];
}

- (void)testBundleWillStart:(NSBundle *)testBundle {
    void (*hook)(void) = (void (*)(void))dlsym(RTLD_DEFAULT, "batty_test_bundle_will_start");
    if (hook != NULL) {
        hook();
    }
}

- (void)testBundleDidFinish:(NSBundle *)testBundle {
    [privatePasteboard releaseGlobally];
}

@end
