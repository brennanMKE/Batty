// guest-hidpi.m
//
// Gives the disposable Tart clone a 2x (Retina) desktop for the hero screenshot (#1031).
// guest-setup.sh compiles it in the guest and runs it as a launchd agent when DEMO_HIDPI
// is set:
//
//   guest-hidpi serve 1200 800
//   guest-hidpi show             (prints the main display's mode)
//
// The guest's own display offers no 2x mode, whatever pixel size Tart gives it. So this
// creates a virtual display with one, makes the guest's display mirror it, and stays
// alive, because the virtual display exists only as long as its process. If the 2x mode
// doesn't take effect it removes the virtual display and selects the guest display's
// 1x mode of the same size, so the scene still gets its layout.
//
// CGVirtualDisplay is private API: demo VM only. It refuses to run outside a VM.
// The last line `serve` prints is "result: 2x", "result: 1x" or "result: none".

#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <sys/sysctl.h>

@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned int)width height:(unsigned int)height refreshRate:(double)rate;
@end
@interface CGVirtualDisplaySettings : NSObject
@property unsigned int hiDPI;
@property (strong) NSArray *modes;
@end
@interface CGVirtualDisplayDescriptor : NSObject
@property (strong) dispatch_queue_t queue;
@property (strong) NSString *name;
@property unsigned int maxPixelsWide, maxPixelsHigh, vendorID, productID, serialNum;
@property CGSize sizeInMillimeters;
@property CGPoint redPrimary, greenPrimary, bluePrimary, whitePoint;
@end
@interface CGVirtualDisplay : NSObject
@property (readonly) unsigned int displayID;
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@end

static void say(NSString *text) {
    printf("%s\n", text.UTF8String);
    fflush(stdout);
}

static NSString *describe(CGDisplayModeRef mode) {
    if (!mode) return @"no mode";
    return [NSString stringWithFormat:@"%zux%zu pt, %zux%zu px", CGDisplayModeGetWidth(mode), CGDisplayModeGetHeight(mode),
                                      CGDisplayModeGetPixelWidth(mode), CGDisplayModeGetPixelHeight(mode)];
}

static NSString *current(CGDirectDisplayID display) {
    CGDisplayModeRef mode = CGDisplayCopyDisplayMode(display);
    NSString *text = describe(mode);
    if (mode) CGDisplayModeRelease(mode);
    return text;
}

static BOOL showsScale(CGDirectDisplayID display, size_t width, size_t height, size_t scale) {
    CGDisplayModeRef mode = CGDisplayCopyDisplayMode(display);
    if (!mode) return NO;
    BOOL ok = CGDisplayModeGetWidth(mode) == width && CGDisplayModeGetHeight(mode) == height && CGDisplayModeGetPixelWidth(mode) == width * scale;
    CGDisplayModeRelease(mode);
    return ok;
}

static BOOL showsAnyMode(CGDirectDisplayID display) {
    CGDisplayModeRef mode = CGDisplayCopyDisplayMode(display);
    if (mode) CGDisplayModeRelease(mode);
    return mode != NULL;
}

static BOOL selectMode(CGDirectDisplayID display, size_t width, size_t height, size_t scale) {
    NSDictionary *options = @{(__bridge NSString *)kCGDisplayShowDuplicateLowResolutionModes : @YES};
    NSArray *modes = CFBridgingRelease(CGDisplayCopyAllDisplayModes(display, (__bridge CFDictionaryRef)options));
    for (id item in modes) {
        CGDisplayModeRef mode = (__bridge CGDisplayModeRef)item;
        if (CGDisplayModeGetWidth(mode) != width || CGDisplayModeGetHeight(mode) != height || CGDisplayModeGetPixelWidth(mode) != width * scale) continue;
        CGDisplayConfigRef configuration;
        if (CGBeginDisplayConfiguration(&configuration) != kCGErrorSuccess) return NO;
        CGConfigureDisplayWithDisplayMode(configuration, display, mode, NULL);
        return CGCompleteDisplayConfiguration(configuration, kCGConfigureForSession) == kCGErrorSuccess;
    }
    NSMutableSet *offered = [NSMutableSet set];
    for (id item in modes) [offered addObject:describe((__bridge CGDisplayModeRef)item)];
    say([NSString stringWithFormat:@"display %u has no %zux mode of %zux%zu pt; it offers: %@", display, scale, width, height,
                                   [[offered.allObjects sortedArrayUsingSelector:@selector(compare:)] componentsJoinedByString:@"; "]]);
    return NO;
}

/// Every step after creating the display runs in a new process of this same program. The
/// process that owns the virtual display kept reading "no mode" for it (run 20261221-222854-60026).
static int child(NSArray<NSString *> *arguments) {
    NSTask *task = [NSTask new];
    task.executableURL = NSBundle.mainBundle.executableURL;
    task.arguments = arguments;
    if (![task launchAndReturnError:nil]) return -1;
    [task waitUntilExit];
    return task.terminationStatus;
}

/// Runs `arguments` in a child every half second until it exits 0, for up to `seconds`.
static BOOL childSucceeds(NSArray<NSString *> *arguments, NSTimeInterval seconds) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while (child(arguments) != 0) {
        if (deadline.timeIntervalSinceNow < 0) return NO;
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.5]];
    }
    return YES;
}

