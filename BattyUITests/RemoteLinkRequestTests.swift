// RemoteLinkRequestTests.swift

import XCTest

/// A link that a program in a remote terminal wants opened, with the server set to Ask First. The
/// question opens by itself, often while the user types, so no key may open the link.
nonisolated final class RemoteLinkRequestTests: RemoteRequestUITestCase {
    private static let link = "http://uitest.invalid/page"

    @MainActor
    private func launch() throws -> XCUIApplication {
        try launchWithAskingTab(extraArguments: [
            "-co.sstools.Batty.remoteTerminals.requestPolicyByServer", "{ \"\(Self.pin)\" = { openLink = ask; }; }",
        ])
    }

    /// The answer's word, once there is one.
    private func answer(to id: String) -> String? {
        ["opened", "declined", "unsupported"].first { requests.has(id, $0) }
    }

    @MainActor
    func testNoKeyOpensAnAskFirstLink() throws {
        let app = try launch()
        defer { app.terminate() }
        let (enter, space, tab) = (XCUIKeyboardKey.return.rawValue, XCUIKeyboardKey.space.rawValue, XCUIKeyboardKey.tab.rawValue)

        for keys in [[enter], [space], [tab, space], []] {
            let id = try requests.askToOpen(Self.link)
            XCTAssertTrue(openLink(in: app).waitForExistence(timeout: 5), "no question about the link")
            for key in keys { app.typeKey(key, modifierFlags: []) }
            if openLink(in: app).exists { app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: []) }
            // Not a wait for the answer: the question also declines by itself after 8 s.
            try requests.settle()
            waitFor({ self.answer(to: id) != nil }, timeout: 2)
            XCTAssertEqual(answer(to: id), "declined", "the keys \(keys.map(\.debugDescription)) and Escape")
            XCTAssertTrue(waitFor({ !self.openLink(in: app).exists }, timeout: 5))
        }
        XCTAssertEqual(app.state, .runningForeground)
    }

    @MainActor
    func testOpenAnswersOpened() throws {
        let app = try launch()
        defer { app.terminate() }

        let id = try requests.askToOpen(Self.link)
        XCTAssertTrue(openLink(in: app).waitForExistence(timeout: 5), "no question about the link")
        XCTAssertTrue(questionTexts(in: app).contains { $0.contains("uitest.invalid") }, "the question doesn't show the link: \(questionTexts(in: app))")
        keepScreenshot("link")
        openLink(in: app).click()
        XCTAssertTrue(waitFor({ self.answer(to: id) != nil }, timeout: 15), "no answer")
        XCTAssertEqual(answer(to: id), "opened")
    }

    /// The server offers to pass requests on. A Batty that takes none has no setting for them, and
    /// the links' setting beside it stays.
    @MainActor
    func testWithoutRequestsSettingsOffersOnlyLinks() throws {
        try XCTSkipIf(Self.battyTakesRequests, "this version of Batty takes requests from programs")
        let app = try launch()
        defer { app.terminate() }
        let id = try requests.ask("session.rename", ["name": "Deploys"])
        try requests.settle()
        XCTAssertNil(requests.answer(to: id))
        XCTAssertFalse(isMarked(app), "the Tab says that a program asks")

        app.typeKey(",", modifierFlags: .command)
        let advanced = app.toolbars.buttons["Advanced"]
        XCTAssertTrue(advanced.waitForExistence(timeout: 10))
        advanced.click()
        let server = "settings.remoteTerminals.server.\(Self.pin.prefix(8))"
        XCTAssertTrue(element("\(server).links", in: app).waitForExistence(timeout: 10), "no setting for links")
        XCTAssertFalse(element("\(server).requests", in: app).exists, "Settings offers Requests from programs")
    }
}
