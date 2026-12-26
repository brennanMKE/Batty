// CLIRemoteControlTests.swift

import XCTest

/// Drives the real embedded `batty` CLI against the app XCUITest launched
/// (#0413) and asserts the on-screen result through accessibility
/// identifiers, not just exit codes or `list` output. Terminal-Pane and
/// Session verbs live here; the non-terminal `--view` kinds are in
/// `CLIViewPaneTests`.
///
/// Every CLI call goes through the guest-only relay (`BattyCLI.run`), so it
/// carries no `BATTY_*` environment: every target is an explicit id.
nonisolated final class CLIRemoteControlTests: XCTestCase {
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
    private func launch(extraArguments: [String] = []) throws -> (app: XCUIApplication, appURL: URL, initial: CLITopology) {
        let app = BattyUITestHarness.launchBatty(extraArguments: extraArguments)
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10), "Batty did not open a window")
        let (appURL, initial) = try BattyCLI.connect(to: app, from: CLIRemoteControlTests.self)
        return (app, appURL, initial)
    }

    private func makeDirectory(_ name: String) throws -> URL {
        let url = scratch.appending(path: name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @MainActor
    private func frame(ofTerminalPane id: UUID, in app: XCUIApplication) -> CGRect {
        BattyScreen.terminalPane(id, in: app).frame
    }

    /// `split` of a terminal Pane: prints the new id, exits 0.
    @MainActor
    private func splitTerminal(_ flag: String, of paneID: UUID, extra: [String] = []) throws -> UUID {
        let result = BattyCLI.runExpectingSuccess(["pane", "split", flag, "--pane", paneID.uuidString] + extra)
        return try XCTUnwrap(result.ids.last, "pane split printed no id: \(result.summary)")
    }

    // MARK: - Connection

    /// The precondition for every other test here: the CLI is talking to the
    /// process XCUITest launched, not some other instance (#0361).
    @MainActor
    func testCLITalksToTheLaunchedApp() throws {
        let (app, _, initial) = try launch()
        defer { app.terminate() }

        BattyCLI.runExpectingSuccess(["ping"])
        BattyCLI.runExpectingSuccess(["capabilities", "--json"])
        BattyScreen.expectMatches(initial, in: app)

        let session = try XCTUnwrap(initial.selectedSession)
        let pane = try XCTUnwrap(session.pane(session.focusedPaneID))
        let sessions = BattyCLI.runExpectingSuccess(["list"])
        XCTAssertEqual(sessions.lines.count, 1, sessions.summary)
        XCTAssertTrue(sessions.output.hasPrefix("session \(session.id.uuidString) \"\(session.name)\" active panes=1"), sessions.summary)
        let tabs = BattyCLI.runExpectingSuccess(["list", "tabs"])
        XCTAssertEqual(tabs.lines.count, 1, tabs.summary)
        XCTAssertTrue(tabs.output.hasPrefix("tab \(pane.activeTabID.uuidString) pane=\(pane.id.uuidString) session=\(session.id.uuidString) "), tabs.summary)

        try refuseBadTargets(in: session)
        let unchanged = try XCTUnwrap(BattyCLI.topology())
        XCTAssertEqual(unchanged.sessions.map(\.id), initial.sessions.map(\.id))
        XCTAssertEqual(unchanged.session(session.id)?.panes.map(\.id), session.panes.map(\.id))
        BattyScreen.expectMatches(unchanged, in: app)
    }

    /// Every verb's own exit codes, which only the real binary has.
    @MainActor
    private func refuseBadTargets(in session: CLITopology.Session) throws {
        func requests(_ id: String) -> [[String]] {
            [
                ["pane", "split", "--pane", id],
                ["pane", "close", "--pane", id],
                ["pane", "focus", id],
                ["pane", "hide", "--pane", id],
                ["pane", "show", id],
                ["pane", "wait", "--pane", id],
                ["tab", "new", "--pane", id],
                ["tab", "focus", id],
                ["session", "focus", id],
                ["session", "close", "--session", id],
                ["session", "info", "--session", id],
                ["notify", "--title", "ghost", "--tab", id],
            ]
        }
        for arguments in requests(UUID().uuidString) {
            let result = BattyCLI.run(arguments)
            XCTAssertEqual(result.status, 4, "batty \(arguments.joined(separator: " ")) with an unknown id must exit 4: \(result.summary)")
        }
        let pane = session.focusedPaneID.uuidString
        for arguments in requests("not-a-uuid") + [["pane", "split", "--pane", pane, "--view", "nonsense"], ["server", "preview", "--port", "8083", "--pane", pane]] {
            let result = BattyCLI.run(arguments)
            XCTAssertTrue([1, 64].contains(result.status), "batty \(arguments.joined(separator: " ")) must exit 1 or 64: \(result.summary)")
        }
        for arguments in [["session", "close", "--session", session.id.uuidString], ["pane", "wait", "--pane", pane]] {
            let result = BattyCLI.run(arguments)
            XCTAssertEqual(result.status, 4, "batty \(arguments.joined(separator: " ")) must be refused: \(result.summary)")
        }
    }

    // MARK: - new

    @MainActor
    func testNewCreatesSessionVisibleInSidebar() throws {
        let (app, _, initial) = try launch()
        defer { app.terminate() }

        let project = try makeDirectory("new-session-project")
        let result = BattyCLI.runExpectingSuccess(["new", project.path])
        XCTAssertEqual(result.ids.count, 2, "new must print a Session id then its focused Pane id: \(result.summary)")
        let sessionID = try XCTUnwrap(result.ids.first)
        let paneID = try XCTUnwrap(result.ids.last)

        let topology = try XCTUnwrap(BattyCLI.waitForTopology { $0.session(sessionID) != nil }, "the printed Session id is not in list --json")
        XCTAssertEqual(topology.sessions.count, initial.sessions.count + 1)
        let session = try XCTUnwrap(topology.session(sessionID))
        XCTAssertEqual(session.focusedPaneID, paneID, "the second printed id must be the Session's focused Pane")
        XCTAssertNotNil(session.pane(paneID))

        XCTAssertTrue(
            BattyUITestHarness.sessionRow(named: session.name, in: app).waitForExistence(timeout: 10),
            "no Sidebar row session-row.\(session.name) for the new Session"
        )
        BattyScreen.expectMatches(topology, in: app)

        let jsonProject = try makeDirectory("new-session-json-project")
        let json = BattyCLI.runExpectingSuccess(["new", "--json", jsonProject.path])
        let object = try XCTUnwrap(CLITopology.jsonObject(in: json.output), "new --json was not JSON: \(json.output)")
        let jsonSessionID = try XCTUnwrap((object["sessionID"] as? String).flatMap(UUID.init(uuidString:)))
        let jsonPaneID = try XCTUnwrap((object["paneID"] as? String).flatMap(UUID.init(uuidString:)))
        let after = try XCTUnwrap(BattyCLI.waitForTopology { $0.session(jsonSessionID) != nil })
        XCTAssertEqual(after.session(jsonSessionID)?.focusedPaneID, jsonPaneID)
        BattyScreen.expectMatches(after, in: app)

        // --no-wait only sends the URL, and exits before there are ids.
        let known = Set(after.sessions.map(\.id))
        let sent = BattyCLI.runExpectingSuccess(["new", "--no-wait", try makeDirectory("no-wait-project").path])
        XCTAssertTrue(sent.ids.isEmpty, sent.summary)
        let withSent = try XCTUnwrap(
            BattyCLI.waitForTopology { $0.sessions.contains { !known.contains($0.id) } },
            "no new Session appeared after new --no-wait"
        )
        XCTAssertEqual(withSent.sessions.count, known.count + 1)

        BattyCLI.runExpectingSuccess(["session", "close", "--session", jsonSessionID.uuidString])
        let closed = try XCTUnwrap(BattyCLI.waitForTopology { $0.session(jsonSessionID) == nil }, "session close left the Session")
        XCTAssertEqual(closed.sessions.map(\.id), withSent.sessions.map(\.id).filter { $0 != jsonSessionID })
        BattyScreen.expectMatches(closed, in: app)
    }

    /// `new` immediately followed by a split of the Pane it returned, with
    /// nothing between: the returned Pane id must already be targetable.
    @MainActor
    func testSplitOfAPaneReturnedByNewNeedsNoWait() throws {
        let (app, _, _) = try launch()
        defer { app.terminate() }

        let project = try makeDirectory("rapid-project")
        let created = BattyCLI.runExpectingSuccess(["new", project.path])
        let sessionID = try XCTUnwrap(created.ids.first)
        let paneID = try XCTUnwrap(created.ids.last)

        let split = BattyCLI.runExpectingSuccess(["pane", "split", "--pane", paneID.uuidString])
        let newID = try XCTUnwrap(split.ids.last, "pane split printed no id: \(split.summary)")

        let topology = try XCTUnwrap(BattyCLI.waitForTopology { $0.session(sessionID)?.pane(newID) != nil })
        XCTAssertEqual(topology.session(sessionID)?.panes.count, 2)
        BattyScreen.expectMatches(topology, in: app)
    }

    // MARK: - pane split (terminal)

    @MainActor
    func testSplitHorizontalAndVerticalAddVisibleTerminalPanes() throws {
        let (app, _, initial) = try launch()
        defer { app.terminate() }

        let session = try XCTUnwrap(initial.selectedSession)
        let first = session.focusedPaneID
        let fullFrame = frame(ofTerminalPane: first, in: app)
        XCTAssertGreaterThan(fullFrame.width, 1)

        // --horizontal (the default direction) places the new Pane beside the
        // original, and `--command` runs in it instead of the default shell.
        let sentinel = BattyUITestHarness.sentinelPath(named: "split-command")
        let script = try BattyCLI.makeScript(in: scratch, named: "touch-sentinel.sh", body: "touch \(BattyCLI.shellQuoted(sentinel))")
        let second = try splitTerminal("-h", of: first, extra: ["--command", script])
        XCTAssertTrue(BattyUITestHarness.waitForFile(at: sentinel, timeout: 15), "--command did not run in the new Pane")

        let paneB = BattyScreen.terminalPane(second, in: app)
        XCTAssertTrue(paneB.waitForExistence(timeout: 10), "no pane-terminal.\(second) after pane split -h")
        XCTAssertTrue(waitFor({ self.frame(ofTerminalPane: first, in: app).width < fullFrame.width * 0.75 }, timeout: 10),
                      "the original Pane did not give up space to the split")
        let a1 = frame(ofTerminalPane: first, in: app)
        let b1 = paneB.frame
        XCTAssertGreaterThan(b1.width, 1)
        XCTAssertEqual(BattyScreen.overlapArea(a1, b1), 0, accuracy: 4, "split Panes overlap: \(a1) vs \(b1)")
        XCTAssertTrue(a1.maxX <= b1.minX + 4 || b1.maxX <= a1.minX + 4, "-h must place Panes side by side: \(a1) vs \(b1)")
        XCTAssertEqual(a1.minY, b1.minY, accuracy: 4)

        // --vertical of the new Pane stacks a third one.
        let third = try splitTerminal("-v", of: second)
        let paneC = BattyScreen.terminalPane(third, in: app)
        XCTAssertTrue(paneC.waitForExistence(timeout: 10), "no pane-terminal.\(third) after pane split -v")
        XCTAssertTrue(waitFor({ self.frame(ofTerminalPane: second, in: app).height < b1.height * 0.75 }, timeout: 10))
        let b2 = frame(ofTerminalPane: second, in: app)
        let c2 = paneC.frame
        XCTAssertEqual(BattyScreen.overlapArea(b2, c2), 0, accuracy: 4, "split Panes overlap: \(b2) vs \(c2)")
        XCTAssertTrue(b2.maxY <= c2.minY + 4 || c2.maxY <= b2.minY + 4, "-v must stack Panes: \(b2) vs \(c2)")
        XCTAssertEqual(b2.minX, c2.minX, accuracy: 4)

        let topology = try XCTUnwrap(BattyCLI.waitForTopology { $0.session(session.id)?.panes.count == 3 })
        XCTAssertEqual(Set(topology.session(session.id)?.panes.map(\.id) ?? []), [first, second, third])
        XCTAssertTrue(topology.session(session.id)?.panes.allSatisfy { $0.kind == "terminal" && !$0.isHidden } ?? false)
        BattyScreen.expectMatches(topology, in: app)
    }

    /// #0733: a `--command` runs through the user's login, interactive shell,
    /// so `$-` as that shell sees it contains `i`; #0707: it starts in the
    /// folder of `--cwd`.
    @MainActor
    func testCommandPaneRunsInAnInteractiveLoginShell() throws {
        let (app, _, initial) = try launch()
        defer { app.terminate() }

        let first = try XCTUnwrap(initial.selectedSession).focusedPaneID
        let directory = try makeDirectory("cwd-target")
        let sentinel = BattyUITestHarness.sentinelPath(named: "command-shell-flags")
        let partial = BattyCLI.shellQuoted(sentinel + ".partial")
        let command = "{ echo \"$-\"; pwd -P; } > \(partial) && mv \(partial) \(BattyCLI.shellQuoted(sentinel))"
        _ = try splitTerminal("-h", of: first, extra: ["--cwd", directory.path, "--command", command])
        XCTAssertTrue(BattyUITestHarness.waitForFile(at: sentinel, timeout: 20), "--command did not run in the new Pane")
        let lines = ((try? String(contentsOfFile: sentinel, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 2, "\(lines)")
        XCTAssertTrue(lines.first?.contains("i") ?? false, "the --command shell is not interactive: \(lines)")
        XCTAssertEqual(lines.last, directory.resolvingSymlinksInPath().path, "--command did not start in --cwd")
    }

    /// A burst of splits back to back, no waits between: every returned id
    /// must be a Pane on screen.
    @MainActor
    func testBurstOfSplitsAllLandOnScreen() throws {
        let (app, _, initial) = try launch()
        defer { app.terminate() }

        let session = try XCTUnwrap(initial.selectedSession)
        var ids: [UUID] = []
        for index in 0..<4 {
            let flag = index.isMultiple(of: 2) ? "-h" : "-v"
            ids.append(try splitTerminal(flag, of: ids.last ?? session.focusedPaneID))
        }
        XCTAssertEqual(Set(ids).count, 4, "a burst returned duplicate Pane ids")

        let topology = try XCTUnwrap(BattyCLI.waitForTopology { $0.session(session.id)?.panes.count == 5 })
        for id in ids {
            XCTAssertNotNil(topology.pane(id), "returned id \(id) is not in list --json")
            XCTAssertTrue(BattyScreen.terminalPane(id, in: app).waitForExistence(timeout: 10), "returned id \(id) is not on screen")
        }
        BattyScreen.expectMatches(topology, in: app)
    }

    /// #1319: three Panes side by side are equally wide, and so are the
    /// terminals in them. The second one is split while it is beside another,
    /// which changes the width of the place its old view leaves. The Panes'
    /// frames here are their placeholders', so only the shells can tell.
    @MainActor
    func testAShellSplitBesideAnotherPaneGetsTheWidthOfItsPane() throws {
        let (app, _, initial) = try launch()
        defer { app.terminate() }

        func columnsScript(_ name: String) throws -> (command: String, columns: () -> Int?) {
            let file = scratch.appending(path: name + ".columns").path
            let quoted = BattyCLI.shellQuoted(file), partial = BattyCLI.shellQuoted(file + ".partial")
            let body = "while :; do stty size | cut -d' ' -f2 > \(partial) && mv \(partial) \(quoted); sleep 0.2; done"
            return (try BattyCLI.makeScript(in: scratch, named: name + ".sh", body: body), { BattyCLI.readTrimmed(file).flatMap { Int($0) } })
        }
        let first = try XCTUnwrap(initial.selectedSession).focusedPaneID
        let (second, third) = (try columnsScript("second"), try columnsScript("third"))
        let secondPane = try splitTerminal("-h", of: first, extra: ["--command", second.command])
        XCTAssertTrue(waitFor({ second.columns() != nil }, timeout: 20), "the second Pane's shell never told its size")
        let alone = try XCTUnwrap(second.columns())
        _ = try splitTerminal("-h", of: secondPane, extra: ["--command", third.command])
        XCTAssertTrue(waitFor({
            guard let left = second.columns(), let right = third.columns() else { return false }
            return left < alone && abs(left - right) <= 1
        }, timeout: 20), "columns: \(second.columns() ?? -1) beside \(third.columns() ?? -1), \(alone) before the split")
    }

    // MARK: - pane hide / show / close

    @MainActor
    func testHideShowAndCloseChangeWhatIsOnScreen() throws {
        let (app, _, initial) = try launch()
        defer { app.terminate() }

        let session = try XCTUnwrap(initial.selectedSession)
        let first = session.focusedPaneID
        let fullFrame = frame(ofTerminalPane: first, in: app)
        let second = try splitTerminal("-h", of: first)
        XCTAssertTrue(BattyScreen.terminalPane(second, in: app).waitForExistence(timeout: 10))
        XCTAssertTrue(waitFor({ self.frame(ofTerminalPane: first, in: app).width < fullFrame.width * 0.75 }, timeout: 10))

        // hide: leaves the split, stays listed as hidden, the sibling takes over.
        BattyCLI.runExpectingSuccess(["pane", "hide", "--pane", second.uuidString])
        var topology = try XCTUnwrap(BattyCLI.waitForTopology { $0.pane(second)?.isHidden == true })
        XCTAssertEqual(topology.session(session.id)?.panes.count, 2, "a hidden Pane stays listed")
        BattyScreen.expectMatches(topology, in: app)
        XCTAssertTrue(waitFor({ self.frame(ofTerminalPane: first, in: app).width > fullFrame.width * 0.9 }, timeout: 10),
                      "the visible sibling did not take over the hidden Pane's space")
        // Hiding opens the Session's list of Panes in the Sidebar (#0258).
        let eye = BattyScreen.element("pane-eye-toggle.\(second.uuidString)", in: app)
        XCTAssertTrue(waitFor({ eye.exists && (eye.value as? String) == "hidden" }, timeout: 10), "the Sidebar does not show the Pane as hidden")

        // hide is idempotent.
        BattyCLI.runExpectingSuccess(["pane", "hide", "--pane", second.uuidString])

        // A Session's only visible Pane refuses to hide, and nothing changes.
        let refusedHide = BattyCLI.run(["pane", "hide", "--pane", first.uuidString])
        XCTAssertEqual(refusedHide.status, 4, "hiding the only visible Pane must exit 4: \(refusedHide.summary)")
        topology = try XCTUnwrap(BattyCLI.topology())
        XCTAssertEqual(topology.pane(first)?.isHidden, false)
        BattyScreen.expectMatches(topology, in: app)

        // show: the Pane returns with a non-zero frame and the space is shared again.
        BattyCLI.runExpectingSuccess(["pane", "show", second.uuidString])
        topology = try XCTUnwrap(BattyCLI.waitForTopology { $0.pane(second)?.isHidden == false })
        BattyScreen.expectMatches(topology, in: app)
        XCTAssertTrue(waitFor({ self.frame(ofTerminalPane: first, in: app).width < fullFrame.width * 0.75 }, timeout: 10))
        XCTAssertGreaterThan(frame(ofTerminalPane: second, in: app).width, 1)
        XCTAssertTrue(waitFor({ (eye.value as? String) == "visible" }, timeout: 10), "the Sidebar still shows the Pane as hidden")

        // close: the Pane's identifiers disappear and the sibling takes over.
        BattyCLI.runExpectingSuccess(["pane", "close", "--pane", second.uuidString])
        topology = try XCTUnwrap(BattyCLI.waitForTopology { $0.pane(second) == nil })
        XCTAssertEqual(topology.session(session.id)?.panes.count, 1)
        XCTAssertTrue(waitFor({ !BattyScreen.terminalPane(second, in: app).exists }, timeout: 10), "a closed Pane is still on screen")
        XCTAssertTrue(waitFor({ self.frame(ofTerminalPane: first, in: app).width > fullFrame.width * 0.9 }, timeout: 10))
        BattyScreen.expectMatches(topology, in: app)

        // The app's last Pane refuses to close, and nothing changes.
        let refusedClose = BattyCLI.run(["pane", "close", "--pane", first.uuidString])
        XCTAssertEqual(refusedClose.status, 4, "closing the app's last Pane must exit 4: \(refusedClose.summary)")
        topology = try XCTUnwrap(BattyCLI.topology())
        XCTAssertEqual(topology.session(session.id)?.panes.map(\.id), [first])
        BattyScreen.expectMatches(topology, in: app)
    }

    // MARK: - focus verbs

    @MainActor
    func testPaneFocusMovesTheFocusedPane() throws {
        let (app, _, initial) = try launch()
        defer { app.terminate() }

        let session = try XCTUnwrap(initial.selectedSession)
        let first = session.focusedPaneID
        let second = try splitTerminal("-h", of: first)
        XCTAssertTrue(BattyScreen.terminalPane(second, in: app).waitForExistence(timeout: 10))

        for target in [first, second, first] {
            BattyCLI.runExpectingSuccess(["pane", "focus", target.uuidString])
            let topology = try XCTUnwrap(BattyCLI.waitForTopology { $0.session(session.id)?.focusedPaneID == target })
            XCTAssertEqual(topology.pane(target)?.isFocused, true)
            let other = target == first ? second : first
            XCTAssertTrue(
                waitFor({
                    BattyScreen.terminalPane(target, in: app).label == "focused"
                        && BattyScreen.terminalPane(other, in: app).label == "unfocused"
                }, timeout: 10),
                "pane focus \(target) did not move the focused marker on screen"
            )
        }

        // Without --pane the focused Pane is split: the first, which is not
        // the one that was made last.
        let before = (first: frame(ofTerminalPane: first, in: app), second: frame(ofTerminalPane: second, in: app))
        let split = BattyCLI.runExpectingSuccess(["pane", "split", "-v"])
        let third = try XCTUnwrap(split.ids.last, "pane split printed no id: \(split.summary)")
        XCTAssertTrue(BattyScreen.terminalPane(third, in: app).waitForExistence(timeout: 10))
        XCTAssertTrue(waitFor({ self.frame(ofTerminalPane: first, in: app).height < before.first.height * 0.75 }, timeout: 10), "the focused Pane was not split")
        XCTAssertEqual(frame(ofTerminalPane: second, in: app).height, before.second.height, accuracy: 4, "another Pane was split")
    }

    @MainActor
    func testSessionFocusSelectsTheSessionRow() throws {
        let (app, _, initial) = try launch()
        defer { app.terminate() }

        let firstSession = try XCTUnwrap(initial.selectedSession)
        let project = try makeDirectory("focus-target-project")
        let created = BattyCLI.runExpectingSuccess(["new", project.path])
        let secondID = try XCTUnwrap(created.ids.first)
        let secondPaneID = try XCTUnwrap(created.ids.last)
        let topology = try XCTUnwrap(BattyCLI.waitForTopology { $0.session(secondID) != nil })
        let secondName = try XCTUnwrap(topology.session(secondID)?.name)

        func rowValue(_ name: String) -> String? { BattyUITestHarness.sessionRow(named: name, in: app).value as? String }

        for (target, targetName, otherName) in [(firstSession.id, firstSession.name, secondName), (secondID, secondName, firstSession.name)] {
            BattyCLI.runExpectingSuccess(["session", "focus", target.uuidString])
            let focused = try XCTUnwrap(BattyCLI.waitForTopology { $0.selectedSessionID == target })
            XCTAssertTrue(
                waitFor({ rowValue(targetName) == "selected" && rowValue(otherName) == "unselected" }, timeout: 10),
                "session focus did not move the Sidebar selection: \(targetName)=\(String(describing: rowValue(targetName))) \(otherName)=\(String(describing: rowValue(otherName)))"
            )
            BattyScreen.expectMatches(focused, in: app)

            let info = BattyCLI.runExpectingSuccess(["session", "info", "--json"])
            XCTAssertEqual(CLITopology(sessionInfoOutput: info.output)?.selectedSessionID, target, "session info without an id must report the selected Session: \(info.summary)")
        }

        let status = BattyCLI.runExpectingSuccess(["status", "--json"])
        let counts = try XCTUnwrap(CLITopology.jsonObject(in: status.output)?["status"] as? [String: Any], status.summary)
        XCTAssertEqual(["windowCount", "sessionCount", "tabCount"].map { counts[$0] as? Int }, [1, 2, 2], status.summary)

        // `pane focus` and `tab focus` bring their Session forward too.
        let secondTab = try XCTUnwrap(topology.session(secondID)?.pane(secondPaneID)?.activeTabID)
        for (arguments, targetName, otherName) in [
            (["pane", "focus", firstSession.focusedPaneID.uuidString], firstSession.name, secondName),
            (["tab", "focus", secondTab.uuidString], secondName, firstSession.name),
        ] {
            BattyCLI.runExpectingSuccess(arguments)
            XCTAssertTrue(
                waitFor({ rowValue(targetName) == "selected" && rowValue(otherName) == "unselected" }, timeout: 10),
                "batty \(arguments.joined(separator: " ")) did not select \(targetName)"
            )
        }
    }

    @MainActor
    func testTabFocusMovesTheActiveTabChip() throws {
        let (app, _, initial) = try launch()
        defer { app.terminate() }

        let session = try XCTUnwrap(initial.selectedSession)
        let pane = try XCTUnwrap(session.pane(session.focusedPaneID))
        let firstTab = pane.activeTabID

        app.typeKey("t", modifierFlags: [.command])
        let twoTabs = try XCTUnwrap(BattyCLI.waitForTopology { $0.pane(pane.id)?.tabIDs.count == 2 }, "Cmd-T did not add a Tab")
        let secondTab = try XCTUnwrap(twoTabs.pane(pane.id)?.tabIDs.first { $0 != firstTab })
        XCTAssertEqual(twoTabs.pane(pane.id)?.activeTabID, secondTab, "the new Tab should be active")

        struct Chip { let frame: CGRect; let value: String }
        func chips() -> [Chip] {
            BattyScreen.elements(withPrefix: "tab-chip.", in: app)
                .map { Chip(frame: $0.frame, value: $0.value as? String ?? "?") }
                .sorted { $0.frame.minX < $1.frame.minX }
        }
        // Both Tabs are titled "~", so their identifiers collide, and the
        // active chip's close button can surface under the chip's identifier
        // too. The chip for the first Tab is the leftmost match; an element
        // inside its frame is treated as that same chip, and an element
        // outside it (to the right) belongs to a later chip.
        func activeOutside(_ leftmost: Chip) -> Int {
            chips().filter { $0.value == "active" && !leftmost.frame.contains($0.frame) }.count
        }
        func diagnose(_ label: String) {
            let matched = BattyScreen.elements(withPrefix: "tab-chip.", in: app)
                .map { "type=\($0.elementType.rawValue) id=\($0.identifier) label=\($0.label) value=\($0.value as? String ?? "nil") frame=\($0.frame) hittable=\($0.isHittable)" }
            let bar = BattyScreen.elements(withPrefix: "tab-bar.\(pane.id.uuidString)", in: app).first?.debugDescription ?? "<no tab-bar element>"
            let attachment = XCTAttachment(string: "\(label)\n\(matched.joined(separator: "\n"))\n\n\(bar)\n\n\(app.debugDescription)")
            attachment.name = "tab-chip diagnostics: \(label)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }

        let settled = waitFor({
            guard let first = chips().first else { return false }
            return first.value == "inactive" && activeOutside(first) >= 1
        }, timeout: 10)
        if !settled { diagnose("after Cmd-T") }
        XCTAssertTrue(settled, "expected the first chip inactive with the active chip to its right, saw \(chips().map { "\($0.value)@\($0.frame)" })")

        BattyCLI.runExpectingSuccess(["tab", "focus", firstTab.uuidString])
        let refocused = try XCTUnwrap(BattyCLI.waitForTopology { $0.pane(pane.id)?.activeTabID == firstTab })
        XCTAssertEqual(refocused.pane(pane.id)?.tabIDs.first, firstTab)
        let flipped = waitFor({
            guard let first = chips().first else { return false }
            return first.value == "active" && activeOutside(first) == 0
        }, timeout: 10)
        if !flipped { diagnose("after tab focus") }
        XCTAssertTrue(flipped, "tab focus did not make the first chip the only active one: \(chips().map { "\($0.value)@\($0.frame)" })")
        BattyScreen.expectMatches(refocused, in: app)
    }

    /// The value of `"key" : "value"` in pretty-printed `--json` output.
    private func jsonString(_ key: String, in output: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: "\"\(key)\" : \"([^\"]+)\"") else { return nil }
        let range = NSRange(output.startIndex..., in: output)
        guard let match = regex.firstMatch(in: output, range: range), let value = Range(match.range(at: 1), in: output) else { return nil }
        return String(output[value])
    }

    /// A script that waits on a gate file, then exits 3.
    private func gatedExit3(_ name: String) throws -> (script: String, gate: String) {
        let gate = BattyUITestHarness.sentinelPath(named: "\(name)-gate")
        let script = try BattyCLI.makeScript(in: scratch, named: "\(name).sh", body: "while [ ! -e \(BattyCLI.shellQuoted(gate)) ]; do sleep 0.1; done; exit 3")
        return (script, gate)
    }

    // MARK: - pane output (#0711)

    /// `pane output --json` decoded: the reply object and its `lines`.
    private func paneOutput(_ target: [String], tail: Int? = nil) throws -> (result: CLIResult, reply: [String: Any], lines: [String]) {
        let result = BattyCLI.run(["pane", "output"] + target + (tail.map { ["--tail", String($0)] } ?? []) + ["--json"])
        XCTAssertEqual(result.status, 0, result.summary)
        let reply = try XCTUnwrap(CLITopology.jsonObject(in: result.output), "pane output --json was not JSON: \(result.summary)")
        let lines = try XCTUnwrap(reply["lines"] as? [String], "no lines: \(result.summary)")
        return (result, reply, lines)
    }

    /// The real `ghostty_surface_read_text` path on a held `-c` screen: the
    /// last lines come back without Ghostty's "Process exited" footer. The
    /// command also posts a notification of its own, which used to cost the
    /// exit report that `pane wait` needs (#1158).
    @MainActor
    func testPaneOutputReadsTheLastLinesOfAnExitedCommandPane() throws {
        let (app, _, initial) = try launch()
        defer { app.terminate() }
        let session = try XCTUnwrap(initial.selectedSession)
        let paneID = try splitTerminal("-h", of: session.focusedPaneID, extra: ["-c", #"printf "alpha\nbeta\ngamma\n"; printf "\033]9;Deploy finished\007"; exit 3"#]).uuidString

        let wait = BattyCLI.run(["pane", "wait", "--pane", paneID, "--timeout", "20"])
        XCTAssertEqual(wait.status, 9, wait.summary)
        XCTAssertTrue(wait.output.contains("command exited 3"), wait.summary)
        let state = BattyCLI.runExpectingSuccess(["pane", "state", "--pane", paneID])
        XCTAssertTrue(state.output.hasPrefix("exited 3 after "), state.summary)

        let read = try paneOutput(["--pane", paneID], tail: 2)
        XCTAssertEqual(read.lines, ["beta", "gamma"], read.result.summary)
        XCTAssertEqual(read.reply["state"] as? String, "exited", read.result.summary)
        XCTAssertEqual(read.reply["exitCode"] as? Int, 3, read.result.summary)
        XCTAssertFalse(read.result.output.contains("Process exited"), read.result.summary)

        // Ghostty writes the footer once the child is reaped, which can land
        // after the exit report that ended `pane wait`; keep reading for a
        // while so a footer that arrives late is seen and must be stripped.
        var late: CLIResult?
        let footerLeaked = waitFor({
            let again = BattyCLI.run(["pane", "output", "--pane", paneID, "--tail", "2"])
            late = again
            return again.status != 0 || again.lines != ["beta", "gamma"]
        }, timeout: 3)
        XCTAssertFalse(footerLeaked, "a later read differed: \(late?.summary ?? "<none>")")
    }

    @MainActor
    func testPaneOutputReadsScrollbackBeyondTheVisibleScreen() throws {
        let (app, _, initial) = try launch()
        defer { app.terminate() }
        let session = try XCTUnwrap(initial.selectedSession)
        let paneID = try splitTerminal("-h", of: session.focusedPaneID, extra: ["-c", "seq 1 500"]).uuidString

        let wait = BattyCLI.run(["pane", "wait", "--pane", paneID, "--timeout", "20"])
        XCTAssertEqual(wait.status, 0, wait.summary)

        let read = try paneOutput(["--pane", paneID], tail: 300)
        XCTAssertEqual(read.lines, (201 ... 500).map(String.init), "first \(read.lines.first ?? "-"), last \(read.lines.last ?? "-"), count \(read.lines.count)")
        XCTAssertEqual(read.reply["truncated"] as? Bool ?? false, false, read.result.summary)
    }

    @MainActor
    func testPaneOutputReadsATabOpenedWithoutACommand() throws {
        let (app, _, initial) = try launch()
        defer { app.terminate() }
        let session = try XCTUnwrap(initial.selectedSession)
        let pane = try XCTUnwrap(session.pane(session.focusedPaneID))

        // The Tab that the user opened is refused, by its Pane and by its id.
        let byPane = BattyCLI.run(["pane", "output", "--pane", pane.id.uuidString])
        XCTAssertEqual(byPane.status, 4, byPane.summary)
        XCTAssertTrue(byPane.output.contains("has no tab known to be opened with batty"), byPane.summary)
        let byTab = BattyCLI.run(["pane", "output", "--tab", pane.activeTabID.uuidString])
        XCTAssertEqual(byTab.status, 4, byTab.summary)
        XCTAssertTrue(byTab.output.contains("isn't known to be opened with batty"), byTab.summary)

        let created = BattyCLI.runExpectingSuccess(["tab", "new", "--pane", pane.id.uuidString, "--json"])
        let tabID = try XCTUnwrap(jsonString("tabID", in: created.output), created.summary)
        XCTAssertNotNil(BattyCLI.waitForTopology { $0.pane(pane.id)?.activeTabID.uuidString == tabID }, "the new Tab did not become active")

        let terminal = BattyScreen.terminalPane(pane.id, in: app)
        XCTAssertTrue(terminal.waitForExistence(timeout: 5))
        terminal.click()
        app.typeText("echo typed-in-agent-tab\n")

        var last: CLIResult?
        let seen = waitFor({
            let read = BattyCLI.run(["pane", "output", "--tab", tabID])
            last = read
            return read.status == 0 && read.lines.contains("typed-in-agent-tab")
        }, timeout: 15)
        XCTAssertTrue(seen, "the typed command's output was not read: \(last?.summary ?? "<none>")")

        let read = try paneOutput(["--tab", tabID])
        XCTAssertEqual(read.reply["state"] as? String, "none", read.result.summary)
        XCTAssertNil(read.reply["exitCode"], read.result.summary)
    }

    @MainActor
    func testPaneOutputReadsAWaitTabAfterItsCommandExits() throws {
        let (app, _, initial) = try launch(extraArguments: ["-co.sstools.Batty.defaultShell", "/bin/zsh"])
        defer { app.terminate() }
        let session = try XCTUnwrap(initial.selectedSession)
        let pane = try XCTUnwrap(session.pane(session.focusedPaneID))

        let tab = BattyCLI.run(["tab", "new", "--pane", pane.id.uuidString, "-c", "echo before-exit", "--wait", "--timeout", "60", "--json"])
        XCTAssertEqual(tab.status, 0, tab.summary)
        let tabID = try XCTUnwrap(jsonString("tabID", in: tab.output), tab.summary)

        let read = try paneOutput(["--tab", tabID])
        XCTAssertTrue(read.lines.contains("before-exit"), read.result.summary)
        XCTAssertEqual(read.reply["state"] as? String, "exited", read.result.summary)
        XCTAssertEqual(read.reply["exitCode"] as? Int, 0, read.result.summary)
    }

    // MARK: - --wait (#0668)

    @MainActor
    func testCommandWaitReportsTheCommandsExitStatus() throws {
        let (app, _, initial) = try launch(extraArguments: ["-co.sstools.Batty.defaultShell", "/bin/zsh"])
        defer { app.terminate() }

        let session = try XCTUnwrap(initial.selectedSession)
        let pane = try XCTUnwrap(session.pane(session.focusedPaneID))

        let succeeded = BattyCLI.run(["tab", "new", "--pane", pane.id.uuidString, "-c", "true", "--wait", "--timeout", "60", "--json"])
        XCTAssertEqual(succeeded.status, 0, succeeded.summary)
        XCTAssertTrue(succeeded.output.contains(#""exitCode" : 0"#), succeeded.summary)
        XCTAssertTrue(succeeded.output.contains(#""waitResult" : "exited""#), succeeded.summary)

        let failed = BattyCLI.run(["tab", "new", "--pane", pane.id.uuidString, "-c", "sh -c 'exit 3'", "--wait", "--timeout", "60", "--json"])
        XCTAssertEqual(failed.status, 9, failed.summary)
        XCTAssertTrue(failed.output.contains(#""exitCode" : 3"#), failed.summary)
        XCTAssertTrue(failed.output.contains("command exited 3"), failed.summary)

        let afterTabs = try XCTUnwrap(BattyCLI.topology()?.pane(pane.id)?.tabIDs.count)
        XCTAssertEqual(afterTabs, pane.tabIDs.count + 2, "the waited Tabs should stay open at a shell prompt")

        let split = BattyCLI.run(["pane", "split", "--pane", pane.id.uuidString, "-c", "true", "--wait", "--timeout", "60", "--json"])
        XCTAssertEqual(split.status, 0, split.summary)
        XCTAssertTrue(split.output.contains(#""paneID""#), split.summary)
        XCTAssertTrue(split.output.contains(#""tabID""#), split.summary)

        // A wait that timed out leaves the command running, and `pane wait`
        // takes it up again (#0710).
        let (script, gate) = try gatedExit3("resume-wait")
        let timedOut = BattyCLI.run(["pane", "split", "--pane", pane.id.uuidString, "-c", script, "--wait", "--timeout", "1", "--json"])
        XCTAssertEqual(timedOut.status, 10, timedOut.summary)
        XCTAssertTrue(timedOut.output.contains(#""waitResult" : "timedOut""#), timedOut.summary)
        let paneID = try XCTUnwrap(jsonString("paneID", in: timedOut.output), timedOut.summary)
        XCTAssertTrue(waitFor({ BattyCLI.run(["pane", "state", "--pane", paneID]).output.hasPrefix("running since ") }, timeout: 10), "pane state does not say that the command runs")
        XCTAssertTrue(FileManager.default.createFile(atPath: gate, contents: nil))
        let resumed = BattyCLI.run(["pane", "wait", "--pane", paneID, "--timeout", "20", "--json"])
        XCTAssertEqual(resumed.status, 9, resumed.summary)
        XCTAssertTrue(resumed.output.contains(#""exitCode" : 3"#), resumed.summary)
        XCTAssertTrue(resumed.output.contains(#""waitResult" : "exited""#), resumed.summary)
    }

    @MainActor
    func testCommandWaitThatCallsExitReportsItsStatusAndKeepsTheTab() throws {
        let (app, _, initial) = try launch(extraArguments: ["-co.sstools.Batty.defaultShell", "/bin/zsh"])
        defer { app.terminate() }

        let session = try XCTUnwrap(initial.selectedSession)
        let pane = try XCTUnwrap(session.pane(session.focusedPaneID))

        let tab = BattyCLI.run(["tab", "new", "--pane", pane.id.uuidString, "-c", "echo hi; exit 3", "--wait", "--timeout", "60", "--json"])
        XCTAssertEqual(tab.status, 9, tab.summary)
        XCTAssertTrue(tab.output.contains(#""exitCode" : 3"#), tab.summary)
        XCTAssertTrue(tab.output.contains(#""waitResult" : "exited""#), tab.summary)
        XCTAssertEqual(BattyCLI.topology()?.pane(pane.id)?.tabIDs.count, pane.tabIDs.count + 1, "exit should end only the subshell")

        let tabID = try XCTUnwrap(tab.output.firstMatch(of: /"tabID" : "([0-9A-Fa-f-]{36})"/)?.1, tab.summary)
        let state = BattyCLI.run(["pane", "state", "--tab", String(tabID), "--json"])
        XCTAssertEqual(state.status, 0, state.summary)
        XCTAssertTrue(state.output.contains(#""command" : "echo hi; exit 3""#), state.summary)

        let hash = BattyCLI.run(["tab", "new", "--pane", pane.id.uuidString, "-c", ##"[ "#" = "#" ] && exit 6"##, "--wait", "--timeout", "60", "--json"])
        XCTAssertEqual(hash.status, 9, hash.summary)
        XCTAssertTrue(hash.output.contains(#""exitCode" : 6"#), "a line with # types its ) on a second line: \(hash.summary)")
        XCTAssertEqual(BattyCLI.topology()?.pane(pane.id)?.tabIDs.count, pane.tabIDs.count + 2, hash.summary)

        let split = BattyCLI.run(["pane", "split", "--pane", pane.id.uuidString, "-c", "exit 2", "--wait", "--timeout", "60", "--json"])
        XCTAssertEqual(split.status, 9, split.summary)
        XCTAssertTrue(split.output.contains(#""exitCode" : 2"#), split.summary)
    }

    /// Run with no `BATTY_*` environment (as the relay does), `id` has no
    /// Pane to report; run inside a Pane it reports that Pane's ids. The
    /// default shell is `/bin/sh`, which `--wait` refuses.
    @MainActor
    func testIDReportsThePaneItRunsIn() throws {
        let (app, appURL, initial) = try launch(extraArguments: ["-co.sstools.Batty.defaultShell", "/bin/sh"])
        defer { app.terminate() }

        let outside = BattyCLI.run(["id"])
        XCTAssertEqual(outside.status, 1, "id with no BATTY_* environment must exit 1: \(outside.summary)")

        let session = try XCTUnwrap(initial.selectedSession)
        let refused = BattyCLI.run(["pane", "split", "--pane", session.focusedPaneID.uuidString, "-c", "true", "--wait"])
        XCTAssertEqual(refused.status, 4, refused.summary)
        XCTAssertTrue(refused.output.contains("shell integration"), refused.summary)
        XCTAssertEqual(BattyCLI.topology()?.session(session.id)?.panes.count, session.panes.count, "a refused --wait made a Pane")
        let refusedTab = BattyCLI.run(["tab", "new", "--pane", session.focusedPaneID.uuidString, "-c", "true", "--wait"])
        XCTAssertEqual(refusedTab.status, 4, refusedTab.summary)
        XCTAssertEqual(BattyCLI.topology()?.pane(session.focusedPaneID)?.tabIDs.count, 1, "a refused --wait made a Tab")
        let sentinel = BattyUITestHarness.sentinelPath(named: "id-json")
        let script = try BattyCLI.makeScript(
            in: scratch,
            named: "run-id.sh",
            body: "\(BattyCLI.shellQuoted(BattyCLI.embeddedCLIPath(in: appURL))) id --json > \(BattyCLI.shellQuoted(sentinel)) 2>&1"
        )
        // The ids have to survive the startup files of the usual login shell.
        let command = "/bin/zsh -l -i -c \(BattyCLI.shellQuoted(script))"
        let pane = try splitTerminal("-h", of: session.focusedPaneID, extra: ["--command", command])
        XCTAssertTrue(BattyUITestHarness.waitForFile(at: sentinel, timeout: 20), "the in-Pane command never wrote its output")
        let reported = try XCTUnwrap(
            waitForNonEmptyFile(sentinel).flatMap { CLITopology.jsonObject(in: $0) },
            "id --json inside a Pane was not JSON: \(BattyCLI.readTrimmed(sentinel) ?? "<unreadable>")"
        )
        XCTAssertEqual((reported["paneID"] as? String).flatMap(UUID.init(uuidString:)), pane)
        XCTAssertEqual((reported["sessionID"] as? String).flatMap(UUID.init(uuidString:)), session.id)
    }

    private func waitForNonEmptyFile(_ path: String) -> String? {
        var text: String?
        BattyUITestHarness.waitFor({
            guard let contents = BattyCLI.readTrimmed(path), contents.contains("}") else { return false }
            text = contents
            return true
        }, timeout: 15)
        return text
    }
}
