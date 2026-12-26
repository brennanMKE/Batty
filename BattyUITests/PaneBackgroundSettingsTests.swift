// PaneBackgroundSettingsTests.swift

import XCTest

nonisolated final class PaneBackgroundSettingsTests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
        BattyUITestHarness.sweepSentinels()
    }

    override func tearDownWithError() throws {
        BattyUITestHarness.sweepSentinels()
    }

    @MainActor
    private func gears(in app: XCUIApplication) -> XCUIElementQuery {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'pane-background-settings.'"))
    }

    @MainActor
    private func eyes(in app: XCUIApplication) -> XCUIElementQuery {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'pane-eye-toggle.'"))
    }

    @MainActor
    private func expandPaneList(in app: XCUIApplication) {
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))
        var disclosure = app.disclosureTriangles.firstMatch
        if !disclosure.waitForExistence(timeout: 5) {
            disclosure = app.descendants(matching: .disclosureTriangle).firstMatch
        }
        XCTAssertTrue(disclosure.waitForExistence(timeout: 5))
        disclosure.click()
        XCTAssertTrue(eyes(in: app).firstMatch.waitForExistence(timeout: 5))
    }

    @MainActor
    private func waitForValue(_ element: XCUIElement, _ expected: String) -> Bool {
        BattyUITestHarness.waitFor({ element.value as? String == expected }, timeout: 5, description: "value \(expected)")
    }

    @MainActor
    func testGearOpensSheetShowingFollowState() throws {
        let app = BattyUITestHarness.launchBatty()
        defer { app.terminate() }
        expandPaneList(in: app)

        gears(in: app).firstMatch.click()
        let follow = app.buttons["pane-background-sheet.follow"]
        XCTAssertTrue(follow.waitForExistence(timeout: 5))
        XCTAssertTrue(waitForValue(follow, "selected"))
        for (id, label) in [("image-opacity", "Image Opacity"), ("terminal-opacity", "Terminal Opacity")] {
            let slider = app.sliders["pane-background-sheet.\(id)"]
            XCTAssertTrue(slider.waitForExistence(timeout: 5), "no \(label)")
            XCTAssertEqual(slider.label, label)
        }
    }

    @MainActor
    func testCustomThenCancelReturnsToFollowing() throws {
        let app = BattyUITestHarness.launchBatty()
        defer { app.terminate() }
        expandPaneList(in: app)

        let gear = gears(in: app).firstMatch
        XCTAssertTrue(waitForValue(gear, "following"))
        gear.click()
        let custom = app.buttons["pane-background-sheet.custom"]
        XCTAssertTrue(custom.waitForExistence(timeout: 5))
        custom.click()
        XCTAssertTrue(waitForValue(gear, "custom"))
        app.buttons["pane-background-sheet.cancel"].click()
        XCTAssertTrue(waitForValue(gear, "following"))
    }

    // MARK: - Tab chip

    /// Opens the first chip's menu and chooses `title`.
    @MainActor
    private func chooseInTabMenu(_ title: String, in app: XCUIApplication) {
        let chip = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'tab-chip.'")).firstMatch
        XCTAssertTrue(chip.waitForExistence(timeout: 10), "no Tab chip")
        chip.rightClick()
        let item = app.menuItems[title]
        XCTAssertTrue(item.waitForExistence(timeout: 5), "the Tab chip menu has no \(title)")
        XCTAssertTrue(item.isEnabled, "\(title) is disabled")
        item.click()
    }

    /// The Tab's own background, set in its sheet and cleared in its menu, shows in the Pane's gear.
    @MainActor
    func testTabChipMenuOpensTabBackgroundSheet() throws {
        let app = BattyUITestHarness.launchBatty()
        defer { app.terminate() }
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))
        expandPaneList(in: app)
        let gear = gears(in: app).firstMatch
        XCTAssertTrue(waitForValue(gear, "following"))

        chooseInTabMenu("Background\u{2026}", in: app)
        let follow = app.buttons["tab-background-sheet.follow"]
        XCTAssertTrue(follow.waitForExistence(timeout: 5))
        XCTAssertTrue(waitForValue(follow, "selected"))
        app.buttons["tab-background-sheet.custom"].click()
        XCTAssertTrue(waitForValue(follow, "unselected"))
        app.buttons["tab-background-sheet.done"].click()
        XCTAssertTrue(BattyUITestHarness.waitFor({ !follow.exists }, timeout: 5, description: "the sheet closes"))
        XCTAssertTrue(waitForValue(gear, "custom"), "the gear says following while the Tab has its own background")

        chooseInTabMenu("Clear Background", in: app)
        XCTAssertTrue(waitForValue(gear, "following"), "Clear Background left the Tab's own background")
    }
}
