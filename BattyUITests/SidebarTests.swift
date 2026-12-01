// SidebarTests.swift

import XCTest

/// Sidebar toggle regression suite for [[0167]].
///
/// Asserts `Cmd-B` collapses/expands the sidebar, that the sidebar element
/// is visible by default, and that session-row selection doesn't collapse it.
nonisolated final class SidebarTests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
        BattyUITestHarness.sweepSentinels()
    }

    override func tearDownWithError() throws {
        BattyUITestHarness.sweepSentinels()
    }

    // MARK: - Sidebar visibility

    /// Sidebar is expanded by default on cold launch.
    @MainActor
    func testSidebarVisibleOnColdLaunch() throws {
        let app = BattyUITestHarness.launchBatty()
        defer { app.terminate() }

        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))
        let sidebar = BattyUITestHarness.sidebar(in: app)
        XCTAssertTrue(sidebar.waitForExistence(timeout: 5), "Sidebar must be visible on launch")
        XCTAssertGreaterThan(sidebar.frame.width, 50,
                             "Sidebar must have positive width when expanded")
    }

    /// Cmd-B collapses the sidebar. [[0129]] regression — the shortcut must be wired.
    @MainActor
    func testCmdBCollapsesAndExpandsSidebar() throws {
        let app = BattyUITestHarness.launchBatty()
        defer { app.terminate() }

        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))
        let sidebar = BattyUITestHarness.sidebar(in: app)
        XCTAssertTrue(sidebar.waitForExistence(timeout: 5))
        let expandedWidth = sidebar.frame.width

        // Collapse.
        app.typeKey("b", modifierFlags: [.command])
        XCTAssertTrue(
            waitFor({ BattyUITestHarness.isSidebarCollapsed(in: app, expandedWidth: expandedWidth) }, timeout: 5),
            "Cmd-B must collapse the sidebar ([[0129]] regression)"
        )

        // Re-expand.
        app.typeKey("b", modifierFlags: [.command])
        XCTAssertTrue(
            waitFor({ BattyUITestHarness.isSidebarExpanded(in: app, expandedWidth: expandedWidth) }, timeout: 5),
            "Second Cmd-B must re-expand the sidebar"
        )
    }

    /// Selecting a session row does not collapse the sidebar. [[0065]] regression.
    @MainActor
    func testSelectingSessionRowKeepsSidebarExpanded() throws {
        let app = BattyUITestHarness.launchBatty(script: [
            ["intent": "createSession", "name": "Secondary"]
        ])
        defer { app.terminate() }

        XCTAssertNil(BattyUITestHarness.waitForDriverErrors(), "Driver script failed")
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))

        let sidebar = BattyUITestHarness.sidebar(in: app)
        XCTAssertTrue(sidebar.waitForExistence(timeout: 5))
        let initialWidth = sidebar.frame.width

        let secondaryRow = BattyUITestHarness.sessionRow(named: "Secondary", in: app)
        XCTAssertTrue(secondaryRow.waitForExistence(timeout: 5))
        secondaryRow.click()

        XCTAssertTrue(
            waitFor({ (BattyUITestHarness.sidebarWidth(in: app) ?? 0) >= initialWidth - 10 }, timeout: 3),
            "Selecting a session row must not collapse the sidebar ([[0065]] regression)"
        )
    }

    /// Dragging a Session row onto the top of the first row moves it up (#0549).
    @MainActor
    func testDraggingSessionRowReordersSidebar() throws {
        let app = BattyUITestHarness.launchBatty(script: [
            ["intent": "createSession", "name": "Alpha"],
            ["intent": "createSession", "name": "Bravo"],
            ["intent": "createSession", "name": "Charlie"],
        ])
        defer { app.terminate() }

        XCTAssertNil(BattyUITestHarness.waitForDriverErrors(), "Driver script failed")
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))
        _ = try BattyCLI.connect(to: app, from: Self.self)

        let charlie = BattyUITestHarness.sessionRow(named: "Charlie", in: app)
        XCTAssertTrue(charlie.waitForExistence(timeout: 10))
        let before = try XCTUnwrap(BattyCLI.topology()?.sessions.map(\.name))
        let first = try XCTUnwrap(before.first)
        let top = BattyUITestHarness.sessionRow(named: first, in: app)
        XCTAssertTrue(top.waitForExistence(timeout: 5))

        charlie.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.4, thenDragTo: top.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1)))

        let moved = BattyCLI.waitForTopology(timeout: 5) { topology in
            let names = topology.sessions.map(\.name)
            guard let c = names.firstIndex(of: "Charlie"), let a = names.firstIndex(of: "Alpha") else { return false }
            return c < a
        }
        let after = BattyCLI.topology()?.sessions.map(\.name) ?? []
        XCTAssertNotNil(moved, "the drag did not move Charlie above Alpha: before \(before), after \(after)")
        XCTAssertNotEqual(before, after, "the drag did not reorder the Sessions")
    }

    // MARK: - Helpers
}
