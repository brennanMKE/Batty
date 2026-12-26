// FuzzyFinderTests.swift

import XCTest

/// Fuzzy finder regression suite for [[0168]].
///
/// Covers Command Palette (Cmd-Shift-P) and Open Quickly (Cmd-Shift-O).
/// Assertions use the `command-palette.root` and `open-quickly.root`
/// accessibility identifiers added in [[0158]] prep work.
nonisolated final class FuzzyFinderTests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
        BattyUITestHarness.sweepSentinels()
    }

    override func tearDownWithError() throws {
        BattyUITestHarness.sweepSentinels()
    }

    // MARK: - Command Palette — would catch [[0126]], [[0150]]

    /// Cmd-Shift-P opens the command palette. Would have caught [[0126]] wiring breaks.
    @MainActor
    func testCmdShiftPOpensCommandPalette() throws {
        let app = BattyUITestHarness.launchBatty()
        defer { app.terminate() }

        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("p", modifierFlags: [.command, .shift])

        let palette = app.descendants(matching: .any)
            .matching(identifier: "command-palette.root").firstMatch
        XCTAssertTrue(
            palette.waitForExistence(timeout: 5),
            "command-palette.root must appear after Cmd-Shift-P ([[0126]] regression)"
        )
    }

    /// Escape dismisses the Command Palette without firing any action.
    @MainActor
    func testEscapeDismissesCommandPalette() throws {
        let app = BattyUITestHarness.launchBatty()
        defer { app.terminate() }

        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("p", modifierFlags: [.command, .shift])

        let palette = app.descendants(matching: .any)
            .matching(identifier: "command-palette.root").firstMatch
        XCTAssertTrue(palette.waitForExistence(timeout: 5))

        // Record pane count before dismissal.
        let panesBefore = panesQuery(in: app).count

        // Dismiss with Escape.
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(
            waitFor({ !palette.exists }, timeout: 5),
            "Palette must dismiss after Escape without any action"
        )

        // No new pane should have been created.
        XCTAssertEqual(panesQuery(in: app).count, panesBefore,
                       "Escape must not fire any action")
    }

    // MARK: - Open Quickly — would catch [[0128]], [[0150]]

    /// Cmd-Shift-O opens the Open Quickly picker. Would have caught [[0128]] wiring.
    @MainActor
    func testCmdShiftOOpensOpenQuickly() throws {
        let app = BattyUITestHarness.launchBatty()
        defer { app.terminate() }

        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("o", modifierFlags: [.command, .shift])

        let picker = app.descendants(matching: .any)
            .matching(identifier: "open-quickly.root").firstMatch
        XCTAssertTrue(
            picker.waitForExistence(timeout: 5),
            "open-quickly.root must appear after Cmd-Shift-O ([[0128]] regression)"
        )
    }

    /// Escape dismisses Open Quickly without jumping.
    @MainActor
    func testEscapeDismissesOpenQuickly() throws {
        let app = BattyUITestHarness.launchBatty(script: [
            ["intent": "createSession", "name": "Session 2"]
        ])
        defer { app.terminate() }

        XCTAssertNil(BattyUITestHarness.waitForDriverErrors(), "Driver script failed")
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))

        // Start on Session 2.
        let session2Row = BattyUITestHarness.sessionRow(named: "Session 2", in: app)
        XCTAssertTrue(session2Row.waitForExistence(timeout: 5))
        session2Row.click()

        app.typeKey("o", modifierFlags: [.command, .shift])
        let picker = app.descendants(matching: .any)
            .matching(identifier: "open-quickly.root").firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 5))

        // Dismiss without selecting anything.
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(
            waitFor({ !picker.exists }, timeout: 5),
            "Open Quickly must dismiss on Escape"
        )
        // Session 2 should remain selected.
        XCTAssertTrue(
            BattyUITestHarness.sessionRow(named: "Session 2", in: app).waitForExistence(timeout: 3),
            "Session 2 should still be visible after Escape-dismiss"
        )
    }

    // MARK: - Helpers

    @MainActor
    private func panesQuery(in app: XCUIApplication) -> XCUIElementQuery {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'pane-terminal.'"))
    }
}