static NSString *text(unsigned int number) { return [NSString stringWithFormat:@"%u", number]; }

static CGVirtualDisplay *makeVirtualDisplay(unsigned int width, unsigned int height) {
    Class descriptorClass = NSClassFromString(@"CGVirtualDisplayDescriptor"), displayClass = NSClassFromString(@"CGVirtualDisplay");
    Class settingsClass = NSClassFromString(@"CGVirtualDisplaySettings"), modeClass = NSClassFromString(@"CGVirtualDisplayMode");
    if (!descriptorClass || !displayClass || !settingsClass || !modeClass) return nil;
    CGVirtualDisplayDescriptor *descriptor = [descriptorClass new];
    descriptor.queue = dispatch_get_main_queue();
    descriptor.name = @"Demo Display";
    descriptor.maxPixelsWide = width * 2;
    descriptor.maxPixelsHigh = height * 2;
    descriptor.sizeInMillimeters = CGSizeMake(width * 2 * 25.4 / 220, height * 2 * 25.4 / 220);
    descriptor.vendorID = 0x1234;
    descriptor.productID = 0x5678;
    descriptor.serialNum = 1;
    descriptor.redPrimary = CGPointMake(0.64, 0.33);
    descriptor.greenPrimary = CGPointMake(0.30, 0.60);
    descriptor.bluePrimary = CGPointMake(0.15, 0.06);
    descriptor.whitePoint = CGPointMake(0.3127, 0.3290);
    CGVirtualDisplay *display = [[displayClass alloc] initWithDescriptor:descriptor];
    CGVirtualDisplaySettings *settings = [settingsClass new];
    settings.hiDPI = 1;
    settings.modes = @[
        [[modeClass alloc] initWithWidth:width * 2 height:height * 2 refreshRate:60],
        [[modeClass alloc] initWithWidth:width height:height refreshRate:60],
    ];
    return [display applySettings:settings] ? display : nil;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        int isVM = 0;
        size_t length = sizeof isVM;
        if (sysctlbyname("kern.hv_vmm_present", &isVM, &length, NULL, 0) != 0 || isVM != 1) {
            say(@"refusing: not a VM guest");
            say(@"result: none");
            return 1;
        }
        NSString *verb = argc > 1 ? @(argv[1]) : @"show";
        unsigned int a = argc > 2 ? atoi(argv[2]) : 0, b = argc > 3 ? atoi(argv[3]) : 0, c = argc > 4 ? atoi(argv[4]) : 0;
        if ([verb isEqual:@"show"]) {
            say([NSString stringWithFormat:@"main display %u: %@", CGMainDisplayID(), current(CGMainDisplayID())]);
            return 0;
        }
        if ([verb isEqual:@"online"]) return showsAnyMode(a) ? 0 : 1;
        if ([verb isEqual:@"is"]) return showsScale(CGMainDisplayID(), a, b, c) ? 0 : 1;
        if ([verb isEqual:@"select"]) return selectMode(CGMainDisplayID(), a, b, c) ? 0 : 1;
        if ([verb isEqual:@"mirror"]) {
            CGDisplayConfigRef configuration;
            if (CGBeginDisplayConfiguration(&configuration) != kCGErrorSuccess) return 1;
            CGConfigureDisplayOrigin(configuration, b, 0, 0);
            CGConfigureDisplayMirrorOfDisplay(configuration, a, b);
            CGError error = CGCompleteDisplayConfiguration(configuration, kCGConfigureForSession);
            say([NSString stringWithFormat:@"mirror %u to %u: error %d", a, b, error]);
            return error == kCGErrorSuccess ? 0 : 1;
        }
        if (![verb isEqual:@"serve"] || !a || !b) {
            say(@"usage: guest-hidpi [show | serve <width> <height>]");
            say(@"result: none");
            return 64;
        }

        NSString *width = text(a), *height = text(b);
        CGDirectDisplayID original = CGMainDisplayID();
        child(@[ @"show" ]);
        CGVirtualDisplay *display = makeVirtualDisplay(a, b);
        if (display && display.displayID) {
            NSString *virtualID = text(display.displayID);
            BOOL online = childSucceeds(@[ @"online", virtualID ], 20);
            say([NSString stringWithFormat:@"virtual display %@ is %@", virtualID, online ? @"online" : @"not online"]);
            if (online) {
                child(@[ @"mirror", text(original), virtualID ]);
                if (!childSucceeds(@[ @"is", width, height, @"2" ], 5)) child(@[ @"select", width, height, @"2" ]);
                BOOL is2x = childSucceeds(@[ @"is", width, height, @"2" ], 10);
                child(@[ @"show" ]);
                if (is2x) {
                    say(@"result: 2x");
                    [NSRunLoop.currentRunLoop addPort:[NSPort port] forMode:NSDefaultRunLoopMode];
                    while (display.displayID) [NSRunLoop.currentRunLoop runUntilDate:NSDate.distantFuture];
                }
            }
        } else {
            say(@"no virtual display");
        }
        display = nil;
        childSucceeds(@[ @"select", width, height, @"1" ], 20);
        BOOL is1x = childSucceeds(@[ @"is", width, height, @"1" ], 5);
        child(@[ @"show" ]);
        say(is1x ? @"result: 1x" : @"result: none");
        return is1x ? 0 : 1;
    }
}
