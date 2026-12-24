// CLIBackgroundSessionTests.swift

import XCTest

/// CLI verbs aimed at a Session that is not selected (#0447): the focus
/// verbs switch the selected Session and bring the window forward, and
/// `notify` takes the unseen path. Same relay and explicit-id rules as
/// `CLIRemoteControlTests`.
nonisolated final class CLIBackgroundSessionTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        continueAfterFailure = false
        BattyUITestHarness.sweepSentinels()
        scratch = try BattyCLI.makeScratchDirectory()
    }

    override func tearDownWithError() throws {
        BattyUITestHarness.sweepSentinels()
    }

    private func makeDirectory(_ name: String) throws -> URL {
        let url = scratch.appending(path: name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @MainActor
    private func focusSession(_ id: UUID) throws {
        BattyCLI.runExpectingSuccess(["session", "focus", id.uuidString])
        _ = try XCTUnwrap(BattyCLI.waitForTopology { $0.selectedSessionID == id }, "session focus \(id) did not select it")
    }

    @MainActor
    private func rowValue(_ name: String, in app: XCUIApplication) -> String? {
        let row = BattyUITestHarness.sessionRow(named: name, in: app)
        guard row.exists else { return nil }
        return (try? row.snapshot())?.value as? String
    }

    @MainActor
    private func attachTree(_ name: String, _ app: XCUIApplication) {
        let attachment = XCTAttachment(string: app.debugDescription)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// The text a Text exposes: its label, else its value.
    @MainActor
    private func text(of element: XCUIElement) -> String {
        if !element.label.isEmpty { return element.label }
        if let value = element.value as? String, !value.isEmpty { return value }
        return element.title
    }

    // MARK: - A.1 pane focus / tab focus across Sessions

    @MainActor
    func testPaneFocusAimedAtABackgroundSessionSwitchesTheSession() throws {
        let (app, _, initial) = try BattyCLI.launchConnected(from: Self.self)
        defer { app.terminate() }

        let first = try XCTUnwrap(initial.selectedSession)
        let (second, secondPane) = try BattyCLI.newSession(at: try makeDirectory("pane-focus-project"))
        let split = try XCTUnwrap(
            BattyCLI.runExpectingSuccess(["pane", "split", "-h", "--pane", secondPane.uuidString]).ids.last
        )
        _ = try XCTUnwrap(BattyCLI.waitForTopology { $0.session(second.id)?.pane(split) != nil })
        try focusSession(first.id)
        XCTAssertTrue(waitFor({ self.rowValue(first.name, in: app) == "selected" && self.rowValue(second.name, in: app) == "unselected" }, timeout: 10))

        BattyCLI.runExpectingSuccess(["pane", "focus", split.uuidString])
        let topology = try XCTUnwrap(BattyCLI.waitForTopology { $0.selectedSessionID == second.id }, "pane focus did not switch the selected Session")
        XCTAssertEqual(topology.session(second.id)?.focusedPaneID, split)
        XCTAssertTrue(
            waitFor({ self.rowValue(second.name, in: app) == "selected" && self.rowValue(first.name, in: app) == "unselected" }, timeout: 10),
            "the Sidebar selection did not follow pane focus"
        )
        XCTAssertTrue(
            waitFor({ BattyScreen.terminalPane(split, in: app).label == "focused" && BattyScreen.terminalPane(secondPane, in: app).label == "unfocused" }, timeout: 10),
            "the focused marker did not move to the targeted Pane"
        )
        BattyScreen.expectMatches(topology, in: app)
    }

    @MainActor
    func testTabFocusAimedAtABackgroundSessionSwitchesTheSession() throws {
        let (app, _, initial) = try BattyCLI.launchConnected(from: Self.self)
        defer { app.terminate() }

        let first = try XCTUnwrap(initial.selectedSession)
        let (second, secondPane) = try BattyCLI.newSession(at: try makeDirectory("tab-focus-project"))
        BattyCLI.runExpectingSuccess(["pane", "focus", secondPane.uuidString])
        _ = try XCTUnwrap(BattyCLI.waitForTopology { $0.selectedSessionID == second.id && $0.session(second.id)?.focusedPaneID == secondPane })
        let originalTab = try XCTUnwrap(second.pane(secondPane)?.activeTabID)

        app.typeKey("t", modifierFlags: [.command])
        let twoTabs = try XCTUnwrap(BattyCLI.waitForTopology { $0.pane(secondPane)?.tabIDs.count == 2 }, "Cmd-T did not add a Tab to the new Session")
        XCTAssertNotEqual(twoTabs.pane(secondPane)?.activeTabID, originalTab, "the new Tab should be active, so tab focus has something to change")

        try focusSession(first.id)
        BattyCLI.runExpectingSuccess(["tab", "focus", originalTab.uuidString])
        let topology = try XCTUnwrap(
            BattyCLI.waitForTopology { $0.selectedSessionID == second.id && $0.pane(secondPane)?.activeTabID == originalTab },
            "tab focus did not switch the Session and the active Tab"
        )
        XCTAssertEqual(topology.session(second.id)?.focusedPaneID, secondPane)
        XCTAssertTrue(
            waitFor({ self.rowValue(second.name, in: app) == "selected" && self.rowValue(first.name, in: app) == "unselected" }, timeout: 10),
            "the Sidebar selection did not follow tab focus"
        )
        BattyScreen.expectMatches(topology, in: app)
    }

    // MARK: - A.10 focus brings the window forward

    @MainActor
    func testFocusVerbsRestoreAMiniaturizedWindow() throws {
        let (app, _, initial) = try BattyCLI.launchConnected(from: Self.self)
        defer { app.terminate() }

        let session = try XCTUnwrap(initial.selectedSession)
        let window = app.windows.firstMatch
        func isOnScreen() -> Bool { window.exists && window.isHittable }
        XCTAssertTrue(waitFor({ isOnScreen() }, timeout: 10), "the window should start on screen")

        let target = session.focusedPaneID
        let verbs: [[String]] = [
            ["pane", "focus", target.uuidString],
            ["tab", "focus", try XCTUnwrap(session.pane(target)?.activeTabID).uuidString],
            ["session", "focus", session.id.uuidString],
        ]
        for arguments in verbs {
            window.buttons[XCUIIdentifierMinimizeWindow].click()
            XCTAssertTrue(waitFor({ !isOnScreen() }, timeout: 10), "the window did not miniaturize before batty \(arguments.joined(separator: " "))")

            BattyCLI.runExpectingSuccess(arguments)
            XCTAssertTrue(waitFor({ isOnScreen() }, timeout: 10), "batty \(arguments.joined(separator: " ")) did not bring the miniaturized window back")
            XCTAssertEqual(app.state, .runningForeground, "batty \(arguments.joined(separator: " ")) did not activate Batty")
        }
    }

    // MARK: - A.2 / A.7 notify aimed at a background Session

    @MainActor
    func testNotifyToABackgroundSessionIsUnseenAndCollapses() throws {
        let (app, _, initial) = try BattyCLI.launchConnected(from: Self.self)
        defer { app.terminate() }

        let first = try XCTUnwrap(initial.selectedSession)
        let (second, secondPane) = try BattyCLI.newSession(at: try makeDirectory("notify-background-project"))
        let secondTab = try XCTUnwrap(second.pane(secondPane)?.activeTabID)
        try focusSession(first.id)
        BattyScreen.openBellFeed(in: app)
        XCTAssertTrue(BattyScreen.bellEntryIDs(in: app).isEmpty)

        // The Sidebar row's accessibility value carries "N unseen" while the
        // Session has unseen bell events, among the row's other states, so the
        // exact surrounding text varies.
        func badgeCount(_ session: CLITopology.Session) -> String? {
            guard let value = rowValue(session.name, in: app),
                  let range = value.range(of: #"\d+(?= unseen)"#, options: .regularExpression)
            else { return nil }
            return String(value[range])
        }

        BattyCLI.runExpectingSuccess(["notify", "--title", "bg title", "--body", "bg body", "--tab", secondTab.uuidString])
        XCTAssertTrue(waitFor({ BattyScreen.bellEntryIDs(in: app).count == 1 }, timeout: 10), "notify to a background Session added no entry")
        let badgeShown = waitFor({ badgeCount(second) == "1" }, timeout: 10)
        if !badgeShown { attachTree("tree without unseen badge", app) }
        XCTAssertTrue(badgeShown, "the background Session's Sidebar row shows no unseen badge: \(String(describing: badgeCount(second)))")
        XCTAssertNil(badgeCount(first), "the selected Session must not be marked unseen")
        BattyScreen.expectMatches(try XCTUnwrap(BattyCLI.topology()), in: app)

        // The entry carries the notification's text and is attributed to the
        // targeted Session and Pane, not the selected one.
        let entryID = try XCTUnwrap(BattyScreen.bellEntryIDs(in: app).first)
        let message = BattyScreen.element("bell-feed-message.\(entryID)", in: app)
        XCTAssertTrue(message.waitForExistence(timeout: 10), "the entry shows no message")
        if text(of: message) != "bg title — bg body" { attachTree("tree with unexpected message", app) }
        XCTAssertEqual(text(of: message), "bg title — bg body")
        let path = BattyScreen.element("bell-feed-path.\(entryID)", in: app)
        XCTAssertTrue(path.waitForExistence(timeout: 10), "the entry shows no path")
        XCTAssertTrue(text(of: path).contains(second.name) && text(of: path).contains("Pane 1"), "the entry is attributed to \(text(of: path)), expected Session \(second.name)")

        // An identical notification to the same unseen Tab collapses into the
        // existing entry but still counts toward the unseen badge.
        BattyCLI.runExpectingSuccess(["notify", "--title", "bg title", "--body", "bg body", "--tab", secondTab.uuidString])
        XCTAssertTrue(waitFor({ badgeCount(second) == "2" }, timeout: 10), "a collapsed notification did not raise the unseen count: \(String(describing: badgeCount(second)))")
        XCTAssertEqual(BattyScreen.bellEntryIDs(in: app).count, 1, "an identical notification must collapse into one entry")

        // A different message is a new entry; --sound is accepted and posts
        // the same entry (its audible effect is not observable on screen).
        BattyCLI.runExpectingSuccess(["notify", "--title", "other title", "--sound", "--tab", secondTab.uuidString])
        XCTAssertTrue(waitFor({ BattyScreen.bellEntryIDs(in: app).count == 2 }, timeout: 10), "a different message did not add an entry")
        XCTAssertTrue(waitFor({ badgeCount(second) == "3" }, timeout: 10))
    }

    /// A hidden Pane has no view, so its Tab's bells can't wait for one (#1151).
    @MainActor
    func testBellFromATabInAHiddenPaneReachesTheBellFeed() throws {
        let (app, _, initial) = try BattyCLI.launchConnected(from: Self.self)
        defer { app.terminate() }

        let first = try XCTUnwrap(initial.selectedSession)
        let pane = try XCTUnwrap(BattyCLI.runExpectingSuccess(["pane", "split", "--pane", first.focusedPaneID.uuidString]).ids.last)
        BattyCLI.runExpectingSuccess(["pane", "hide", "--pane", pane.uuidString])
        BattyScreen.openBellFeed(in: app)
        XCTAssertTrue(BattyScreen.bellEntryIDs(in: app).isEmpty)

        let script = try BattyCLI.makeScript(in: scratch, named: "hidden-bell.sh", body: #"printf '\007'"#)
        BattyCLI.runExpectingSuccess(["tab", "new", "--pane", pane.uuidString, "-c", script])
        XCTAssertTrue(waitFor({ BattyScreen.bellEntryIDs(in: app).count == 1 }, timeout: Self.commandStartBound), "the bell of a Tab in a hidden Pane added no entry")
    }

    // MARK: - A.8 notify without --tab

    // With no --tab, notify files on the focused terminal Tab, else on the
    // most recently focused visible terminal Pane's Tab (#0744).

    @MainActor
    func testNotifyWithoutTabTargetsTheFocusedOrLastTerminalPane() throws {
        let (app, _, initial) = try BattyCLI.launchConnected(from: Self.self)
        defer { app.terminate() }

        let session = try XCTUnwrap(initial.selectedSession)
        let secondPane = try XCTUnwrap(
            BattyCLI.runExpectingSuccess(["pane", "split", "-h", "--pane", session.focusedPaneID.uuidString]).ids.last
        )
        BattyCLI.runExpectingSuccess(["pane", "focus", secondPane.uuidString])
        _ = try XCTUnwrap(BattyCLI.waitForTopology { $0.session(session.id)?.focusedPaneID == secondPane })

        // The fallback is the focused Tab, so while Batty is frontmost the
        // user is looking at it and no entry is added. In the background the
        // banner is posted and the entry kept.
        BattyCLI.runExpectingSuccess(["notify", "--title", "while active"])
        let finder = XCUIApplication(bundleIdentifier: "com.apple.finder")
        finder.activate()
        XCTAssertTrue(finder.wait(for: .runningForeground, timeout: 10), "Finder did not come to the front")
        BattyCLI.runExpectingSuccess(["notify", "--title", "fallback title"])
        app.activate()
        BattyScreen.openBellFeed(in: app)

        XCTAssertTrue(waitFor({ BattyScreen.bellEntryIDs(in: app).count >= 1 }, timeout: 10), "notify with no --tab in the background added no entry")
        XCTAssertEqual(BattyScreen.bellEntryIDs(in: app).count, 1, "the notify while Batty was active must not add an entry")
        let entryID = try XCTUnwrap(BattyScreen.bellEntryIDs(in: app).first)
        let message = BattyScreen.element("bell-feed-message.\(entryID)", in: app)
        XCTAssertTrue(message.waitForExistence(timeout: 10), "the entry shows no message")
        if text(of: message) != "fallback title" { attachTree("tree with unexpected message", app) }
        XCTAssertEqual(text(of: message), "fallback title")
        let path = BattyScreen.element("bell-feed-path.\(entryID)", in: app)
        XCTAssertTrue(path.waitForExistence(timeout: 10))
        XCTAssertTrue(text(of: path).contains("Pane 2"), "the fallback must use the focused Pane (the second), saw \(text(of: path))")

        // With a non-terminal Pane focused, the fallback is the most recently
        // focused visible terminal Pane (#0744), never the view's placeholder
        // Tab (#0332). That Tab is not the focused one, so the entry is unseen
        // and kept even though Batty is frontmost.
        let view = try XCTUnwrap(
            BattyCLI.runExpectingSuccess(["pane", "split", "--view", "system-metrics", "--pane", secondPane.uuidString]).ids.last
        )
        BattyCLI.runExpectingSuccess(["pane", "focus", view.uuidString])
        let focusedView = try XCTUnwrap(BattyCLI.waitForTopology { $0.session(session.id)?.focusedPaneID == view })
        let secondTab = try XCTUnwrap(focusedView.pane(secondPane)?.activeTabID)
        let placeholder = try XCTUnwrap(focusedView.pane(view)?.activeTabID)
        let reply = BattyCLI.run(["notify", "--title", "status view focused", "--json"])
        XCTAssertEqual(reply.status, 0, "notify with no --tab and a status view focused must fall back to a terminal Tab: \(reply.summary)")
        XCTAssertTrue(reply.output.contains("\"result\" : \"recorded\""), reply.summary)
        XCTAssertTrue(reply.output.contains("\"paneID\" : \"\(secondPane.uuidString)\""), reply.summary)
        XCTAssertTrue(reply.output.contains("\"tabID\" : \"\(secondTab.uuidString)\""), reply.summary)
        XCTAssertFalse(reply.output.contains(placeholder.uuidString), "notify must never target a placeholder Tab: \(reply.summary)")
        let bellID = try XCTUnwrap(jsonString("bellID", in: reply.output), reply.summary)

        let fallbackPath = BattyScreen.element("bell-feed-path.\(bellID)", in: app)
        XCTAssertTrue(fallbackPath.waitForExistence(timeout: 10), "the fallback entry is not in the Bell Feed")
        XCTAssertTrue(text(of: fallbackPath).contains("Pane 2"), "the fallback must be the most recently focused terminal Pane, saw \(text(of: fallbackPath))")
        let fallbackMessage = BattyScreen.element("bell-feed-message.\(bellID)", in: app)
        XCTAssertTrue(fallbackMessage.waitForExistence(timeout: 10))
        XCTAssertEqual(text(of: fallbackMessage), "status view focused")
        XCTAssertEqual(BattyScreen.bellEntryIDs(in: app).count, 2)
    }

    /// The value of `"key" : "value"` in pretty-printed `--json` output.
    private func jsonString(_ key: String, in output: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: "\"\(key)\" : \"([^\"]+)\"") else { return nil }
        let range = NSRange(output.startIndex..., in: output)
        guard let match = regex.firstMatch(in: output, range: range), let value = Range(match.range(at: 1), in: output) else { return nil }
        return String(output[value])
    }

    // MARK: - #0736 a --command starts without its Pane being on screen

    /// The start bound a `--command` must meet whether or not its Pane,
    /// Session or window is on screen.
    private static let commandStartBound: TimeInterval = 5

    @MainActor
    private func sentinelScript(_ name: String) throws -> (sentinel: String, script: String) {
        let sentinel = BattyUITestHarness.sentinelPath(named: name)
        let script = try BattyCLI.makeScript(in: scratch, named: "\(name).sh", body: "touch \(BattyCLI.shellQuoted(sentinel))")
        return (sentinel, script)
    }

    @MainActor
    func testSplitCommandIntoABackgroundSessionStartsWithoutSelectingIt() throws {
        let (app, _, initial) = try BattyCLI.launchConnected(from: Self.self)
        defer { app.terminate() }

        let first = try XCTUnwrap(initial.selectedSession)
        let (_, backgroundPane) = try BattyCLI.newSession(at: try makeDirectory("split-command-background"))
        try focusSession(first.id)

        let (sentinel, script) = try sentinelScript("background-split-command")
        BattyCLI.runExpectingSuccess(["pane", "split", "--pane", backgroundPane.uuidString, "-c", script])
        XCTAssertTrue(
            BattyUITestHarness.waitForFile(at: sentinel, timeout: Self.commandStartBound),
            "a --command split into a background Session did not start within \(Self.commandStartBound) s"
        )
        XCTAssertEqual(BattyCLI.topology()?.selectedSessionID, first.id, "the split must not select the background Session")
    }

    @MainActor
    func testBackgroundTabNewCommandStartsWithoutSelectingTheTab() throws {
        let (app, _, initial) = try BattyCLI.launchConnected(from: Self.self)
        defer { app.terminate() }

        let session = try XCTUnwrap(initial.selectedSession)
        let pane = try XCTUnwrap(session.pane(session.focusedPaneID))

        let (sentinel, script) = try sentinelScript("background-tab-new-command")
        BattyCLI.runExpectingSuccess(["tab", "new", "--pane", pane.id.uuidString, "--background", "-c", script])
        XCTAssertTrue(
            BattyUITestHarness.waitForFile(at: sentinel, timeout: Self.commandStartBound),
            "a tab new --background --command did not start within \(Self.commandStartBound) s"
        )
        XCTAssertEqual(BattyCLI.topology()?.pane(pane.id)?.activeTabID, pane.activeTabID, "--background must leave the active Tab alone")
    }

    @MainActor
    func testSplitCommandStartsWhileTheWindowIsMinimized() throws {
        let (app, _, initial) = try BattyCLI.launchConnected(from: Self.self)
        defer { app.terminate() }

        let session = try XCTUnwrap(initial.selectedSession)
        let window = app.windows.firstMatch
        XCTAssertTrue(waitFor({ window.exists && window.isHittable }, timeout: 10), "the window should start on screen")
        window.buttons[XCUIIdentifierMinimizeWindow].click()
        XCTAssertTrue(waitFor({ !window.isHittable }, timeout: 10), "the window did not miniaturize")

        let (sentinel, script) = try sentinelScript("minimized-split-command")
        BattyCLI.runExpectingSuccess(["pane", "split", "--pane", session.focusedPaneID.uuidString, "-c", script])
        XCTAssertTrue(
            BattyUITestHarness.waitForFile(at: sentinel, timeout: Self.commandStartBound),
            "a --command split while the window is minimized did not start within \(Self.commandStartBound) s"
        )
    }

    @MainActor
    func testSplitCommandStartsWhileBattyIsHidden() throws {
        let (app, _, initial) = try BattyCLI.launchConnected(from: Self.self)
        defer {
            app.activate()
            app.terminate()
        }

        let session = try XCTUnwrap(initial.selectedSession)
        let window = app.windows.firstMatch
        XCTAssertTrue(waitFor({ window.exists && window.isHittable }, timeout: 10), "the window should start on screen")
        app.typeKey("h", modifierFlags: [.command])
        XCTAssertTrue(waitFor({ app.state == .runningBackground }, timeout: 10), "Cmd-H did not hide Batty")

        let (sentinel, script) = try sentinelScript("hidden-split-command")
        BattyCLI.runExpectingSuccess(["pane", "split", "--pane", session.focusedPaneID.uuidString, "-c", script])
        XCTAssertTrue(
            BattyUITestHarness.waitForFile(at: sentinel, timeout: Self.commandStartBound),
            "a --command split while Batty is hidden did not start within \(Self.commandStartBound) s"
        )
    }

    @MainActor
    func testCommandWaitIntoABackgroundSessionReportsTheExitStatus() throws {
        let (app, _, initial) = try BattyCLI.launchConnected(from: Self.self, extraArguments: ["-co.sstools.Batty.defaultShell", "/bin/zsh"])
        defer { app.terminate() }

        let first = try XCTUnwrap(initial.selectedSession)
        let (_, backgroundPane) = try BattyCLI.newSession(at: try makeDirectory("wait-background"))
        try focusSession(first.id)

        let waited = BattyCLI.run(["pane", "split", "--pane", backgroundPane.uuidString, "-c", "true", "--wait", "--timeout", "20", "--json"])
        XCTAssertEqual(waited.status, 0, waited.summary)
        XCTAssertTrue(waited.output.contains(#""waitResult" : "exited""#), waited.summary)
        XCTAssertEqual(BattyCLI.topology()?.selectedSessionID, first.id, "the waited split must not select the background Session")
    }

    /// libghostty passes on one notification a second, which used to lose the
    /// exit report of a command that ends with a notification (#1158).
    @MainActor
    func testCommandThatNotifiesBeforeItExitsReportsItsStatus() throws {
        let (app, _, initial) = try BattyCLI.launchConnected(from: Self.self)
        defer { app.terminate() }

        let first = try XCTUnwrap(initial.selectedSession)
        let script = try BattyCLI.makeScript(in: scratch, named: "notify-then-exit.sh", body: #"printf '\033]9;Deploy finished\007'; exit 3"#)
        let split = BattyCLI.runExpectingSuccess(["pane", "split", "--pane", first.focusedPaneID.uuidString, "-c", script])
        let pane = try XCTUnwrap(split.ids.last)

        let waited = BattyCLI.run(["pane", "wait", "--pane", pane.uuidString, "--timeout", "20", "--json"])
        // 9 is `batty`'s own status for a command that failed; the lost
        // report ended in 10 (still running at --timeout).
        XCTAssertEqual(waited.status, 9, waited.summary)
        XCTAssertTrue(waited.output.contains("command exited 3"), waited.summary)
        XCTAssertTrue(waited.output.contains(#""exitCode" : 3"#), waited.summary)
        let state = BattyCLI.run(["pane", "state", "--pane", pane.uuidString, "--json"])
        XCTAssertTrue(state.output.contains(#""state" : "exited""#), state.summary)
        XCTAssertTrue(state.output.contains(#""exitCode" : 3"#), state.summary)
        XCTAssertFalse(state.output.contains("batty-exit"), state.summary)
    }
}
