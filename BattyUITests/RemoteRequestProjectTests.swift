// RemoteRequestProjectTests.swift

import XCTest

/// `batty project create --from-session` in a remote terminal: the question, then the Project
/// Editor filled in and in front, and nothing stored until the user saves there.
nonisolated final class RemoteRequestProjectTests: RemoteRequestUITestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        try skipWithoutRequests()
    }

    private static let project: [String: any Sendable] = [
        "from-session": true, "name": "Remote Site", "color": "teal", "remote": server, "remote-root": "/srv/uitest", "opens-on": "remote",
    ]

    /// Asks, clicks **Review…** and waits for the editor.
    @MainActor
    private func askAndReview(in app: XCUIApplication) throws -> String {
        let id = try requests.ask("project.create", Self.project)
        waitForMark(in: app)
        clickBubble(in: app)
        assertQuestion(shows: [
            "A program on UITest Server wants to save this Session as a Project", "Name: Remote Site",
            "Nothing is saved until you click Save in the Project Editor.",
        ], in: app)
        let texts = questionTexts(in: app)
        XCTAssertTrue(texts.contains { $0.hasPrefix("Color: ") && $0.lowercased().hasSuffix("teal") }, "no color row: \(texts)")
        XCTAssertTrue(texts.contains { $0.hasSuffix(": /srv/uitest") }, "no folder row: \(texts)")
        XCTAssertEqual(allow(in: app).label, "Review\u{2026}")
        XCTAssertFalse(editorWindow(in: app).exists, "the editor opened before a click")
        keepScreenshot("project")

        allow(in: app).click()
        let name = element("project-editor.name", in: app)
        XCTAssertTrue(name.waitForExistence(timeout: 10), "Review… didn't open the Project Editor")
        XCTAssertTrue(waitFor({ name.value as? String == "Remote Site" }, timeout: 5), "the editor holds \(String(describing: name.value))")
        waitForNoQuestion(in: app)
        // Keys tell which window has them, whatever is drawn on top.
        replaceText(in: "project-editor.name", with: "Remote Site 2", app: app)
        replaceText(in: "project-editor.name", with: "Remote Site", app: app)
        XCTAssertFalse(requests.typed().contains("Remote"), "typing in the editor reached the terminal")
        // The question's popover belonged to the other window, which could have come back in front.
        XCTAssertEqual(app.windows.element(boundBy: 0).identifier, "project-editor", "the Project Editor isn't in front")
        keepScreenshot("editor")
        XCTAssertNil(requests.answer(to: id), "answered before the user saved")
        XCTAssertEqual(ProjectFixture.names(in: storeFile), [], "stored before the user saved")
        return id
    }

    @MainActor
    func testReviewOpensTheFilledInEditorAndSaveAnswers() throws {
        let app = try launchWithAskingTab()
        defer { app.terminate() }
        let id = try askAndReview(in: app)

        click("project-editor.save", in: app)
        let answer = try requests.waitForAnswer(to: id)
        assertStatus("ok", of: answer)
        let result = try XCTUnwrap(answer["result"] as? [String: Any], "\(answer)")
        XCTAssertEqual(result["created"] as? Bool, true, "\(result)")
        XCTAssertEqual(result["name"] as? String, "Remote Site", "\(result)")
        XCTAssertEqual(result["color"] as? String, "teal", "\(result)")
        XCTAssertEqual(result["remote"] as? String, Self.server, "\(result)")

        let stored = try XCTUnwrap(ProjectFixture.read(storeFile)?.first)
        XCTAssertEqual(stored["name"] as? String, "Remote Site")
        XCTAssertEqual((stored["remote"] as? [String: Any])?["rootPath"] as? String, "/srv/uitest", "\(stored)")
        waitForMark(false, in: app)
    }

    @MainActor
    func testClosingTheEditorDeclinesAndSavesNothing() throws {
        let app = try launchWithAskingTab()
        defer { app.terminate() }
        let id = try askAndReview(in: app)

        editorWindow(in: app).buttons[XCUIIdentifierCloseWindow].click()
        let discard = editorWindow(in: app).sheets.firstMatch.buttons["Discard Changes"]
        if discard.waitForExistence(timeout: 5) { discard.click() }
        assertStatus("declined", of: try requests.waitForAnswer(to: id))
        XCTAssertFalse(editorWindow(in: app).exists)
        XCTAssertEqual(ProjectFixture.names(in: storeFile), [])
        waitForMark(false, in: app)
    }
}
