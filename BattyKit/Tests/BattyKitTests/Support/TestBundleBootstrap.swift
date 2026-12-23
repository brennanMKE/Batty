// TestBundleBootstrap.swift

import BattyKit
import Foundation

/// Called by `BattyTestBootstrap`'s XCTest observer at test-bundle start, on the main thread,
/// before any test runs. Under `swift test` Swift Testing runs where XCTest observers never
/// fire, so there libghostty still initializes lazily at the first `TerminalController`.
@_cdecl("batty_test_bundle_will_start")
nonisolated func battyTestBundleWillStart() {
    MainActor.assumeIsolated {
        TestBundleBootstrap.run()
    }
}

enum TestBundleBootstrap {
    static func run() {
        let finished = DispatchSemaphore(value: 0)
        let deadline = DispatchTime.now() + .seconds(120)
        // A failure guard, not a wait anything relies on: the init runs outside any test, so no
        // per-test time allowance bounds it. A hang aborts and leaves an xctest crash report with
        // every thread's stack instead of stalling the run.
        let guardThread = Thread {
            if finished.wait(timeout: deadline) == .timedOut {
                FileHandle.standardError.write(
                    Data("ghostty_init did not return within 120 s at test-bundle start\n".utf8)
                )
                abort()
            }
        }
        guardThread.name = "ghostty_init hang guard"
        guardThread.start()
        GhosttyRuntimeBootstrap.initialize()
        finished.signal()
        if OpenFileCensus.path != nil {
            OpenFileCensus.note("start")
            atexit { OpenFileCensus.note("end") }
        }
    }
}
