// RemoteTerminalsPopoverTests.swift

import XCTest

/// The Remote Terminals popover (⌘U) against the stand-in Paired Server
/// (`BATTY_UI_TEST_FAKE_GATEWAY`): Reconnect with a click and with a key, and
/// a terminal that is only watched at first. What the popover draws is in
/// `RemoteTerminalsPopoverViewTests` (BattyKit); without a terminal it opens
/// in `ProjectsStartupTests/testTrustSheetEscapeCancelsTheOpenAndReturnRunsNothing`.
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
    private func launchAndOpen(scenario: String, extraArguments: [String] = []) -> XCUIApplication {
        let app = BattyUITestHarness.launchBattyWithRemoteServer(scenario: scenario, extraArguments: extraArguments)
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        XCTAssertTrue(window.buttons["toolbar.remote-terminals"].waitForExistence(timeout: 15), "the Remote Terminals toolbar item shows")
        XCTAssertTrue(BattyUITestHarness.openRemoteTerminals(app).exists, "⌘U opens the Remote Terminals popover")
        return app
    }

    @MainActor
    func testDisconnectedGroupReconnects() throws {
        let app = BattyUITestHarness.launchBattyWithRemoteServer(scenario: "disconnected")
        defer { app.terminate() }
        XCTAssertTrue(app.windows.firstMatch.buttons["toolbar.remote-terminals"].waitForExistence(timeout: 15), "the Remote Terminals toolbar item shows")
        // From the Command Palette, whose sheet closes first.
        BattyUITestHarness.runPaletteRow("Show Remote Terminals", in: app)
        XCTAssertTrue(element("remote-terminals.list", in: app).waitForExistence(timeout: 5), "the palette's row opens the Remote Terminals popover")
        XCTAssertFalse(waitFor({ !self.element("remote-terminals.list", in: app).exists }, timeout: 2), "the popover opened, then closed again")

        let header = element("remote-terminals.section.disconnected", in: app)
        let row = element("remote-terminals.row.uitest-disconnected", in: app)
        XCTAssertTrue(header.waitForExistence(timeout: 10), "the Disconnected section shows")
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

        let row = element("remote-terminals.row.uitest-disconnected", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 10))

        // A click on the row's name, then one between its texts and its buttons,
        // takes the keyboard from the search field: letters start a new search.
        let field = element("remote-terminals.filter", in: app)
        let noMatches = element("remote-terminals.no-matches", in: app)
        for (place, offset) in [("name", CGVector(dx: 0.06, dy: 0.25)), ("empty part", CGVector(dx: 0.55, dy: 0.5))] {
            app.typeKey("f", modifierFlags: .command)
            app.typeText("uitest")
            XCTAssertTrue(waitFor({ field.value as? String == "uitest" }, timeout: 5), "\u{2318}F goes to the search field")
            XCTAssertTrue(row.waitForExistence(timeout: 5), "the row matches")
            row.coordinate(withNormalizedOffset: offset).click()
            app.typeText("zz")
            XCTAssertTrue(noMatches.waitForExistence(timeout: 5), "typing on the list searches")
            XCTAssertEqual(field.value as? String, "zz", "a click on the row's \(place) goes to the list, so the letters replace the text")
            app.typeKey(.escape, modifierFlags: [])
            XCTAssertTrue(row.waitForExistence(timeout: 5), "Escape clears the search")
        }

        app.typeKey(.downArrow, modifierFlags: [])
        app.typeKey(.return, modifierFlags: [])

        let chip = BattyUITestHarness.tabChip(named: "uitest-remote-ready", in: app)
        XCTAssertTrue(chip.waitForExistence(timeout: 10), "Return on the selected row reconnects it")
    }

    @MainActor
    func testATerminalStartedFromAnotherOpensToWatchAndOffersTakeControl() throws {
        // Only a Theme colors what is around the terminal.
        let app = launchAndOpen(scenario: "started-from-terminal", extraArguments: [
            "-co.sstools.Batty.themeName.dark", "Dracula", "-co.sstools.Batty.themeName.light", "Dracula"
        ])
        defer { app.terminate() }

        let row = element("remote-terminals.row.uitest-started", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertTrue(row.label.contains("Needs an answer"), "the row says that it asks, got \(row.label)")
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
        let terminal = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'pane-terminal.'")).firstMatch
        XCTAssertTrue(terminal.waitForExistence(timeout: 5))
        let drawn = waitFor({ self.isDrawn(terminal) }, timeout: 10)
        keepScreenshot("observing")
        XCTAssertTrue(drawn, "the observed terminal is one flat color")

        chip.rightClick()
        let takeControl = app.menuItems["Take Control"].firstMatch
        XCTAssertTrue(takeControl.waitForExistence(timeout: 5), "the Tab offers Take Control")
        takeControl.click()
        XCTAssertTrue(shows("controller"), "after Take Control this Mac controls it")
    }

    /// Whether the left half of `terminal`, which has no notice over it, shows more than one
    /// color: the text and the hairline around the server's grid.
    @MainActor
    private func isDrawn(_ terminal: XCUIElement) -> Bool {
        guard let image = terminal.screenshot().image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let half = image.cropping(to: CGRect(x: 0, y: 0, width: image.width / 2, height: image.height)) else { return false }
        let width = half.width, height = half.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return false }
        context.draw(half, in: CGRect(x: 0, y: 0, width: width, height: height))
        let margin = (height / 2 * width + 8) * 4
        let inked = stride(from: 0, to: pixels.count, by: 4).count { offset in
            (0 ..< 3).contains { abs(Int(pixels[offset + $0]) - Int(pixels[margin + $0])) > 48 }
        }
        return Double(inked) > 0.0005 * Double(width * height)
    }
}
