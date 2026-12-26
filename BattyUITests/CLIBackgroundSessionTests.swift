// CLIBackgroundSessionTests.swift

import XCTest

/// CLI verbs aimed at a Session that is not selected (#0447): the focus
/// verbs bring the window forward, `notify` takes the unseen path, and a
/// command starts without its Pane on screen. Same relay and explicit-id rules as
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
        let firstTab = try XCTUnwrap(first.pane(first.focusedPaneID)?.activeTabID)
        let secondTab = try XCTUnwrap(second.pane(secondPane)?.activeTabID)
        try focusSession(first.id)

        // Without --tab it goes to the Tab in front, which the user is
        // looking at, so there is no entry.
        let looking = BattyCLI.runExpectingSuccess(["notify", "--title", "looking at it", "--json"])
        XCTAssertTrue(looking.output.contains(#""dropReason" : "focused""#), looking.summary)
        XCTAssertTrue(looking.output.contains(firstTab.uuidString), looking.summary)

        let hidden = try XCTUnwrap(BattyCLI.runExpectingSuccess(["pane", "split", "--pane", first.focusedPaneID.uuidString]).ids.last)
        BattyCLI.runExpectingSuccess(["pane", "hide", "--pane", hidden.uuidString])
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

        // A hidden Pane has no view, so its Tab's bells can't wait for one (#1151).
        let script = try BattyCLI.makeScript(in: scratch, named: "hidden-bell.sh", body: #"printf '\007'"#)
        BattyCLI.runExpectingSuccess(["tab", "new", "--pane", hidden.uuidString, "-c", script])
        XCTAssertTrue(waitFor({ BattyScreen.bellEntryIDs(in: app).count == 3 }, timeout: Self.commandStartBound), "the bell of a Tab in a hidden Pane added no entry")
        XCTAssertTrue(waitFor({ badgeCount(first) == "1" }, timeout: 10), "that bell is not on its own Session: \(String(describing: badgeCount(first)))")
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
}
