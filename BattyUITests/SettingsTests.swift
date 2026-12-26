// SettingsTests.swift

import AppKit
import XCTest

/// Settings window regression suite for [[0166]].
///
/// The Settings window opens with its panes and closes by itself. What the
/// panes hold is in the unit tests `SettingsPaneContentTests`.
nonisolated final class SettingsTests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
        BattyUITestHarness.sweepSentinels()
    }

    override func tearDownWithError() throws {
        BattyUITestHarness.sweepSentinels()
    }

    // MARK: - Settings window — would catch [[0034]] regressions

    /// Cmd-, opens the Settings window. [[0034]] baseline.
    @MainActor
    func testCmdCommaOpensSettings() throws {
        let app = BattyUITestHarness.launchBatty()
        defer { app.terminate() }

        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))
        XCTAssertEqual(app.sheets.count, 0, "a fresh launch must ask nothing")
        app.typeKey(",", modifierFlags: [.command])

        // Settings opens as a separate window titled "Batty Settings" or
        // "Settings". Assert any second window appears.
        XCTAssertTrue(
            waitFor({ app.windows.count >= 2 }, timeout: 5),
            "Cmd-, must open the Settings window ([[0034]] regression)"
        )

        // What the panes hold and how each switch works is in
        // `SettingsPaneContentTests`. Here: the real app draws those parts, with
        // its own defaults, helpers and update feed.
        let general = app.toolbars.buttons["General"]
        XCTAssertTrue(general.waitForExistence(timeout: 10))
        general.click()
        assertOff("settings.autoPromoteSessions", in: app)
        XCTAssertTrue(BattyScreen.element("settings.photon.install", in: app).waitForExistence(timeout: 10), "no Install PhotonHTTP… button")
        XCTAssertFalse(BattyScreen.element("settings.updates.checkAutomatically", in: app).exists, "Batty Beta has no update feed")

        app.toolbars.buttons["Advanced"].click()
        assertOff("settings.agents.mcpAllTools", in: app)
        assertOff("settings.remoteTerminals.enabled", in: app)
        XCTAssertFalse(app.buttons["settings.remoteTerminals.addServer"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["settings.cli.row"].exists)
        XCTAssertTrue(app.buttons["settings.agents.help"].exists)
        XCTAssertTrue(app.buttons["settings.agents.addToProject"].exists)

        // Never clicks Install: nothing may be written to the VM's home.
        let install = app.buttons["settings.agents.install"]
        let checkbox = app.checkBoxes["settings.agents.host.agents.checkbox"]
        XCTAssertTrue(checkbox.waitForExistence(timeout: 5))
        XCTAssertFalse(install.isEnabled, "Install Selected… must wait for a checked host")
        checkbox.click()
        XCTAssertTrue(waitFor({ install.isEnabled }, timeout: 5))

        let sentinel = "batty-uitest-sentinel-\(UUID().uuidString)"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(sentinel, forType: .string)
        app.buttons["settings.agents.copyGlobalPrompt"].click()
        XCTAssertTrue(
            waitFor({ NSPasteboard.general.string(forType: .string)?.contains("~/.codex/AGENTS.md") == true }, timeout: 5),
            "Copy Prompt must copy the global instructions prompt"
        )
    }

    @MainActor
    private func assertOff(_ toggle: String, in app: XCUIApplication, line: UInt = #line) {
        let element = app.descendants(matching: .any)[toggle]
        XCTAssertTrue(element.waitForExistence(timeout: 10), "no \(toggle)", line: line)
        XCTAssertEqual("\(element.value ?? "")", "0", "\(toggle) must be off by default", line: line)
    }

    /// Settings window can be dismissed with Cmd-W, and the Cmd-W belongs to
    /// Settings: the content window behind it keeps every Tab (#0196, #0480).
    /// Also: Advanced has no Remote Terminals with their flag off.
    @MainActor
    func testSettingsWindowCanBeDismissed() throws {
        let app = BattyUITestHarness.launchBatty(script: [], extraEnvironment: ["BATTY_UI_TEST_FORCE_REMOTE_TERMINALS_OFF": "1"])
        defer { app.terminate() }

        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))
        let contentIdentifier = app.windows.firstMatch.identifier

        let chipsAtLaunch = BattyScreen.elements(withPrefix: "tab-chip.", in: app).count
        app.typeKey("t", modifierFlags: [.command])
        XCTAssertTrue(waitFor({ BattyScreen.elements(withPrefix: "tab-chip.", in: app).count > chipsAtLaunch }, timeout: 5),
                      "a second Tab must exist so Cmd-W has a Tab it could wrongly close")
        let tabsBefore = BattyScreen.elements(withPrefix: "tab-chip.", in: app).count

        app.typeKey(",", modifierFlags: [.command])
        XCTAssertTrue(waitFor({ app.windows.count >= 2 }, timeout: 5),
                      "Settings must open first")

        let advanced = app.toolbars.buttons["Advanced"]
        XCTAssertTrue(advanced.waitForExistence(timeout: 10))
        advanced.click()
        XCTAssertTrue(app.buttons["settings.agents.install"].waitForExistence(timeout: 5), "Advanced must have loaded")
        XCTAssertFalse(app.descendants(matching: .any)["settings.remoteTerminals.enabled"].exists,
                       "Remote Terminals must be hidden with the flag forced off")

        app.typeKey("w", modifierFlags: [.command])
        XCTAssertTrue(
            waitFor({ app.windows.count < 2 }, timeout: 5),
            "Cmd-W must dismiss the Settings window"
        )
        XCTAssertTrue(
            app.windows.matching(NSPredicate(format: "identifier == %@", contentIdentifier)).firstMatch.exists,
            "Cmd-W in Settings must not close the content window"
        )
        XCTAssertEqual(
            BattyScreen.elements(withPrefix: "tab-chip.", in: app).count, tabsBefore,
            "Cmd-W in Settings must not close a Tab in the content window behind it"
        )
    }
}
