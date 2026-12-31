// KitTestProcessGuards.swift

@testable import BattyKit
import Darwin
import Foundation

/// `TestProcessGuards` for a test target that uses `BattyKit`. Each of them has a test that expects no problem.
/// `BattyKit` and `BattyTestBootstrap` look both functions up by name and do without them when they are missing:
/// a test would then show a real alert, and libghostty would start inside a test, on any thread.
enum KitTestProcessGuards {
    static func problems() -> [String] {
        var problems = TestProcessGuards.problems()
        for name in ["batty_modal_alert_refused", "batty_test_bundle_will_start"] where dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) == nil {
            problems.append("\(name) isn't in the test process")
        }
        // Under `swift test` nothing calls the hook, see `TestBundleBootstrap`.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            if let record = GhosttyRuntimeBootstrap.record {
                if !record.onMainThread { problems.append("libghostty didn't start on the main thread") }
            } else {
                problems.append("libghostty didn't start with the test bundle")
            }
        }
        return problems
    }
}
