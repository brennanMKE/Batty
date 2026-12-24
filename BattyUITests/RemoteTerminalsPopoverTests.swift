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
    func testShowRemoteTerminalsFromThePalette() throws {
        let app = BattyUITestHarness.launchBattyWithRemoteServer(scenario: "disconnected")
        defer { app.terminate() }
        XCTAssertTrue(app.windows.firstMatch.buttons["toolbar.remote-terminals"].waitForExistence(timeout: 15), "the Remote Terminals toolbar item shows")
        BattyUITestHarness.runPaletteRow("Show Remote Terminals", in: app)
        let list = element("remote-terminals.list", in: app)
        XCTAssertTrue(list.waitForExistence(timeout: 5), "the row opens the Remote Terminals popover")
        XCTAssertFalse(waitFor({ !list.exists }, timeout: 2), "the popover opened, then closed again")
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
        // The chip is one element; its label starts with its tooltip, which
        // names the server and the state.
        let remoteChip = app.descendants(matching: .any).matching(NSPredicate(
            format: "label BEGINSWITH %@", "uitest-remote-ready, on UITest Server, controller"
        )).firstMatch
        XCTAssertTrue(remoteChip.waitForExistence(timeout: 10), "the Tab shows it is a remote terminal this Mac controls")

        app.typeText("x")
        XCTAssertTrue(chip.exists)
        XCTAssertFalse(chip.label.contains("Read-only."), "the reconnected Tab is a controller, so typing shows no read-only hint")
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
    func testATerminalStartedFromAnotherOpensToWatchAndOffersTakeControl() throws {
        let app = launchAndOpen(scenario: "started-from-terminal")
        defer { app.terminate() }

        XCTAssertTrue(element("remote-terminals.group.needsYou", in: app).waitForExistence(timeout: 10), "it is listed under Needs You without Show All")
        let row = element("remote-terminals.row.uitest-started", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        let primary = row.buttons["remote-terminals.row.primary"]
        XCTAssertTrue(primary.waitForExistence(timeout: 5))
        XCTAssertTrue(primary.label.hasPrefix("Observe"), "the primary button is Observe, got \(primary.label)")
        keepScreenshot("needs-you")
        primary.click()

        let chip = BattyUITestHarness.tabChip(named: "uitest-remote-ready", in: app)
        XCTAssertTrue(chip.waitForExistence(timeout: 10), "a remote Tab opens with the server's title")
        func shows(_ role: String) -> Bool {
            app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "uitest-remote-ready, on UITest Server, \(role)"))
                .firstMatch.waitForExistence(timeout: 10)
        }
        XCTAssertTrue(shows("observing"), "the Tab only watches")

        chip.rightClick()
        let takeControl = app.menuItems["Take Control"].firstMatch
        XCTAssertTrue(takeControl.waitForExistence(timeout: 5), "the Tab offers Take Control")
        takeControl.click()
        XCTAssertTrue(shows("controller"), "after Take Control this Mac controls it")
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
        // update, so reopen File until the server list has loaded.
        let loaded = waitFor({
            let shown = BattyUITestHarness.openMenuBarMenu("File", anchor: "New Window", in: app, timeout: 2)?.menuItems["New Remote Terminal\u{2026}"].exists ?? false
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
