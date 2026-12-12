// CopyRoutingTests.swift

import AppKit
import XCTest

/// ⌘C copies the focused Pane's selection even after a click moved the first
/// responder off the terminal, and copies nothing when nothing is selected.
nonisolated final class CopyRoutingTests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
        BattyUITestHarness.sweepSentinels()
    }

    override func tearDownWithError() throws {
        BattyUITestHarness.sweepSentinels()
    }

    @MainActor
    private func seedPasteboard() -> String {
        let seed = "batty-uitest-copy-seed-\(UUID().uuidString)"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(seed, forType: .string)
        return seed
    }

    /// Splits a terminal Pane that prints `text`, then waits until the script
    /// has printed it. Returns the new Pane's terminal body.
    @MainActor
    private func splitPrinting(_ text: String, beside paneID: UUID, in app: XCUIApplication) throws -> XCUIElement {
        let scratch = try BattyCLI.makeScratchDirectory()
        let printed = BattyUITestHarness.sentinelPath(named: "copy-routing-printed")
        let body = "printf '%s\\n' '\(text)'; touch '\(printed)'; exec sleep 600"
        let script = try BattyCLI.makeScript(in: scratch, named: "print.sh", body: body)
        let newPane = try XCTUnwrap(
            BattyCLI.runExpectingSuccess(["pane", "split", "-h", "--pane", paneID.uuidString, "--command", script]).ids.last
        )
        XCTAssertTrue(BattyUITestHarness.waitForFile(at: printed, timeout: 10), "the Pane's script never ran")
        let terminal = BattyScreen.element("pane-terminal.\(newPane.uuidString)", in: app)
        XCTAssertTrue(terminal.waitForExistence(timeout: 10))
        return terminal
    }

    @MainActor
    func testCommandCCopiesTheFocusedPaneSelectionAfterClickingTheSidebar() throws {
        let (app, _, initial) = try BattyCLI.launchConnected(from: Self.self)
        defer { app.terminate() }
        let session = try XCTUnwrap(initial.selectedSession)
        let sentinel = "batty-copy-sentinel-\(UUID().uuidString.prefix(8))"
        let seed = seedPasteboard()

        let terminal = try splitPrinting(sentinel, beside: session.focusedPaneID, in: app)
        terminal.click()
        app.typeKey("a", modifierFlags: .command)

        let row = BattyUITestHarness.sessionRow(named: session.name, in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.click()

        app.typeKey("c", modifierFlags: .command)
        XCTAssertTrue(
            waitFor({ NSPasteboard.general.string(forType: .string)?.contains(sentinel) == true }, timeout: 5),
            "⌘C after a Sidebar click must copy the focused Pane's selection; pasteboard is still the seed: \(NSPasteboard.general.string(forType: .string) == seed)"
        )
    }

    @MainActor
    func testCommandCWithNoSelectionLeavesThePasteboardUnchanged() throws {
        let (app, _, initial) = try BattyCLI.launchConnected(from: Self.self)
        defer { app.terminate() }
        let session = try XCTUnwrap(initial.selectedSession)

        let terminal = try splitPrinting("batty-copy-unselected", beside: session.focusedPaneID, in: app)
        terminal.click()
        let seed = seedPasteboard()

        app.typeKey("c", modifierFlags: .command)
        XCTAssertFalse(
            waitFor({ NSPasteboard.general.string(forType: .string) != seed }, timeout: 2),
            "⌘C with nothing selected must leave the pasteboard unchanged"
        )
    }
}
