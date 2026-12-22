// RemoteFileLinkTests.swift

import AppKit
import XCTest

/// ⌘-click on a file link in a remote Tab, against the stand-in Paired Server
/// (`BATTY_UI_TEST_FAKE_GATEWAY`), which echoes a controller's input.
nonisolated final class RemoteFileLinkTests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testCommandClickOnAFileLinkCopiesThePath() {
        let app = launchAndReconnect()
        defer { app.terminate() }

        // Enough copies to wrap, so the click has more than one row to land on.
        app.typeText(String(repeating: "file:///etc/hosts ", count: 12))

        // Inside the first link, which starts on the second row after "$ ".
        let terminal = commandClick(at: CGVector(dx: 100, dy: 30), in: app)
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "/etc/hosts")

        terminal.click()
        app.typeText("still-focused")
        var typed = false
        for _ in 0..<5 where !typed {
            app.typeKey("a", modifierFlags: .command)
            app.typeKey("c", modifierFlags: .command)
            typed = waitFor({ NSPasteboard.general.string(forType: .string)?.contains("still-focused") == true }, timeout: 2)
        }
        XCTAssertTrue(typed, "the terminal still takes clicks and typing after the notice")
    }

    /// The stand-in server's first row ends in an OSC 8 link whose text is
    /// not its address (`UITestGateway.replayScreen`).
    @MainActor
    func testCommandClickOnAnOSC8FileLinkCopiesThePath() {
        let app = launchAndReconnect()
        defer { app.terminate() }

        // The link covers columns 20 to 59 of the first row.
        _ = commandClick(at: CGVector(dx: 260, dy: 12), in: app)
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "/srv/uitest/a b.txt")
    }

    /// Clears the clipboard, then opens a remote Tab this Mac controls.
    @MainActor
    private func launchAndReconnect() -> XCUIApplication {
        NSPasteboard.general.clearContents()
        let app = BattyUITestHarness.launchBattyWithRemoteServer(scenario: "disconnected")
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        XCTAssertTrue(window.buttons["toolbar.remote-terminals"].waitForExistence(timeout: 15), "the Remote Terminals toolbar item shows")
        XCTAssertTrue(BattyUITestHarness.openRemoteTerminals(app).exists, "⌘U opens the Remote Terminals popover")
        let reconnect = BattyUITestHarness.element("remote-terminals.row.uitest-disconnected", in: app)
            .buttons["remote-terminals.row.primary"]
        XCTAssertTrue(reconnect.waitForExistence(timeout: 10))
        reconnect.click()

        let remoteChip = app.descendants(matching: .any).matching(NSPredicate(
            format: "label BEGINSWITH %@", "uitest-remote-ready, on UITest Server, controller"
        )).firstMatch
        XCTAssertTrue(remoteChip.waitForExistence(timeout: 15), "the Tab shows a remote terminal this Mac controls")
        return app
    }

    /// ⌘-clicks until the notice shows, and returns the terminal. A click
    /// before the text is drawn does nothing, and drawing has no signal here.
    @MainActor
    private func commandClick(at offset: CGVector, in app: XCUIApplication) -> XCUIElement {
        let terminal = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'pane-terminal.'"))
            .firstMatch
        XCTAssertTrue(terminal.waitForExistence(timeout: 5))
        let link = terminal.coordinate(withNormalizedOffset: .zero).withOffset(offset)
        let notice = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'pane-notice.'"))
            .firstMatch
        var copied = false
        for _ in 0..<5 where !copied {
            XCUIElement.perform(withKeyModifiers: .command) {
                link.hover()
                link.click()
            }
            copied = notice.waitForExistence(timeout: 2)
        }
        XCTAssertTrue(copied, "⌘-click on the link shows the notice")
        XCTAssertEqual(BattyUITestHarness.text(of: notice), "Path on UITest Server copied")
        return terminal
    }
}
