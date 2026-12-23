// BattyTestBootstrap.m

#import <AppKit/AppKit.h>
#import <XCTest/XCTest.h>
#include <dlfcn.h>
#import <objc/runtime.h>

#import "BattyTestBootstrap.h"

static NSPasteboard *privatePasteboard = nil;

static NSPasteboard *BattyPrivateGeneralPasteboard(id self, SEL _cmd) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        privatePasteboard = [NSPasteboard pasteboardWithUniqueName];
    });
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
