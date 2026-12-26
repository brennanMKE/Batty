// CLIViewPaneTests.swift

import XCTest

/// `batty pane split --view <kind>` against the real app (#0413), asserting
/// that each non-terminal view renders in a new visible Pane. #0333 is the
/// cautionary case: the verb exited 0 and `list --json` showed the right
/// topology while the window still showed one terminal Pane. A Pane's
/// content views are not keyed by Pane id, so each is tied to the id the CLI
/// returned through that Pane's id-keyed header (`pane-close-button.<id>`).
nonisolated final class CLIViewPaneTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        continueAfterFailure = false
        BattyUITestHarness.sweepSentinels()
        scratch = try BattyCLI.makeScratchDirectory()
    }

    override func tearDownWithError() throws {
        BattyUITestHarness.sweepSentinels()
    }

    // MARK: - Helpers

    @MainActor
    private func launch() throws -> (app: XCUIApplication, appURL: URL, session: CLITopology.Session) {
        let app = BattyUITestHarness.launchBatty()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10), "Batty did not open a window")
        let (appURL, initial) = try BattyCLI.connect(to: app, from: CLIViewPaneTests.self)
        let session = try XCTUnwrap(initial.selectedSession)
        return (app, appURL, session)
    }

    /// A non-terminal `--view` split keeps focus on its source Pane (#0744),
    /// so a test that types into the view must focus it explicitly.
    @MainActor
    private func focusViewPane(_ id: UUID, source: UUID, in session: CLITopology.Session, app: XCUIApplication) throws -> CLITopology.Session {
        XCTAssertEqual(BattyCLI.topology()?.session(session.id)?.focusedPaneID, source, "a non-terminal --view split must keep focus on its source Pane (#0744)")
        BattyCLI.runExpectingSuccess(["pane", "focus", id.uuidString])
        let focused = try XCTUnwrap(
            BattyCLI.waitForTopology { $0.session(session.id)?.focusedPaneID == id }?.session(session.id),
            "pane focus did not move focus to the Git Status Pane"
        )
        XCTAssertTrue(waitFor({ BattyScreen.terminalPane(source, in: app).label == "unfocused" }, timeout: 10), "the source terminal still reads as focused")
        return focused
    }

    /// Splits `source` with `--view kind`, then asserts the new Pane is a
    /// visible, id-keyed Pane of that kind whose content is on screen beside
    /// (not over) the source terminal Pane. Returns the new Pane's id and its
    /// content element.
    @MainActor
    @discardableResult
    private func splitViewAndAssertRendered(
        kind: String,
        contentIdentifier: String,
        extraArguments: [String] = [],
        source: UUID,
        in session: CLITopology.Session,
        app: XCUIApplication,
        contentTimeout: TimeInterval = 15
    ) throws -> (id: UUID, content: XCUIElement) {
        let sourceFrameBefore = BattyScreen.terminalPane(source, in: app).frame
        XCTAssertGreaterThan(BattyScreen.area(sourceFrameBefore), 0)

        let result = BattyCLI.runExpectingSuccess(["pane", "split", "--view", kind, "--pane", source.uuidString] + extraArguments)
        let id = try XCTUnwrap(result.ids.last, "pane split --view \(kind) printed no id: \(result.summary)")

        let topology = try XCTUnwrap(BattyCLI.waitForTopology { $0.session(session.id)?.pane(id) != nil }, "\(id) is not in list --json")
        let pane = try XCTUnwrap(topology.pane(id))
        XCTAssertEqual(pane.kind, kind)
        XCTAssertFalse(pane.isHidden)
        XCTAssertEqual(topology.session(session.id)?.panes.count, session.panes.count + 1)

        let close = BattyScreen.element("pane-close-button.\(id.uuidString)", in: app)
        XCTAssertTrue(close.waitForExistence(timeout: 10), "no header for the new \(kind) Pane (pane-close-button.\(id))")
        XCTAssertGreaterThan(BattyScreen.area(close.frame), 0)

        let content = BattyScreen.element(contentIdentifier, in: app)
        XCTAssertTrue(content.waitForExistence(timeout: contentTimeout), "\(contentIdentifier) never appeared for the \(kind) Pane")
        XCTAssertFalse(BattyScreen.element("pane-placeholder.\(kind)", in: app).exists, "the \(kind) Pane shows the provisional placeholder")

        // The content sits in this Pane: under its header, spanning its column.
        let contentFrame = content.frame
        XCTAssertGreaterThan(BattyScreen.area(contentFrame), 0, "\(contentIdentifier) has an empty frame")
        XCTAssertGreaterThanOrEqual(contentFrame.minY, close.frame.maxY - 2, "content is not below its Pane's header")
        XCTAssertLessThanOrEqual(contentFrame.minX, close.frame.midX)
        XCTAssertGreaterThanOrEqual(contentFrame.maxX, close.frame.midX)

        // #0333: the source terminal Pane must have given up space and must
        // not sit under the new content.
        XCTAssertTrue(
            waitFor({ BattyScreen.area(BattyScreen.terminalPane(source, in: app).frame) < BattyScreen.area(sourceFrameBefore) * 0.8 }, timeout: 10),
            "the source terminal Pane still fills the content area (#0333)"
        )
        let sourceFrameAfter = BattyScreen.terminalPane(source, in: app).frame
        XCTAssertEqual(BattyScreen.overlapArea(sourceFrameAfter, contentFrame), 0, accuracy: 4, "\(kind) content overlaps the source Pane: \(contentFrame) vs \(sourceFrameAfter)")

        BattyScreen.expectMatches(topology, in: app)
        return (id, content)
    }

    /// Presses Command and `key`, and returns the one Pane that this adds.
    @MainActor
    private func newPane(after key: String, in session: CLITopology.Session, app: XCUIApplication) throws -> (pane: CLITopology.Pane, session: CLITopology.Session) {
        let known = Set(session.panes.map(\.id))
        app.typeKey(key, modifierFlags: [.command])
        let after = try XCTUnwrap(
            BattyCLI.waitForTopology { $0.session(session.id)?.panes.count == known.count + 1 }?.session(session.id),
            "Command-\(key) added no Pane"
        )
        return (try XCTUnwrap(after.panes.first { !known.contains($0.id) }), after)
    }

    // MARK: - One test per kind

    /// #0487: ⌘G and then ⌘D from the view stay in its repository, which isn't
    /// the first terminal's folder.
    @MainActor
    func testSplitGitStatusRendersTheFixtureRepository() throws {
        let (app, _, session) = try launch()
        defer { app.terminate() }

        let repo = try BattyCLI.makeGitRepository(in: scratch)
        let (gitPaneID, _) = try splitViewAndAssertRendered(
            kind: "git-status",
            contentIdentifier: "git-status.snapshot",
            extraArguments: ["--path", repo.path],
            source: session.focusedPaneID,
            in: session,
            app: app
        )
        XCTAssertFalse(BattyScreen.element("git-status.not-a-repo", in: app).exists)
        XCTAssertFalse(BattyScreen.element("git-status.scan-failed", in: app).exists)
        // The fixture's one untracked file is the only proof the Pane scanned
        // --path rather than the source Pane's working directory (a plain
        // temp directory). Its row sits inside the collapsed "Untracked Files"
        // disclosure, so the group's count is what is visible.
        let untracked = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Untracked Files (1)"))
        XCTAssertTrue(untracked.firstMatch.waitForExistence(timeout: 15), "the Pane did not report the fixture repository's one untracked file")

        let withGit = try focusViewPane(gitPaneID, source: session.focusedPaneID, in: session, app: app)
        let shownOnce = untracked.count
        let second = try newPane(after: "g", in: withGit, app: app)
        XCTAssertEqual(second.pane.kind, "git-status")
        XCTAssertTrue(waitFor({ untracked.count > shownOnce }, timeout: 15), "the second Git Status Pane did not report the fixture repository's untracked file")
        XCTAssertFalse(BattyScreen.element("git-status.not-a-repo", in: app).exists)

        XCTAssertEqual(second.session.focusedPaneID, second.pane.id, "⌘G did not focus its new Pane")
        let third = try newPane(after: "d", in: second.session, app: app).pane
        XCTAssertEqual(third.kind, "terminal")
        let terminal = BattyScreen.terminalPane(third.id, in: app)
        XCTAssertTrue(terminal.waitForExistence(timeout: 10))
        terminal.click()
        let sentinel = BattyUITestHarness.sentinelPath(named: "split-from-git-pwd")
        app.typeText("pwd > \(sentinel)\n")
        XCTAssertTrue(BattyUITestHarness.waitForFile(at: sentinel, timeout: 15), "the new terminal never ran pwd")
        var printed = ""
        waitFor({ printed = BattyCLI.readTrimmed(sentinel) ?? ""; return !printed.isEmpty }, timeout: 5)
        XCTAssertEqual(URL(fileURLWithPath: printed).resolvingSymlinksInPath().path, URL(fileURLWithPath: repo.path).resolvingSymlinksInPath().path)
    }

    @MainActor
    func testSplitProcessStatusRenders() throws {
        let (app, _, session) = try launch()
        defer { app.terminate() }

        try splitViewAndAssertRendered(
            kind: "process-status",
            contentIdentifier: "process-status-view",
            source: session.focusedPaneID,
            in: session,
            app: app
        )
    }

    @MainActor
    func testSplitSystemMetricsRendersLiveSamples() throws {
        let (app, _, session) = try launch()
        defer { app.terminate() }

        try splitViewAndAssertRendered(
            kind: "system-metrics",
            contentIdentifier: "system-metrics-pane",
            source: session.focusedPaneID,
            in: session,
            app: app
        )
        // The first-sample gate hides the refresh button until a real sample lands.
        XCTAssertTrue(
            BattyScreen.element("system-metrics-refresh-button", in: app).waitForExistence(timeout: 20),
            "system metrics never produced a first sample"
        )
    }

    /// The guest has no LM Studio server: the Pane and its disconnected
    /// state must render, not live data.
    @MainActor
    func testSplitLMStudioDashboardRendersDisconnected() throws {
        let (app, _, session) = try launch()
        defer { app.terminate() }

        try splitViewAndAssertRendered(
            kind: "lm-studio-dashboard",
            contentIdentifier: "lmstudio-dashboard",
            source: session.focusedPaneID,
            in: session,
            app: app
        )
        let pill = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'lmstudio-connection-pill.'")).firstMatch
        XCTAssertTrue(pill.waitForExistence(timeout: 10), "the dashboard shows no connection state")
        XCTAssertNotEqual(pill.identifier, "lmstudio-connection-pill.connected", "no LM Studio server exists in the guest")
    }

    // MARK: - --unique

    /// The headline agent scenario: an agent inside a Pane opens a git view
    /// with `pane split --view git-status --unique`, and running it twice
    /// reuses the same Pane. The CLI runs inside a Terminal Session, so it
    /// carries that Pane's `BATTY_*` environment and no explicit target.
    @MainActor
    func testAgentInsideAPaneOpensGitStatusUniquelyTwice() throws {
        let (app, appURL, session) = try launch()
        defer { app.terminate() }

        let repo = try BattyCLI.makeGitRepository(in: scratch)
        let cli = BattyCLI.shellQuoted(BattyCLI.embeddedCLIPath(in: appURL))
        let first = BattyUITestHarness.sentinelPath(named: "unique-first")
        let second = BattyUITestHarness.sentinelPath(named: "unique-second")
        let done = BattyUITestHarness.sentinelPath(named: "unique-done")
        let script = try BattyCLI.makeScript(
            in: scratch,
            named: "agent.sh",
            body: """
            \(cli) pane split --view git-status --unique --path \(BattyCLI.shellQuoted(repo.path)) > \(BattyCLI.shellQuoted(first)) 2> \(BattyCLI.shellQuoted(first + ".err"))
            \(cli) pane split --view git-status --unique > \(BattyCLI.shellQuoted(second)) 2> \(BattyCLI.shellQuoted(second + ".err"))
            touch \(BattyCLI.shellQuoted(done))
            """
        )
        let agentPane = try XCTUnwrap(
            BattyCLI.runExpectingSuccess(["pane", "split", "--pane", session.focusedPaneID.uuidString, "--command", script]).ids.last
        )
        XCTAssertTrue(BattyUITestHarness.waitForFile(at: done, timeout: 30), "the in-Pane agent script never finished")

        let firstID = try XCTUnwrap(UUID(uuidString: BattyCLI.readTrimmed(first)?.split(separator: "\n").last.map(String.init) ?? ""), "first call printed: \(BattyCLI.readTrimmed(first) ?? "<unreadable>")")
        let secondOutput = BattyCLI.readTrimmed(second) ?? ""
        let secondDiagnostics = BattyCLI.readTrimmed(second + ".err") ?? ""
        let secondID = try XCTUnwrap(UUID(uuidString: secondOutput.split(separator: "\n").last.map(String.init) ?? ""), "second call printed: \(secondOutput)")
        XCTAssertEqual(firstID, secondID, "the second --unique call opened another Pane")
        XCTAssertTrue(secondDiagnostics.contains("--unique matched an existing pane"), "the second call did not report a match on stderr: \(secondDiagnostics)")

        let topology = try XCTUnwrap(BattyCLI.waitForTopology { $0.pane(firstID) != nil })
        let panes = try XCTUnwrap(topology.session(containing: agentPane)?.panes)
        XCTAssertEqual(panes.filter { $0.kind == "git-status" }.map(\.id), [firstID])
        XCTAssertEqual(panes.count, session.panes.count + 2, "expected the original Pane, the agent's Pane and one git-status Pane")

        XCTAssertTrue(BattyScreen.element("git-status.snapshot", in: app).waitForExistence(timeout: 15), "the git view is not on screen")
        XCTAssertEqual(BattyScreen.identifiers(withPrefix: "git-status.snapshot", in: app).count, 1)
        XCTAssertEqual(BattyScreen.identifiers(withPrefix: "pane-close-button.", in: app), ["pane-close-button.\(firstID.uuidString)"])
        BattyScreen.expectMatches(topology, in: app)
    }

    // MARK: - Hide, show and close a view Pane

    @MainActor
    func testHideShowAndCloseOnAViewPane() throws {
        let (app, _, session) = try launch()
        defer { app.terminate() }

        let source = session.focusedPaneID
        let sourceFull = BattyScreen.terminalPane(source, in: app).frame
        let (id, content) = try splitViewAndAssertRendered(
            kind: "system-metrics",
            contentIdentifier: "system-metrics-pane",
            source: source,
            in: session,
            app: app
        )

        BattyCLI.runExpectingSuccess(["pane", "hide", "--pane", id.uuidString])
        var topology = try XCTUnwrap(BattyCLI.waitForTopology { $0.pane(id)?.isHidden == true })
        XCTAssertTrue(waitFor({ !BattyScreen.element("pane-close-button.\(id.uuidString)", in: app).exists && !content.exists }, timeout: 10),
                      "a hidden view Pane is still on screen")
        XCTAssertTrue(waitFor({ BattyScreen.terminalPane(source, in: app).frame.width > sourceFull.width * 0.9 }, timeout: 10))
        BattyScreen.expectMatches(topology, in: app)

        BattyCLI.runExpectingSuccess(["pane", "show", id.uuidString])
        topology = try XCTUnwrap(BattyCLI.waitForTopology { $0.pane(id)?.isHidden == false })
        XCTAssertTrue(BattyScreen.element("pane-close-button.\(id.uuidString)", in: app).waitForExistence(timeout: 10))
        XCTAssertTrue(BattyScreen.element("system-metrics-pane", in: app).waitForExistence(timeout: 10))
        BattyScreen.expectMatches(topology, in: app)

        BattyCLI.runExpectingSuccess(["pane", "close", "--pane", id.uuidString])
        topology = try XCTUnwrap(BattyCLI.waitForTopology { $0.pane(id) == nil })
        XCTAssertTrue(waitFor({ !BattyScreen.element("pane-close-button.\(id.uuidString)", in: app).exists }, timeout: 10))
        XCTAssertFalse(BattyScreen.element("system-metrics-pane", in: app).exists, "closing the Pane left its content on screen")
        XCTAssertTrue(waitFor({ BattyScreen.terminalPane(source, in: app).frame.width > sourceFull.width * 0.9 }, timeout: 10))
        BattyScreen.expectMatches(topology, in: app)
    }

    /// `pane focus` on a view Pane moves focus in the model; the terminal
    /// Pane's focus marker follows. Before that: options that don't belong to
    /// the view are refused by the CLI itself, and `--pid` reaches the view.
    @MainActor
    func testFocusMovesBetweenTerminalAndViewPane() throws {
        let (app, appURL, session) = try launch()
        defer { app.terminate() }

        let source = session.focusedPaneID
        let refused: [[String]] = [
            ["--unique"],
            ["--view", "git-status", "--command", "true"],
            ["--view", "git-status", "--pid", "1"],
            ["--view", "process-status", "--path", scratch.path],
            ["--view", "process-status", "--pid", "0"],
        ]
        for options in refused {
            let result = BattyCLI.run(["pane", "split", "--pane", source.uuidString] + options)
            XCTAssertNotEqual(result.status, 0, "\(options) must be refused: \(result.summary)")
            XCTAssertLessThan(result.status, 5, "\(options) should fail client side: \(result.summary)")
        }
        XCTAssertEqual(BattyCLI.topology()?.session(session.id)?.panes.map(\.id), [source], "a refused split opened a Pane")

        // Without --pid the view follows the source Pane's process, never the app.
        let appPID = try XCTUnwrap(BattyCLI.launchedProcessID(of: appURL))
        let (id, _) = try splitViewAndAssertRendered(
            kind: "process-status",
            contentIdentifier: "process-status-view",
            extraArguments: ["--pid", String(appPID)],
            source: source,
            in: session,
            app: app
        )
        XCTAssertTrue(
            waitFor({ (BattyScreen.element("process-status.pid", in: app).value as? String) == String(appPID) }, timeout: 15),
            "the view did not pin pid \(appPID): \(String(describing: BattyScreen.element("process-status.pid", in: app).value))"
        )
        XCTAssertEqual(BattyScreen.element("process-status.mode", in: app).value as? String, "pinned")

        BattyCLI.runExpectingSuccess(["pane", "focus", id.uuidString])
        var topology = try XCTUnwrap(BattyCLI.waitForTopology { $0.session(session.id)?.focusedPaneID == id })
        XCTAssertTrue(waitFor({ BattyScreen.terminalPane(source, in: app).label == "unfocused" }, timeout: 10), "the terminal Pane still reads focused")
        BattyScreen.expectMatches(topology, in: app)

        BattyCLI.runExpectingSuccess(["pane", "focus", source.uuidString])
        topology = try XCTUnwrap(BattyCLI.waitForTopology { $0.session(session.id)?.focusedPaneID == source })
        XCTAssertTrue(waitFor({ BattyScreen.terminalPane(source, in: app).label == "focused" }, timeout: 10))
    }

    // MARK: - Reliability

    /// Twenty split/close rounds mixing terminal and non-terminal kinds: the
    /// topology and the screen end where they started, with nothing leaked.
    @MainActor
    func testRepeatedSplitCloseCyclesLeaveNothingBehind() throws {
        let (app, _, session) = try launch()
        defer { app.terminate() }

        let source = session.focusedPaneID
        let repo = try BattyCLI.makeGitRepository(in: scratch)
        let rounds: [[String]] = [
            [],
            ["--view", "git-status", "--path", repo.path],
            ["--view", "system-metrics"],
            ["--view", "process-status"],
            ["--view", "lm-studio-dashboard"],
        ]
        var seen: Set<UUID> = []
        for round in 0..<20 {
            let extra = rounds[round % rounds.count]
            let split = BattyCLI.runExpectingSuccess(["pane", "split", "--pane", source.uuidString] + extra)
            let id = try XCTUnwrap(split.ids.last, "round \(round): no id: \(split.summary)")
            XCTAssertTrue(seen.insert(id).inserted, "round \(round): id \(id) was handed out twice")
            let close = BattyCLI.run(["pane", "close", "--pane", id.uuidString])
            XCTAssertEqual(close.status, 0, "round \(round): close \(close.summary)")
        }

        let topology = try XCTUnwrap(BattyCLI.waitForTopology { $0.session(session.id)?.panes.map(\.id) == [source] }, "Panes were leaked in list --json")
        XCTAssertEqual(topology.allPaneIDs, [source])
        XCTAssertTrue(waitFor({ BattyScreen.identifiers(withPrefix: "pane-close-button.", in: app).isEmpty }, timeout: 10), "a view Pane is still on screen")
        XCTAssertEqual(BattyScreen.identifiers(withPrefix: "pane-terminal.", in: app), ["pane-terminal.\(source.uuidString)"], "a terminal Pane leaked onto the screen")
        BattyScreen.expectMatches(topology, in: app)
    }
}
