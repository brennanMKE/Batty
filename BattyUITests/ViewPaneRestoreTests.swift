// ViewPaneRestoreTests.swift

import XCTest

/// With Keep terminals running on, Git Status, Process Status and System
/// Metrics Panes come back after a quit and relaunch.
nonisolated final class ViewPaneRestoreTests: XCTestCase {
    private static let keepTerminalsRunning = ["-co.sstools.Batty.keepTerminalsRunningWhenBattyQuits", "YES"]

    private static let views: [(title: String, identifiers: [String])] = [
        ("Git Status", ["git-status.snapshot", "git-status.not-a-repo"]),
        ("Process Status", ["process-status-view"]),
        ("System Metrics", ["system-metrics-pane"]),
    ]

    /// Other UI tests launch without the opt-in, so they never read this
    /// file; it is removed anyway so each run starts and ends clean.
    private static func removeLayoutFiles() {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        for folder in ["Batty Beta", "Batty"] {
            try? FileManager.default.removeItem(at: support.appendingPathComponent(folder).appendingPathComponent("terminal-layout.json"))
        }
    }

    override func setUpWithError() throws {
        continueAfterFailure = false
        BattyUITestHarness.sweepSentinels()
        Self.removeLayoutFiles()
    }

    override func tearDownWithError() throws {
        Self.removeLayoutFiles()
        BattyUITestHarness.sweepSentinels()
    }

    @MainActor
    private func openFromPaneMenu(_ title: String, in app: XCUIApplication) {
        let paneMenu = app.menuBars.firstMatch.menuBarItems["Pane"]
        paneMenu.click()
        let item = paneMenu.menus.firstMatch.children(matching: .menuItem)[title]
        XCTAssertTrue(item.waitForExistence(timeout: 3), "Pane menu has no top-level \(title) item")
        item.click()
    }

    @MainActor
    private func assertEveryViewShows(in app: XCUIApplication, _ moment: String) {
        for entry in Self.views {
            let rendered = app.descendants(matching: .any)
                .matching(NSPredicate(format: "identifier IN %@", entry.identifiers))
                .firstMatch
            XCTAssertTrue(rendered.waitForExistence(timeout: 20), "\(entry.title) is not shown \(moment)")
        }
        XCTAssertEqual(
            BattyScreen.identifiers(withPrefix: "pane-close-button.", in: app).count,
            Self.views.count,
            "expected exactly one view Pane per kind \(moment)"
        )
    }

    @MainActor
    func testViewPanesComeBackAfterQuitWithKeepTerminalsRunning() throws {
        let app = BattyUITestHarness.launchBatty(extraArguments: Self.keepTerminalsRunning)
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10), "Batty did not open a window")
        for entry in Self.views {
            openFromPaneMenu(entry.title, in: app)
        }
        assertEveryViewShows(in: app, "after opening them")

        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 20), "Cmd-Q did not quit Batty")

        let relaunched = BattyUITestHarness.launchBatty(extraArguments: Self.keepTerminalsRunning)
        defer { relaunched.terminate() }
        XCTAssertTrue(relaunched.windows.firstMatch.waitForExistence(timeout: 10), "Batty did not open a window after relaunch")
        assertEveryViewShows(in: relaunched, "after the relaunch")
    }
}
