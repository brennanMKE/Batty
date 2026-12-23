// BattyTestBootstrap.m

#import <AppKit/AppKit.h>
#import <XCTest/XCTest.h>
#include <dlfcn.h>
#import <objc/runtime.h>

#import "BattyTestBootstrap.h"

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

// testBundleWillStart: fires on the main thread before XCTest or Swift Testing starts any
// test, which is the only process-wide setup point both share under xcodebuild. The hook
// itself lives in Swift in the test target, found by symbol so this target doesn't depend on it.
@interface BattyTestBundleObserver : NSObject <XCTestObservation>
@end

@implementation BattyTestBundleObserver

// +load runs under dyld's loader lock, so it only swaps a method and registers; the real work
// waits for the hook. The swap can't wait: under `swift test` the observer never fires.
+ (void)load {
    BattyReplaceGeneralPasteboard();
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
