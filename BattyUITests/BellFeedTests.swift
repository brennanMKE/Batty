// BellFeedTests.swift

import XCTest

/// Bell feed regression suite for [[0163]].
///
/// Bell events are triggered by typing `printf '\a'` into a terminal and
/// checking for `bell-feed-entry.<id>` accessibility elements (added in
/// the [[0163]] prep). Click-to-jump tests use the entry's tap action to
/// navigate to the source pane.
///
/// The feed's buttons, row menu and what a visit removes are in BattyKit's
/// `BellFeedViewTests`, `SessionRowActionTests` and `BellFeedVisitTests`.
///
/// Note: These tests require a real shell session in the terminal. They
/// are best run in a CI environment with a functioning shell. Tests that
/// depend on shell output use the sentinel-file pattern.
nonisolated final class BellFeedTests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
        BattyUITestHarness.sweepSentinels()
    }

    override func tearDownWithError() throws {
        BattyUITestHarness.sweepSentinels()
    }

    // MARK: - Bell capture — would catch [[0024]], [[0025]]

    /// A BEL from a Pane the user isn't looking at produces a feed entry.
    /// Would have caught [[0024]]: bell capture not wired up. The bell rings
    /// from an unfocused Pane because a bell from the focused Tab while Batty
    /// is frontmost adds no entry. The gate file keeps the BEL from ringing
    /// before focus has moved back to the first Pane.
    @MainActor
    func testBellByteProducesFeedEntry() throws {
        let scratch = try BattyCLI.makeScratchDirectory()
        let (app, _, initial) = try BattyCLI.launchConnected(from: Self.self)
        defer { app.terminate() }

        let session = try XCTUnwrap(initial.selectedSession)
        let original = session.focusedPaneID
        let gate = BattyUITestHarness.sentinelPath(named: "bell-gate")
        let rang = BattyUITestHarness.sentinelPath(named: "bell-rang")
        let script = try BattyCLI.makeScript(
            in: scratch,
            named: "ring.sh",
            body: "while [ ! -e \(BattyCLI.shellQuoted(gate)) ]; do sleep 0.1; done; printf '\\a'; touch \(BattyCLI.shellQuoted(rang)); exec sleep 600"
        )
        BattyCLI.runExpectingSuccess(["pane", "split", "-h", "--pane", original.uuidString, "--command", script])
        BattyCLI.runExpectingSuccess(["pane", "focus", original.uuidString])
        _ = try XCTUnwrap(BattyCLI.waitForTopology { $0.session(session.id)?.focusedPaneID == original }, "focus did not return to the first Pane")

        BattyScreen.openBellFeed(in: app)
        XCTAssertEqual(BattyScreen.bellEntryIDs(in: app).count, 0)

        XCTAssertTrue(FileManager.default.createFile(atPath: gate, contents: nil))
        XCTAssertTrue(BattyUITestHarness.waitForFile(at: rang, timeout: 15), "the script never rang the bell")

        XCTAssertTrue(
            waitFor({ BattyScreen.bellEntryIDs(in: app).count == 1 }, timeout: 10),
            "A BEL byte must produce one bell-feed-entry ([[0024]] regression)"
        )
        let entryID = try XCTUnwrap(BattyScreen.bellEntryIDs(in: app).first)
        let path = BattyScreen.element("bell-feed-path.\(entryID)", in: app)
        XCTAssertTrue(path.waitForExistence(timeout: 10))
        let label = path.label.isEmpty ? ((path.value as? String) ?? "") : path.label
        XCTAssertTrue(label.contains("Pane 2"), "the entry must name the ringing Pane, saw \(label)")
    }

    // MARK: - --notify command exit (#0709)

    /// Splits off a `--notify` command Pane whose script waits on a gate
    /// file and then exits 3, and focuses the original Pane again.
    @MainActor
    private func splitNotifyPane(_ app: XCUIApplication, initial: CLITopology) throws -> (session: UUID, original: UUID, notifyPane: UUID, gate: String) {
        let scratch = try BattyCLI.makeScratchDirectory()
        let session = try XCTUnwrap(initial.selectedSession)
        let original = session.focusedPaneID
        let gate = BattyUITestHarness.sentinelPath(named: "notify-gate")
        let script = try BattyCLI.makeScript(
            in: scratch,
            named: "notify-exit.sh",
            body: "while [ ! -e \(BattyCLI.shellQuoted(gate)) ]; do sleep 0.1; done; exit 3"
        )
        let notifyPane = try XCTUnwrap(BattyCLI.runExpectingSuccess(["pane", "split", "-h", "--pane", original.uuidString, "--notify", "--command", script]).ids.last)
        BattyCLI.runExpectingSuccess(["pane", "focus", original.uuidString])
        _ = try XCTUnwrap(BattyCLI.waitForTopology { $0.session(session.id)?.focusedPaneID == original }, "focus did not return to the first Pane")
        return (session.id, original, notifyPane, gate)
    }

    /// `--notify` rings exactly one Feed entry naming the exit status, on
    /// the command's Pane (#0709 AC 1). Also proves libghostty parses the
    /// wrapper's report through `login` and the pty.
    @MainActor
    func testNotifyCommandExitAddsOneFeedEntryWithTheStatus() throws {
        let (app, _, initial) = try BattyCLI.launchConnected(from: Self.self)
        defer { app.terminate() }
        let (_, _, _, gate) = try splitNotifyPane(app, initial: initial)

        BattyScreen.openBellFeed(in: app)
        XCTAssertEqual(BattyScreen.bellEntryIDs(in: app).count, 0)
        XCTAssertTrue(FileManager.default.createFile(atPath: gate, contents: nil))

        XCTAssertTrue(waitFor({ BattyScreen.bellEntryIDs(in: app).count == 1 }, timeout: 15), "the command's exit must add one Feed entry")
        let entryID = try XCTUnwrap(BattyScreen.bellEntryIDs(in: app).first)
        let message = Self.text(of: BattyScreen.element("bell-feed-message.\(entryID)", in: app))
        XCTAssertTrue(message.contains("exited 3"), "the entry must carry the exit status, saw \(message)")
        let path = BattyScreen.element("bell-feed-path.\(entryID)", in: app)
        XCTAssertTrue(path.waitForExistence(timeout: 10))
        let label = path.label.isEmpty ? ((path.value as? String) ?? "") : path.label
        XCTAssertTrue(label.contains("Pane 2"), "the entry must name the command's Pane, saw \(label)")
        XCTAssertEqual(BattyScreen.bellEntryIDs(in: app).count, 1)
    }

    /// Clicking the `--notify` entry focuses the command's Pane (#0709 AC 1).
    @MainActor
    func testNotifyCommandExitEntryClickFocusesItsPane() throws {
        let (app, _, initial) = try BattyCLI.launchConnected(from: Self.self)
        defer { app.terminate() }
        let (session, _, notifyPane, gate) = try splitNotifyPane(app, initial: initial)

        BattyScreen.openBellFeed(in: app)
        XCTAssertTrue(FileManager.default.createFile(atPath: gate, contents: nil))
        XCTAssertTrue(waitFor({ BattyScreen.bellEntryIDs(in: app).count == 1 }, timeout: 15), "the command's exit must add one Feed entry")
        let entryID = try XCTUnwrap(BattyScreen.bellEntryIDs(in: app).first)
        BattyScreen.element("bell-feed-message.\(entryID)", in: app).click()
        _ = try XCTUnwrap(BattyCLI.waitForTopology { $0.session(session)?.focusedPaneID == notifyPane }, "the Feed click did not focus the command's Pane")
    }

    // MARK: - A Window the user can't see (#1157)

    /// How many unread rows `bell list` reports, nil when it failed.
    private func unreadCount() -> Int? {
        let result = BattyCLI.run(["bell", "list", "--unread", "--json"])
        guard result.status == 0 else { return nil }
        return (CLITopology.jsonObject(in: result.output)?["entries"] as? [Any])?.count
    }

    /// A notification from the front Tab of the only Window while it is
    /// minimized waits unread, and is read once the Window is back.
    @MainActor
    func testBellWhileTheWindowIsMinimizedIsUnreadAndReadAfterReturning() throws {
        let (app, _, initial) = try BattyCLI.launchConnected(from: Self.self)
        defer { app.terminate() }
        let session = try XCTUnwrap(initial.selectedSession)
        let tab = try XCTUnwrap(session.pane(session.focusedPaneID)?.activeTabID)
        let window = app.windows.firstMatch
        XCTAssertTrue(waitFor({ window.exists && window.isHittable }, timeout: 10), "the window should start on screen")
        let title = window.title
        window.buttons[XCUIIdentifierMinimizeWindow].click()
        XCTAssertTrue(waitFor({ !window.isHittable }, timeout: 10), "the window did not miniaturize")

        // A notification sent before AppKit reports the window as hidden is
        // dropped as seen, so send until one is kept.
        XCTAssertTrue(waitFor({
            BattyCLI.run(["notify", "--title", "need you", "--tab", tab.uuidString]).status == 0 && self.unreadCount() == 1
        }, timeout: 15), "a bell from a minimized window must wait unread")

        // The Window menu's own item, since a CLI focus verb is a visit and
        // would remove the row.
        let menu = app.menuBars.menuBarItems["Window"]
        menu.click()
        menu.menuItems[title].firstMatch.click()
        XCTAssertTrue(waitFor({ window.exists && window.isHittable }, timeout: 10), "the window did not come back")
        XCTAssertTrue(waitFor({ self.unreadCount() == 0 }, timeout: 10), "coming back must mark the bell read")
        XCTAssertEqual(CLITopology.jsonObject(in: BattyCLI.run(["bell", "list", "--json"]).output)
            .flatMap { ($0["entries"] as? [Any])?.count }, 1, "the row stays in the Bell Feed")
    }

    /// The text a Text exposes: its label, else its value.
    @MainActor
    private static func text(of element: XCUIElement) -> String {
        if !element.label.isEmpty { return element.label }
        if let value = element.value as? String, !value.isEmpty { return value }
        return element.title
    }

    // MARK: - Jump to Latest Unread Bell (#0699)

    private func makeBackgroundSessions(_ names: [String]) throws -> [(session: CLITopology.Session, tab: UUID)] {
        let scratch = try BattyCLI.makeScratchDirectory()
        return try names.map { name in
            let dir = scratch.appending(path: name)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let (session, pane) = try BattyCLI.newSession(at: dir)
            return (session, try XCTUnwrap(session.pane(pane)?.activeTabID))
        }
    }

    @MainActor
    func testJumpToLatestBellShortcutFocusesRingingTab() throws {
        let (app, _, initial) = try BattyCLI.launchConnected(from: Self.self)
        defer { app.terminate() }
        let first = try XCTUnwrap(initial.selectedSession)
        let b = try XCTUnwrap(makeBackgroundSessions(["jump-b"]).first)
        BattyCLI.runExpectingSuccess(["session", "focus", first.id.uuidString])
        _ = try XCTUnwrap(BattyCLI.waitForTopology { $0.selectedSessionID == first.id }, "session focus did not select the first Session")

        BattyCLI.runExpectingSuccess(["notify", "--title", "jump me", "--tab", b.tab.uuidString])
        app.typeKey("j", modifierFlags: [.command, .option])

        _ = try XCTUnwrap(BattyCLI.waitForTopology {
            $0.selectedSessionID == b.session.id && $0.session(b.session.id)?.panes.contains { $0.activeTabID == b.tab } == true
        }, "Cmd-Option-J did not select the ringing Tab")
        XCTAssertFalse(app.popovers.firstMatch.exists)
        app.typeKey("b", modifierFlags: [.command, .shift])
        XCTAssertTrue(waitFor({ app.staticTexts["No bell events"].exists && BattyScreen.bellEntryIDs(in: app).isEmpty }, timeout: 10),
                      "the jump did not remove the visited Tab's row")
    }

    @MainActor
    func testJumpToLatestBellWalksUnreadThenNoOps() throws {
        let (app, _, initial) = try BattyCLI.launchConnected(from: Self.self)
        defer { app.terminate() }
        let first = try XCTUnwrap(initial.selectedSession)
        let sessions = try makeBackgroundSessions(["walk-b", "walk-c"])
        let b = sessions[0], c = sessions[1]
        BattyCLI.runExpectingSuccess(["session", "focus", first.id.uuidString])
        _ = try XCTUnwrap(BattyCLI.waitForTopology { $0.selectedSessionID == first.id }, "session focus did not select the first Session")

        BattyCLI.runExpectingSuccess(["notify", "--title", "older", "--tab", b.tab.uuidString])
        BattyCLI.runExpectingSuccess(["notify", "--title", "newer", "--tab", c.tab.uuidString])

        app.typeKey("j", modifierFlags: [.command, .option])
        _ = try XCTUnwrap(BattyCLI.waitForTopology { $0.selectedSessionID == c.session.id }, "the first press did not select the newest bell's Session")
        app.typeKey("j", modifierFlags: [.command, .option])
        _ = try XCTUnwrap(BattyCLI.waitForTopology { $0.selectedSessionID == b.session.id }, "the second press did not select the older bell's Session")
        app.typeKey("j", modifierFlags: [.command, .option])
        BattyCLI.runExpectingSuccess(["list"])
        _ = try XCTUnwrap(BattyCLI.waitForTopology { $0.selectedSessionID == b.session.id }, "the third press moved the selection")
    }
}
