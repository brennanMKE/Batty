// SharedLaunch.swift

import XCTest

/// One launch of the app for several steps of a UI test (#1314). Each step was a
/// test of its own and is named after it.
///
/// A step makes or checks the state it starts from, and puts back what it
/// changes. After a step that failed, or that left a sheet or popover open, the
/// next one gets a new launch, so no step fails or passes because of another.
@MainActor
final class SharedLaunch {
    private let test: XCTestCase
    private let isReady: (XCUIApplication) -> Bool
    private let launch: () throws -> XCUIApplication
    private var app: XCUIApplication?

    /// `launch` can run more than once, so it writes its fixtures itself.
    /// `isReady` is what holds between two steps.
    init(
        _ test: XCTestCase,
        isReady: @escaping (XCUIApplication) -> Bool = { $0.sheets.count == 0 && $0.popovers.count == 0 },
        launch: @escaping () throws -> XCUIApplication
    ) {
        test.continueAfterFailure = true
        self.test = test
        self.isReady = isReady
        self.launch = launch
    }

    func step(_ name: String, _ body: (XCUIApplication) throws -> Void) {
        XCTContext.runActivity(named: name) { _ in
            let before = failureCount
            do {
                let app = try readyApp()
                if failureCount == before {
                    try body(app)
                    XCTAssertNotEqual(app.state, .notRunning, "Batty is no longer running")
                }
            } catch {
                // XCTUnwrap has recorded its failure already, other errors haven't.
                if failureCount == before { XCTFail("\(name): \(error)") }
            }
            guard failureCount > before else { return }
            XCTFail("the step \(name) failed; the next one launches Batty again")
            end()
        }
    }

    func end() {
        app?.terminate()
        app = nil
    }

    private var failureCount: Int { test.testRun?.totalFailureCount ?? 0 }

    private func readyApp() throws -> XCUIApplication {
        if let app {
            if app.windows.firstMatch.exists, BattyUITestHarness.waitFor({ self.isReady(app) }, timeout: 5) { return app }
            XCTContext.runActivity(named: "The last step left something open, so Batty is launched again") { _ in }
            end()
        }
        BattyUITestHarness.removeDriverErrors()
        do {
            let launched = try launch()
            app = launched
            return launched
        } catch {
            // `launch` can throw with Batty already open.
            XCUIApplication().terminate()
            throw error
        }
    }
}
