// RemoteTerminalsPopoverTests.swift

import XCTest

/// The Remote Terminals popover (⌘U) against the stand-in Paired Server
/// (`BATTY_UI_TEST_FAKE_GATEWAY`): its groups, their order, the Disconnected
/// group's Reconnect, and the empty state.
nonisolated final class RemoteTerminalsPopoverTests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    private func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        BattyUITestHarness.element(identifier, in: app)
    }

    /// Waits for the toolbar item (the gate is open and the server answered),
    /// then opens the popover.
    @MainActor
    private func launchAndOpen(scenario: String) -> XCUIApplication {
        let app = BattyUITestHarness.launchBattyWithRemoteServer(scenario: scenario)
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        XCTAssertTrue(window.buttons["toolbar.remote-terminals"].waitForExistence(timeout: 15), "the Remote Terminals toolbar item shows")
        XCTAssertTrue(BattyUITestHarness.openRemoteTerminals(app).exists, "⌘U opens the Remote Terminals popover")
        return app
    }

    @MainActor
    func testDisconnectedGroupReconnects() throws {
        let app = launchAndOpen(scenario: "disconnected")
        defer { app.terminate() }

        let header = element("remote-terminals.group.disconnected", in: app)
        let row = element("remote-terminals.row.uitest-disconnected", in: app)
        XCTAssertTrue(header.waitForExistence(timeout: 10), "the Disconnected group shows")
        XCTAssertTrue(row.waitForExistence(timeout: 5), "the disconnected terminal's row shows")
        XCTAssertGreaterThan(row.frame.minY, header.frame.minY, "the row sits under the Disconnected header")

        let primary = row.buttons["remote-terminals.row.primary"]
        XCTAssertTrue(primary.waitForExistence(timeout: 5))
        XCTAssertTrue(primary.label.hasPrefix("Reconnect"), "the primary button is Reconnect, got \(primary.label)")
        primary.click()

        let list = element("remote-terminals.list", in: app)
        XCTAssertTrue(waitFor({ !list.exists }, timeout: 5), "the popover closes after Reconnect")

        let chip = BattyUITestHarness.tabChip(named: "uitest-remote-ready", in: app)
        XCTAssertTrue(chip.waitForExistence(timeout: 10), "a remote Tab opens with the server's title")
        // The chip's `tab-chip.<title>` identifier reaches its children, so the
        // glyph's own identifier may not survive; the remote chip's
        // accessibility label (its tooltip) names the server and the state.
        let remoteChip = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == %@ OR label BEGINSWITH %@",
            "tab-remote-indicator", "uitest-remote-ready, on UITest Server, controller"
        )).firstMatch
        XCTAssertTrue(remoteChip.waitForExistence(timeout: 10), "the Tab shows it is a remote terminal this Mac controls")

        app.typeText("x")
        XCTAssertTrue(chip.exists)
        XCTAssertFalse(element("tab-remote-readonly-hint", in: app).exists, "the reconnected Tab is a controller, so typing shows no read-only hint")
    }

    @MainActor
    func testDisconnectedRowReconnectsOnReturn() throws {
        let app = launchAndOpen(scenario: "disconnected")
        defer { app.terminate() }

        XCTAssertTrue(element("remote-terminals.row.uitest-disconnected", in: app).waitForExistence(timeout: 10))
        app.typeKey(.downArrow, modifierFlags: [])
        app.typeKey(.return, modifierFlags: [])

        let chip = BattyUITestHarness.tabChip(named: "uitest-remote-ready", in: app)
        XCTAssertTrue(chip.waitForExistence(timeout: 10), "Return on the selected row reconnects it")
    }

    @MainActor
    func testControlledElsewhereOffersObserveFirst() throws {
        let app = launchAndOpen(scenario: "mixed")
        defer { app.terminate() }

        let row = element("remote-terminals.row.uitest-controlled-elsewhere", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        let primary = row.buttons["remote-terminals.row.primary"]
        XCTAssertTrue(primary.waitForExistence(timeout: 5))
        XCTAssertTrue(primary.label.hasPrefix("Observe"), "the primary button is Observe, got \(primary.label)")

        let more = row.descendants(matching: .any).matching(identifier: "remote-terminals.row.more").firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 5))
        more.click()
        let menuItems = app.menuItems
        XCTAssertTrue(waitFor({ menuItems.count > 0 }, timeout: 5), "the … menu opens")
        XCTAssertFalse(menuItems["Control"].exists, "no Control while another Mac controls it")
        XCTAssertFalse(menuItems["Reconnect"].exists, "no Reconnect while another Mac controls it")
        app.typeKey(.escape, modifierFlags: [])
    }

    @MainActor
    func testGroupsAppearInOrder() throws {
        let app = launchAndOpen(scenario: "mixed")
        defer { app.terminate() }

        let order = ["needsYou", "disconnected", "agents", "running", "ended"]
        // Ended needs a second listing, which the popover's own refresh brings.
        XCTAssertTrue(element("remote-terminals.group.ended", in: app).waitForExistence(timeout: 15), "the Ended group shows")
        var headers: [(id: String, y: CGFloat)] = []
        for id in order {
            let header = element("remote-terminals.group.\(id)", in: app)
            XCTAssertTrue(header.waitForExistence(timeout: 5), "the \(id) group shows")
            headers.append((id, header.frame.minY))
        }
        XCTAssertEqual(headers.sorted { $0.y < $1.y }.map(\.id), order, "the groups read in the design's order")
    }

    @MainActor
    func testEmptyServerShowsNoRows() throws {
        let app = BattyUITestHarness.launchBattyWithRemoteServer(scenario: "empty")
        defer { app.terminate() }
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))

        // No toolbar item with no active terminal, and an open menu doesn't
        // update, so reopen File until the server list has loaded. Menu items
        // are found by title (`Commands` drop accessibility identifiers).
        let menuBar = app.menuBars.firstMatch
        let loaded = waitFor({
            menuBar.menuBarItems["File"].click()
            let shown = menuBar.menuItems["New Window"].waitForExistence(timeout: 2) && menuBar.menuItems["New Remote Terminal\u{2026}"].exists
            app.typeKey(.escape, modifierFlags: [])
            return shown
        }, timeout: 15)
        XCTAssertTrue(loaded, "the gate opened and the server list loaded")

        let popover = BattyUITestHarness.openRemoteTerminals(app)
        XCTAssertEqual(popover.identifier, "remote-terminals.empty", "an empty server shows the empty state")
        XCTAssertTrue(popover.exists)
        XCTAssertFalse(element("remote-terminals.list", in: app).exists)
        XCTAssertFalse(element("remote-terminals.row.uitest-disconnected", in: app).exists, "another scenario's terminal never shows")
        XCTAssertFalse(element("remote-terminals.row.primary", in: app).exists, "no rows")
    }
}
