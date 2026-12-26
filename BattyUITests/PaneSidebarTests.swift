// PaneSidebarTests.swift

import XCTest

/// Sidebar pane-tree suite for [[0258]] (regressions from [[0256]]).
///
/// Covers: the session-row chevron expanding/collapsing the pane list,
/// clicking a pane row never blanking the detail area (the pane-id →
/// selectedSessionID leak), hide auto-expanding the pane list, and a click on
/// a hidden Pane's row bringing it back.
nonisolated final class PaneSidebarTests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
        BattyUITestHarness.sweepSentinels()
    }

    override func tearDownWithError() throws {
        BattyUITestHarness.sweepSentinels()
    }

    // MARK: - Element lookups

    /// The session row's native disclosure triangle in the Sidebar's
    /// NSOutlineView.
    @MainActor
    private func chevron(in app: XCUIApplication) -> XCUIElement {
        let triangle = app.disclosureTriangles.firstMatch
        if triangle.exists { return triangle }
        return app.descendants(matching: .disclosureTriangle).firstMatch
    }

    /// Matches each `PaneRow`'s own AX container element. `SessionSidebarView`
    /// marks `PaneRow` `.accessibilityElement(children: .contain)` before
    /// applying this identifier — without it, SwiftUI on macOS folds the row
    /// into a single leaf and the identifier spreads to every child,
    /// including the eye toggle's own `pane-eye-toggle.<uuid>` below (same
    /// mechanism as the tab bar's `tab-chip.<title>`, `PaneView.swift:219-225`).
    @MainActor
    private func paneRowCount(in app: XCUIApplication) -> Int {
        app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'pane-row.'")
        ).count
    }

    @MainActor
    private func firstPaneRow(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'pane-row.'")
        ).firstMatch
    }

    @MainActor
    private func noSessionPlaceholder(in app: XCUIApplication) -> XCUIElement {
        app.staticTexts["No Session Selected"].firstMatch
    }

    // MARK: - Chevron expand/collapse

    /// The pane list starts collapsed (even after a split), the chevron
    /// expands it, and a second click collapses it again — for any pane count.
    @MainActor
    func testChevronExpandsAndCollapsesPaneList() throws {
        let app = BattyUITestHarness.launchBatty()
        defer { app.terminate() }

        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("d", modifierFlags: [.command])

        // Collapsed by default: no pane rows even with 2 panes.
        pause(0.5)
        XCTAssertEqual(paneRowCount(in: app), 0,
                       "Pane list must start collapsed")

        let disclosure = chevron(in: app)
        XCTAssertTrue(disclosure.waitForExistence(timeout: 5),
                      "Session row must show a disclosure chevron")

        disclosure.click()
        XCTAssertTrue(
            waitFor({ self.paneRowCount(in: app) == 2 }, timeout: 5),
            "Expanding must reveal one row per pane"
        )

        disclosure.click()
        XCTAssertTrue(
            waitFor({ self.paneRowCount(in: app) == 0 }, timeout: 5),
            "Second click must collapse the pane list"
        )
    }

    /// Single-pane sessions expose the chevron too.
    @MainActor
    func testChevronPresentForSinglePaneSession() throws {
        let app = BattyUITestHarness.launchBatty()
        defer { app.terminate() }

        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))

        let disclosure = chevron(in: app)
        XCTAssertTrue(disclosure.waitForExistence(timeout: 5),
                      "Chevron must exist for a single-pane session")

        disclosure.click()
        XCTAssertTrue(
            waitFor({ self.paneRowCount(in: app) == 1 }, timeout: 5),
            "Expanding a single-pane session must show its one pane row"
        )
    }

    // MARK: - Selection leak ([[0258]] core regression)

    /// Clicking a pane row must not write the pane id into the session
    /// selection — the detail area must never show "No Session Selected".
    @MainActor
    func testClickingPaneRowDoesNotBlankSession() throws {
        let app = BattyUITestHarness.launchBatty()
        defer { app.terminate() }

        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("d", modifierFlags: [.command])

        let disclosure = chevron(in: app)
        XCTAssertTrue(disclosure.waitForExistence(timeout: 5))
        disclosure.click()
        XCTAssertTrue(waitFor({ self.paneRowCount(in: app) == 2 }, timeout: 5))

        firstPaneRow(in: app).click()
        pause(1)
        XCTAssertFalse(noSessionPlaceholder(in: app).exists,
                       "Clicking a pane row must not deselect the session ([[0258]] regression)")
        XCTAssertEqual(paneRowCount(in: app), 2,
                       "Pane rows must survive a pane-row click")
    }

    // MARK: - Hide / show via the sidebar

    /// Hiding a pane from its title-row eye auto-expands the sidebar pane
    /// list, and the hidden pane's row brings it back, with a width also when
    /// its neighbour was split meanwhile (#1147).
    @MainActor
    func testHidingPaneAutoExpandsPaneList() throws {
        let app = BattyUITestHarness.launchBatty()
        defer { app.terminate() }

        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("d", modifierFlags: [.command])

        pause(0.5)
        XCTAssertEqual(paneRowCount(in: app), 0, "Pane list starts collapsed")

        let prefix = "pane-terminal."
        XCTAssertTrue(
            waitFor({ BattyScreen.identifiers(withPrefix: prefix, in: app).count == 2 }, timeout: 10),
            "Cmd-D must give two panes"
        )
        let left = try XCTUnwrap(BattyScreen.elements(withPrefix: prefix, in: app).min { $0.frame.minX < $1.frame.minX })
        let paneID = String(left.identifier.dropFirst(prefix.count))
        let titleEye = BattyScreen.element("pane-eye-button.\(paneID)", in: app)
        XCTAssertTrue(titleEye.waitForExistence(timeout: 5),
                      "Pane title rows must show the hide eye after a split")
        titleEye.click()

        XCTAssertTrue(
            waitFor({ self.paneRowCount(in: app) == 2 }, timeout: 5),
            "Hiding a pane must auto-expand the sidebar pane list"
        )
        XCTAssertFalse(noSessionPlaceholder(in: app).exists,
                       "Hiding a pane must not deselect the session")
        XCTAssertTrue(
            waitFor({ !BattyScreen.identifiers(withPrefix: prefix, in: app).contains(prefix + paneID) }, timeout: 5),
            "the left pane must be hidden"
        )

        app.typeKey("d", modifierFlags: [.command])
        XCTAssertTrue(
            waitFor({ BattyScreen.identifiers(withPrefix: prefix, in: app).count == 2 }, timeout: 10),
            "Cmd-D must split the visible pane"
        )
        BattyScreen.element("pane-row.\(paneID)", in: app).click()
        let shown = BattyScreen.element(prefix + paneID, in: app)
        XCTAssertTrue(shown.waitForExistence(timeout: 5), "a click on its row must show the hidden pane again")
        XCTAssertTrue(waitFor({ shown.frame.width > 100 }, timeout: 5),
                      "the pane must come back with a usable width, got \(shown.frame.width)")
    }
}
