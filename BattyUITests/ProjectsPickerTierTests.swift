// ProjectsPickerTierTests.swift

import XCTest

/// The keys of the two-tier Open Project picker (#0493): the arrows cross from
/// the cards under Recent to those under All Projects, and Escape clears the
/// filter before it closes the sheet. What the sheet draws is in
/// `ProjectPickerShownStateTests`.
nonisolated final class ProjectsPickerTierTests: ProjectsUITestCase {
    private func seed(_ names: [String]) throws -> [[String: Any]] {
        let months = ["Alpha": "01", "Bravo": "06", "Charlie Web": "03", "Delta Web": "05", "Echo": "02", "Foxtrot": "04"]
        return try names.map { name in
            ProjectFixture.project(
                name: name,
                root: try makeDirectory(name.replacingOccurrences(of: " ", with: "-")),
                layout: ProjectFixture.terminal(),
                preset: "singlePane",
                lastOpenedAt: "2026-\(months[name] ?? "01")-01T12:00:00Z"
            )
        }
    }

    @MainActor
    private func card(_ name: String, under container: String, in app: XCUIApplication) -> XCUIElement {
        element(container, in: app).descendants(matching: .any).matching(identifier: "project-picker.card.\(name)").firstMatch
    }

    @MainActor
    private func assertHint(contains name: String, in app: XCUIApplication, _ message: String = "") {
        let hint = element("project-picker.hint", in: app)
        let text = { [hint.label, (hint.value as? String) ?? ""].joined(separator: " ") }
        XCTAssertTrue(waitFor({ text().contains(name) }, timeout: 5), "the hint reads \(text()), expected \(name). \(message)")
    }

    /// A macOS SwiftUI `Text` exposes its string as the static text's `value`, not `label`.
    @MainActor
    private func escapeHint(in app: XCUIApplication) -> String {
        let hint = element("picker-hint.escape", in: app)
        return hint.label.isEmpty ? (hint.value as? String) ?? "" : hint.label
    }

    @MainActor
    private func pressKey(_ key: XCUIKeyboardKey, in app: XCUIApplication) {
        app.typeKey(key.rawValue, modifierFlags: [])
    }

    @MainActor
    func testArrowKeysCrossTheTiersAndHomeAndEndJumpToTheEnds() throws {
        let (app, _) = try launchApp(projects: try seed(["Alpha", "Bravo", "Charlie Web", "Delta Web", "Echo", "Foxtrot"]))
        defer { app.terminate() }

        presentPicker(in: app)
        assertHint(contains: "Bravo", in: app, "the first featured card is not selected")
        pressKey(.downArrow, in: app)
        assertHint(contains: "Charlie Web", in: app, "Down from featured column 0 lands on compact column 0")
        pressKey(.upArrow, in: app)
        assertHint(contains: "Bravo", in: app)
        pressKey(.end, in: app)
        assertHint(contains: "Alpha", in: app)
        pressKey(.home, in: app)
        assertHint(contains: "Bravo", in: app)

        pressKey(.downArrow, in: app)
        pressKey(.rightArrow, in: app)
        assertHint(contains: "Echo", in: app)
        pressReturn(in: app)
        XCTAssertTrue(waitFor({ !self.element("project-picker.root", in: app).exists }, timeout: 10), "the picker did not close after Return")
        _ = waitForSessions(named: "Echo")
    }

    @MainActor
    func testFilteringCollapsesToOneGridAndEscapeIsTwoStep() throws {
        let (app, _) = try launchApp(projects: try seed(["Alpha", "Bravo", "Charlie Web", "Delta Web", "Echo", "Foxtrot"]))
        defer { app.terminate() }

        presentPicker(in: app)
        let field = pickerFilterField(in: app)
        field.click()
        app.typeText("Web")
        XCTAssertTrue(card("Charlie Web", under: "project-picker.rest", in: app).waitForExistence(timeout: 5))
        XCTAssertTrue(card("Delta Web", under: "project-picker.rest", in: app).exists)
        XCTAssertFalse(element("project-picker.featured", in: app).exists, "the Recent tier shows while filtering")
        XCTAssertFalse(element("project-picker.new-project-card", in: app).exists)
        XCTAssertTrue(waitFor({ self.escapeHint(in: app) == "Esc to clear" }, timeout: 5), "the Escape hint reads \(escapeHint(in: app)), expected Esc to clear while filtering")

        pressKey(.escape, in: app)
        XCTAssertTrue(element("project-picker.featured", in: app).waitForExistence(timeout: 5), "Escape did not bring the tiers back")
        XCTAssertTrue(element("project-picker.root", in: app).exists, "the first Escape dismissed the picker")
        XCTAssertTrue(waitFor({ self.escapeHint(in: app) == "Esc to dismiss" }, timeout: 5), "the Escape hint reads \(escapeHint(in: app)), expected Esc to dismiss")
        XCTAssertTrue(card("Bravo", under: "project-picker.featured", in: app).exists)

        pressKey(.escape, in: app)
        XCTAssertTrue(waitFor({ !self.element("project-picker.root", in: app).exists }, timeout: 5), "the second Escape did not dismiss the picker")
    }
}
