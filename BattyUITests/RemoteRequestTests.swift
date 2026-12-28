// RemoteRequestTests.swift

import XCTest

/// What a program in a remote terminal may do on this Mac, from its request to its answer. The
/// stand-in Paired Server plays Belfry's part. How a request ends is in
/// `RemoteProgramRequestDeliveryTests` (BattyKit).
nonisolated final class RemoteRequestTests: RemoteRequestUITestCase {

    // MARK: - A change

    @MainActor
    func testRenameChangesTheSessionWithoutAQuestion() throws {
        let app = try launchWithAskingTab(policy: [])
        defer { app.terminate() }
        let before = try XCTUnwrap(BattyCLI.topology()?.selectedSession)

        assertStatus("ok", of: try requests.waitForAnswer(to: requests.ask("session.rename", ["name": "Deploys"], requester: "deploy-bot")))
        XCTAssertTrue(BattyUITestHarness.sessionRow(named: "Deploys", in: app).waitForExistence(timeout: 10), "the Sidebar doesn't show the new name")
        XCTAssertEqual(BattyCLI.topology()?.session(before.id)?.name, "Deploys")
        XCTAssertFalse(isMarked(app), "a rename shows a bubble")
        XCTAssertFalse(paneNotice(in: app).exists, "a rename shows a notice")
        keepScreenshot("renamed")

        let picker = requestsPicker(in: app)
        choose("Never", in: picker, app: app)
        keepScreenshot("settings")
        for (verb, arguments) in [("session.rename", ["name": "Later"]), ("id", [:]), ("terminal.show", Self.show)] as [(String, [String: any Sendable])] {
            assertStatus("off", of: try requests.waitForAnswer(to: requests.ask(verb, arguments)))
        }
        XCTAssertFalse(isMarked(app), "a request is shown although the setting is Never")
        XCTAssertFalse(workerChip(in: app).exists, "a terminal opened although the setting is Never")
        XCTAssertEqual(BattyCLI.topology()?.session(before.id)?.name, "Deploys")
        choose("Allow", in: picker, app: app)
        try requests.settle()
    }

    @MainActor
    private func paneNotice(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'pane-notice.'")).firstMatch
    }

    // MARK: - Keys and typing

    /// Text typed as the request arrives, a Return in the question, and text typed after a click
    /// back into the terminal.
    @MainActor
    func testKeysAnswerNothingAndTypingReachesTheTerminal() throws {
        throw XCTSkip("Nothing asks this question since #1339 phase C; phase D removes it and this test.")
    }

    @MainActor
    private func keysAnswerNothing() throws {
        let app = try launchWithAskingTab()
        defer { app.terminate() }

        app.typeText("before-")
        let id = try requests.ask("terminal.show", Self.show)
        app.typeText("while-it-arrives-")
        waitForMark(in: app)
        app.typeText("with-the-mark-up")
        assertTyped("before-while-it-arrives-with-the-mark-up")

        clickTerminal(in: app)
        app.typeText("-after-a-click")
        assertTyped("with-the-mark-up-after-a-click")
        XCTAssertTrue(isMarked(app))

        clickBubble(in: app)
        app.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
        try requests.settle()
        XCTAssertTrue(allow(in: app).exists, "Return closed the question")
        XCTAssertNil(requests.answer(to: id), "Return answered the question")

        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        waitForNoQuestion(in: app)
        XCTAssertTrue(isMarked(app), "Escape took the request away")
        XCTAssertNil(requests.answer(to: id), "Escape answered the question")

        clickTerminal(in: app)
        app.typeText("closed-again")
        assertTyped("closed-again")

        // The other way to the question.
        reviewFromTheTabsMenu(in: app)
        decline(in: app).click()
        assertStatus("declined", of: try requests.waitForAnswer(to: id))
        waitForNoQuestion(in: app)
        waitForMark(false, in: app)
        XCTAssertFalse(workerChip(in: app).exists, "Don't Allow opened the terminal")
    }

    // MARK: - Another terminal

    private static let show: [String: any Sendable] = ["ids": [worker], "reason": "The build needs you"]

    @MainActor
    private func workerChip(in app: XCUIApplication) -> XCUIElement {
        BattyUITestHarness.tabChip(named: Self.worker, in: app)
    }

    @MainActor
    func testShowRequestOpensATabBesideWithoutFocus() throws {
        let app = try launchWithAskingTab()
        defer { app.terminate() }
        let before = try front()
        let pane = try XCTUnwrap(before.pane)
        let tabs = try XCTUnwrap(BattyCLI.topology()?.pane(pane)?.tabIDs)
        let index = try XCTUnwrap(tabs.firstIndex(of: try XCTUnwrap(before.tab)))

        let answer = try requests.waitForAnswer(to: requests.ask("terminal.show", Self.show, requester: "deploy-bot"))
        assertStatus("ok", of: answer)
        XCTAssertTrue(workerChip(in: app).waitForExistence(timeout: 10), "no Tab for the terminal")
        let after = try XCTUnwrap(BattyCLI.topology()?.pane(pane)?.tabIDs)
        XCTAssertEqual(after.count, tabs.count + 1)
        XCTAssertEqual(after.firstIndex { !tabs.contains($0) }, index + 1, "the new Tab isn't next to the asking one")
        XCTAssertGreaterThan(workerChip(in: app).frame.minX, askingChip(in: app).frame.minX)
        XCTAssertEqual(try front(), before, "the new Tab took the front")
        XCTAssertFalse(isMarked(app), "a shown terminal leaves a bubble")
        XCTAssertFalse(paneNotice(in: app).exists, "a shown terminal leaves a notice")
        keepScreenshot("shown")

        app.typeText("still-here")
        assertTyped("still-here")
        XCTAssertFalse(requests.typed(in: Self.worker).contains("still"), "typing went to the new Tab")
    }

    @MainActor
    func testShowRequestKeepsTypingInTheTerminal() throws {
        let app = try launchWithAskingTab()
        defer { app.terminate() }

        app.typeText("one-")
        let id = try requests.ask("terminal.show", Self.show)
        app.typeText("two-three-four-")
        assertStatus("ok", of: try requests.waitForAnswer(to: id))
        XCTAssertTrue(workerChip(in: app).waitForExistence(timeout: 10), "no Tab for the terminal")
        app.typeText("five")
        assertTyped("one-two-three-four-five")
        XCTAssertFalse(requests.typed(in: Self.worker).contains("four"), "typing went to the new Tab")
    }

    // MARK: - Settings

    /// Settings › Advanced › Remote Terminals, for this server, which nobody has changed yet.
    @MainActor
    private func requestsPicker(in app: XCUIApplication) -> XCUIElement {
        app.typeKey(",", modifierFlags: .command)
        let advanced = app.toolbars.buttons["Advanced"]
        XCTAssertTrue(advanced.waitForExistence(timeout: 10))
        advanced.click()
        let picker = element("settings.remoteTerminals.server.\(Self.pin.prefix(8)).requests", in: app)
        XCTAssertTrue(picker.waitForExistence(timeout: 10), "no Requests from programs in Settings")
        let pane = app.scrollViews.containing(NSPredicate(format: "identifier == %@", picker.identifier)).firstMatch
        for _ in 0..<60 where !pane.frame.insetBy(dx: 0, dy: 60).contains(picker.frame) {
            pane.scroll(byDeltaX: 0, deltaY: picker.frame.midY > pane.frame.midY ? -80 : 80)
        }
        XCTAssertEqual(picker.value as? String, "Allow")
        let explanation = app.staticTexts.matching(NSPredicate(format: "value CONTAINS %@", "They take control of a terminal from nobody")).firstMatch
        XCTAssertTrue(explanation.exists, "the setting doesn't say what programs may do")
        return picker
    }

    @MainActor
    private func choose(_ title: String, in picker: XCUIElement, app: XCUIApplication) {
        picker.click()
        let item = picker.menuItems[title]
        XCTAssertTrue(item.waitForExistence(timeout: 5), "no \(title) in the menu")
        item.click()
        XCTAssertTrue(waitFor({ picker.value as? String == title }, timeout: 5), "the setting reads \(String(describing: picker.value))")
    }
}
