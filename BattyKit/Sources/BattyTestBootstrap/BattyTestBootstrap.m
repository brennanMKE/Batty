// BattyTestBootstrap.m

#import <Foundation/Foundation.h>
#import <XCTest/XCTest.h>
#include <dlfcn.h>

#import "BattyTestBootstrap.h"

// testBundleWillStart: fires on the main thread before XCTest or Swift Testing starts any
// test, which is the only process-wide setup point both share under xcodebuild. The hook
// itself lives in Swift in the test target, found by symbol so this target doesn't depend on it.
@interface BattyTestBundleObserver : NSObject <XCTestObservation>
@end

@implementation BattyTestBundleObserver

// +load runs under dyld's loader lock, so it only registers; the real work waits for the hook.
+ (void)load {
    [[XCTestObservationCenter sharedTestObservationCenter] addTestObserver:[BattyTestBundleObserver new]];
}

- (void)testBundleWillStart:(NSBundle *)testBundle {
    void (*hook)(void) = (void (*)(void))dlsym(RTLD_DEFAULT, "batty_test_bundle_will_start");
    if (hook != NULL) {
        hook();
    }
}

@end
