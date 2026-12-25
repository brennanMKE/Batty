// RemoteRequestTests.swift

import XCTest

/// What a program in a remote terminal may ask of this Mac, from its request to its answer, with
/// the clicks a person makes. The stand-in Paired Server plays Belfry's part.
nonisolated final class RemoteRequestTests: RemoteRequestUITestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        try skipWithoutRequests()
    }


    // MARK: - A change

    @MainActor
    func testAllowedRenameChangesTheSessionAndAnswers() throws {
        let app = try launchWithAskingTab()
        defer { app.terminate() }
        let before = try XCTUnwrap(BattyCLI.topology()?.selectedSession)

        let id = try requests.ask("session.rename", ["name": "Deploys"], requester: "deploy-bot")
        waitForMark(in: app)
        XCTAssertFalse(allow(in: app).exists, "the question opened by itself")
        let notice = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'pane-notice.'")).firstMatch
        XCTAssertTrue(notice.waitForExistence(timeout: 5), "nothing in the Pane says that a program asks")
        XCTAssertEqual(BattyUITestHarness.text(of: notice), "A program on UITest Server is asking. Click the bubble on the Tab.")
        keepScreenshot("mark")

        clickBubble(in: app)
        assertQuestion(shows: [
            "A program on UITest Server wants to change this Session", "Change this for UITest Server in Settings \u{2192} Remote Terminals.",
        ], in: app)
        let texts = questionTexts(in: app)
        XCTAssertTrue(texts.contains { $0.hasPrefix("Name: \(before.name)") && $0.hasSuffix("changes to Deploys") }, "no row with both names: \(texts)")
        XCTAssertTrue(texts.contains { $0.contains("deploy-bot") }, "the question doesn't say who the program says it is: \(texts)")
        XCTAssertEqual(decline(in: app).label, "Don't Allow")
        XCTAssertEqual(allow(in: app).label, "Allow")
        XCTAssertNil(requests.answer(to: id), "answered before a click")
        keepScreenshot("rename")

        allow(in: app).click()
        assertStatus("ok", of: try requests.waitForAnswer(to: id))
        XCTAssertTrue(BattyUITestHarness.sessionRow(named: "Deploys", in: app).waitForExistence(timeout: 10), "the Sidebar doesn't show the new name")
        XCTAssertEqual(BattyCLI.topology()?.session(before.id)?.name, "Deploys")
        waitForNoQuestion(in: app)
        waitForMark(false, in: app)
    }

    @MainActor
    func testDeclinedRenameChangesNothing() throws {
        let app = try launchWithAskingTab()
        defer { app.terminate() }
        let before = try XCTUnwrap(BattyCLI.topology()?.selectedSession)

        let id = try requests.ask("session.rename", ["name": "Deploys"])
        waitForMark(in: app)
        reviewFromTheTabsMenu(in: app)
        decline(in: app).click()
        assertStatus("declined", of: try requests.waitForAnswer(to: id))
        waitForNoQuestion(in: app)
        waitForMark(false, in: app)
        XCTAssertEqual(BattyCLI.topology()?.session(before.id)?.name, before.name)
    }

    // MARK: - Keys and typing

    /// Text typed as the request arrives, a Return in the question, and text typed after a click
    /// back into the terminal.
    @MainActor
    func testKeysAnswerNothingAndTypingReachesTheTerminal() throws {
        let app = try launchWithAskingTab()
        defer { app.terminate() }

        app.typeText("before-")
        let id = try requests.ask("session.rename", ["name": "Deploys"])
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

        clickBubble(in: app)
        decline(in: app).click()
        assertStatus("declined", of: try requests.waitForAnswer(to: id))
    }

    // MARK: - Belfry's part

    @MainActor
    func testRequestShowsNothingBeforeProceed() throws {
        let app = try launchWithAskingTab()
        defer { app.terminate() }

        let id = try requests.ask("session.rename", ["name": "Deploys"], hold: true)
        XCTAssertTrue(waitFor({ self.requests.has(id, "received") }, timeout: 10), "Batty didn't take the request")
        try requests.settle()
        XCTAssertFalse(isMarked(app), "Batty asks before Belfry said to go on")

        try requests.proceed(id)
        waitForMark(in: app)
        clickBubble(in: app)
        allow(in: app).click()
        assertStatus("ok", of: try requests.waitForAnswer(to: id))
    }

    /// Belfry gives up after two minutes at most (#1256). Here it says so at once.
    @MainActor
    func testTimedOutRequestKeepsItsQuestion() throws {
        let app = try launchWithAskingTab()
        defer { app.terminate() }

        let id = try requests.ask("session.rename", ["name": "Deploys"])
        waitForMark(in: app)
        clickBubble(in: app)
        try requests.cancel(id, reason: "timedOut")
        try requests.settle()
        XCTAssertTrue(allow(in: app).exists, "the question went away when Belfry gave up")
        XCTAssertTrue(isMarked(app))

        allow(in: app).click()
        XCTAssertTrue(BattyUITestHarness.sessionRow(named: "Deploys", in: app).waitForExistence(timeout: 10), "a late Allow did nothing")
        try requests.settle()
        XCTAssertNil(requests.answer(to: id), "a request that Belfry gave up got an answer")
    }

    @MainActor
    func testWithdrawnRequestTakesItsQuestionAway() throws {
        let app = try launchWithAskingTab()
        defer { app.terminate() }

        let id = try requests.ask("session.rename", ["name": "Deploys"])
        waitForMark(in: app)
        clickBubble(in: app)
        try requests.cancel(id, reason: "callerGone")
        waitForNoQuestion(in: app)
        waitForMark(false, in: app)
        XCTAssertFalse(BattyUITestHarness.sessionRow(named: "Deploys", in: app).exists)
    }

    @MainActor
    func testLostConnectionTakesTheQuestionAway() throws {
        let app = try launchWithAskingTab()
        defer { app.terminate() }

        let id = try requests.ask("session.rename", ["name": "Deploys"])
        waitForMark(in: app)
        clickBubble(in: app)
        try requests.dropConnection()
        waitForNoQuestion(in: app)
        waitForMark(false, in: app)

        // Sent once the Tab has reconnected by itself.
        try requests.settle()
        XCTAssertFalse(isMarked(app), "the old question came back")
        XCTAssertNil(requests.answer(to: id))
    }

    // MARK: - Another terminal

    private static let show: [String: any Sendable] = ["id": worker, "reason": "The build needs you"]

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

        let id = try requests.ask("terminal.show", Self.show)
        waitForMark(in: app)
        XCTAssertEqual(try front(), before, "a request changed what is in front")
        clickBubble(in: app)
        assertQuestion(shows: [
            "A program on UITest Server wants to show another terminal", "Terminal: \(Self.worker)", "Says it runs: claude --resume",
            "Folder: /srv/uitest", "Opens: In a new Tab beside this one", "You can: Type in it", "The program says: The build needs you",
        ], in: app)
        let texts = questionTexts(in: app)
        XCTAssertTrue(texts.contains { $0.hasPrefix("Started: ") && $0.hasSuffix(", from this terminal") }, "no row says where it came from: \(texts)")
        XCTAssertFalse(workerChip(in: app).exists, "the Tab opened before a click")
        keepScreenshot("show")

        allow(in: app).click()
        let answer = try requests.waitForAnswer(to: id)
        assertStatus("ok", of: answer)
        XCTAssertTrue(workerChip(in: app).waitForExistence(timeout: 10), "no Tab for the terminal")
        let after = try XCTUnwrap(BattyCLI.topology()?.pane(pane)?.tabIDs)
        XCTAssertEqual(after.count, tabs.count + 1)
        XCTAssertEqual(after.firstIndex { !tabs.contains($0) }, index + 1, "the new Tab isn't next to the asking one")
        XCTAssertGreaterThan(workerChip(in: app).frame.minX, askingChip(in: app).frame.minX)
        XCTAssertEqual(try front(), before, "the new Tab took the front")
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
        app.typeText("two-")
        waitForMark(in: app)
        app.typeText("three-")
        clickBubble(in: app)
        allow(in: app).click()
        waitForNoQuestion(in: app)
        app.typeText("four-")
        assertStatus("ok", of: try requests.waitForAnswer(to: id))
        XCTAssertTrue(workerChip(in: app).waitForExistence(timeout: 10), "no Tab for the terminal")
        app.typeText("five")
        assertTyped("one-two-three-four-five")
        XCTAssertFalse(requests.typed(in: Self.worker).contains("four"), "typing went to the new Tab")
    }

    @MainActor
    func testDeclinedShowRequestOpensNothing() throws {
        let app = try launchWithAskingTab()
        defer { app.terminate() }
        let before = try front()
        let tabs = try XCTUnwrap(BattyCLI.topology()?.pane(try XCTUnwrap(before.pane))?.tabIDs)

        let id = try requests.ask("terminal.show", Self.show)
        waitForMark(in: app)
        clickBubble(in: app)
        decline(in: app).click()
        assertStatus("declined", of: try requests.waitForAnswer(to: id))

        // The same question again is declined without the user.
        assertStatus("declined", of: try requests.waitForAnswer(to: requests.ask("terminal.show", Self.show)))
        XCTAssertFalse(isMarked(app), "a declined question was asked again")
        XCTAssertFalse(workerChip(in: app).exists)
        XCTAssertEqual(BattyCLI.topology()?.pane(try XCTUnwrap(before.pane))?.tabIDs, tabs)
        XCTAssertEqual(try front(), before)
    }

    @MainActor
    func testShowRequestInAnotherSessionRingsOnceAndSelectsNothing() throws {
        let app = try launchWithAskingTab()
        defer { app.terminate() }
        let asking = try front()
        let (local, _) = try BattyCLI.newSession(at: try makeDirectory("local"))
        XCTAssertNotNil(BattyCLI.waitForTopology { $0.selectedSessionID == local.id }, "the local Session isn't in front")
        let before = try front()

        let id = try requests.ask("terminal.show", Self.show)
        XCTAssertTrue(waitFor({ self.requests.has(id, "received") }, timeout: 10))
        BattyScreen.openBellFeed(in: app)
        XCTAssertTrue(waitFor({ BattyScreen.bellEntryIDs(in: app).count == 1 }, timeout: 10), "the question doesn't ring")
        let entry = try XCTUnwrap(BattyScreen.bellEntryIDs(in: app).first)
        let row = element("bell-feed-message.\(entry)", in: app)
        XCTAssertEqual(BattyUITestHarness.text(of: row), "A program on UITest Server asks to show another terminal")
        try requests.settle()
        XCTAssertEqual(BattyScreen.bellEntryIDs(in: app), [entry], "one question rings more than once")
        XCTAssertEqual(try front(), before, "a request brought its Session to the front")
        keepScreenshot("bell")

        row.click()
        XCTAssertNotNil(BattyCLI.waitForTopology { $0.selectedSessionID == asking.session }, "the row doesn't lead to the asking Tab")
        waitForMark(in: app)
        clickBubble(in: app)
        allow(in: app).click()
        assertStatus("ok", of: try requests.waitForAnswer(to: id))
        XCTAssertEqual(try front(), asking, "the new Tab took the front")
    }

    // MARK: - Settings

    @MainActor
    func testNeverInSettingsAnswersOffAndShowsNothing() throws {
        let app = try launchWithAskingTab()
        defer { app.terminate() }
        let waiting = try requests.ask("session.rename", ["name": "Deploys"])
        waitForMark(in: app)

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
        XCTAssertEqual(picker.value as? String, "Ask First")
        let explanation = app.staticTexts.matching(NSPredicate(format: "value CONTAINS %@", "or show another terminal of this server")).firstMatch
        XCTAssertTrue(explanation.exists, "the setting doesn't say that programs can ask to show a terminal")
        choose("Never", in: picker, app: app)
        keepScreenshot("settings")

        assertStatus("off", of: try requests.waitForAnswer(to: waiting))
        assertStatus("off", of: try requests.waitForAnswer(to: requests.ask("session.rename", ["name": "Deploys"])))
        assertStatus("off", of: try requests.waitForAnswer(to: requests.ask("id")))
        // The setting outlives the launch.
        choose("Ask First", in: picker, app: app)
        app.typeKey("w", modifierFlags: .command)
        XCTAssertFalse(isMarked(app))
        XCTAssertFalse(BattyUITestHarness.sessionRow(named: "Deploys", in: app).exists)

        try requests.ask("session.rename", ["name": "Deploys"])
        waitForMark(in: app)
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
