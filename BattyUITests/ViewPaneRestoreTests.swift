// ViewPaneRestoreTests.swift

import XCTest

/// With Keep terminals running on, Git Status, Process Status and System
/// Metrics Panes come back after a quit and relaunch.
nonisolated final class ViewPaneRestoreTests: XCTestCase {
    private static let keepTerminalsRunning = [BattyUITestHarness.keepTerminalsRunningKeyArgument, "YES"]

    private static let views: [(title: String, identifiers: [String])] = [
        ("Git Status", ["git-status.snapshot", "git-status.not-a-repo"]),
        ("Process Status", ["process-status-view"]),
        ("System Metrics", ["system-metrics-pane"]),
    ]

    /// Each test has its own layout file; `sweepSentinels` removes the folder.
    private var scratch: URL!

    private var layoutFile: URL { scratch.appending(path: "terminal-layout.json") }

    @MainActor
    private func launch() -> XCUIApplication {
        BattyUITestHarness.launchBatty(
            script: [],
            extraEnvironment: [BattyUITestHarness.layoutFileEnvVar: layoutFile.path],
            extraArguments: Self.keepTerminalsRunning
        )
    }

    override func setUpWithError() throws {
        continueAfterFailure = false
        BattyUITestHarness.sweepSentinels()
        scratch = try BattyCLI.makeScratchDirectory()
    }

    override func tearDownWithError() throws {
        BattyUITestHarness.sweepSentinels()
    }

    @MainActor
    private func openFromPaneMenu(_ title: String, in app: XCUIApplication) {
        let paneMenu = app.menuBars.firstMatch.menuBarItems["Pane"]
        paneMenu.click()
        let item = paneMenu.menus.firstMatch.children(matching: .menuItem)[title]
        XCTAssertTrue(item.waitForExistence(timeout: 3), "Pane menu has no top-level \(title) item")
        item.click()
    }

    @MainActor
    private func assertEveryViewShows(in app: XCUIApplication, _ moment: String) {
        for entry in Self.views {
            let rendered = app.descendants(matching: .any)
                .matching(NSPredicate(format: "identifier IN %@", entry.identifiers))
                .firstMatch
            XCTAssertTrue(rendered.waitForExistence(timeout: 20), "\(entry.title) is not shown \(moment)")
        }
        XCTAssertEqual(
            BattyScreen.identifiers(withPrefix: "pane-close-button.", in: app).count,
            Self.views.count,
            "expected exactly one view Pane per kind \(moment)"
        )
    }

    @MainActor
    func testViewPanesComeBackAfterQuitWithKeepTerminalsRunning() throws {
        let app = launch()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10), "Batty did not open a window")
        for entry in Self.views {
            openFromPaneMenu(entry.title, in: app)
        }
        assertEveryViewShows(in: app, "after opening them")

        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 20), "Cmd-Q did not quit Batty")

        let relaunched = launch()
        defer { relaunched.terminate() }
        XCTAssertTrue(relaunched.windows.firstMatch.waitForExistence(timeout: 10), "Batty did not open a window after relaunch")
        assertEveryViewShows(in: relaunched, "after the relaunch")
    }

    /// Set-aside copies of a layout Batty couldn't read in full.
    private func setAsideFiles() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: scratch.path).filter { $0.hasPrefix("terminal-layout.unreadable-") }
    }

    @MainActor
    private func launchConnected() throws -> (XCUIApplication, CLITopology) {
        let app = launch()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10), "Batty did not open a window")
        return (app, try BattyCLI.connect(to: app, from: type(of: self)).topology)
    }

    @MainActor
    private func quit(_ app: XCUIApplication) {
        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 20), "Cmd-Q did not quit Batty")
    }

    @MainActor
    func testOneBadValueInTheLayoutKeepsEverySession() throws {
        let (app, first) = try launchConnected()
        let second = try BattyCLI.newSession(at: scratch).session.id
        let ids = [try XCTUnwrap(first.sessions.first?.id), second]
        for (id, name) in zip(ids, ["First Work", "Second Work"]) {
            BattyCLI.runExpectingSuccess(["session", "rename", name, "--session", id.uuidString])
        }
        quit(app)

        let saved = try String(contentsOf: layoutFile, encoding: .utf8)
        let range = try XCTUnwrap(saved.range(of: "\"colorIndex\":"))
        try saved.replacingCharacters(in: range, with: "\"colorIndex\":null,\"x\":").write(to: layoutFile, atomically: false, encoding: .utf8)

        let (relaunched, restored) = try launchConnected()
        defer { relaunched.terminate() }
        // The helper may hold terminals of earlier tests, which come back in
        // Sessions of their own.
        let ours = restored.sessions.filter { ids.contains($0.id) }
        XCTAssertEqual(ours.map(\.id), ids)
        XCTAssertEqual(ours.map(\.name), ["First Work", "Second Work"])
        XCTAssertTrue(BattyUITestHarness.waitFor({ (try? self.setAsideFiles().count) == 1 }, timeout: 15), "the damaged file was not kept")
    }

    @MainActor
    func testAnAgentsTabStaysReadableAfterARelaunch() throws {
        let (app, first) = try launchConnected()
        let pane = try XCTUnwrap(first.selectedSession?.panes.first)
        let created = BattyCLI.runExpectingSuccess(["tab", "new", "--pane", pane.id.uuidString, "--json"])
        let agentTab = try XCTUnwrap(CLITopology.jsonObject(in: created.output)?["tabID"] as? String, created.summary)
        XCTAssertNotNil(BattyCLI.waitForTopology { $0.pane(pane.id)?.activeTabID.uuidString == agentTab }, "the new Tab did not become active")
        quit(app)

        let (relaunched, restored) = try launchConnected()
        defer { relaunched.terminate() }
        XCTAssertEqual(restored.pane(pane.id)?.activeTabID.uuidString, agentTab)
        var last: CLIResult?
        let readable = BattyUITestHarness.waitFor({
            last = BattyCLI.run(["pane", "output", "--tab", agentTab])
            return last?.status == 0
        }, timeout: 20)
        XCTAssertTrue(readable, "the agent's Tab can't be read: \(last?.summary ?? "<none>")")

        let users = BattyCLI.run(["pane", "output", "--tab", pane.activeTabID.uuidString])
        XCTAssertEqual(users.status, 4, users.summary)
        XCTAssertTrue(users.output.contains("isn't known to be opened with batty"), users.summary)
    }

    /// One command runs on and one ends while the app is closed; neither Tab
    /// is in front after the relaunch.
    @MainActor
    func testACommandIsStillKnownAfterARelaunch() throws {
        let end = scratch.appending(path: "end")
        let (app, first) = try launchConnected()
        let pane = try XCTUnwrap(first.selectedSession?.panes.first)
        func open(_ command: String) throws -> String {
            let created = BattyCLI.runExpectingSuccess(["tab", "new", "--pane", pane.id.uuidString, "--json", "-c", command])
            return try XCTUnwrap(CLITopology.jsonObject(in: created.output)?["tabID"] as? String, created.summary)
        }
        func waitForState(_ tab: String, _ prefix: String) {
            var last: CLIResult?
            let matched = BattyUITestHarness.waitFor({
                last = BattyCLI.run(["pane", "state", "--tab", tab])
                return last?.output.hasPrefix(prefix) == true
            }, timeout: 20)
            XCTAssertTrue(matched, "expected \(prefix): \(last?.summary ?? "<none>")")
        }
        let long = try open("sleep 600")
        let ending = try open("while [ ! -e '\(end.path)' ]; do sleep 0.2; done; exit 7")
        waitForState(long, "running since")
        waitForState(ending, "running since")
        BattyCLI.runExpectingSuccess(["tab", "focus", pane.activeTabID.uuidString])
        quit(app)
        XCTAssertTrue(FileManager.default.createFile(atPath: end.path, contents: nil))

        let (relaunched, _) = try launchConnected()
        defer { relaunched.terminate() }
        waitForState(ending, "exited 7")
        waitForState(long, "running since")
        let waited = BattyCLI.run(["pane", "wait", "--tab", ending])
        XCTAssertEqual(waited.status, 9, waited.summary)
    }

    /// The program switches to its own screen, so what was printed before it
    /// shows again only once it ends.
    @MainActor
    func testTheOutputBeforeAFullScreenProgramIsBackAfterARelaunch() throws {
        let script = scratch.appending(path: "program.sh")
        let end = scratch.appending(path: "end")
        try """
        seq -f 'log-%g.' 1 200
        printf '\\033[?1049h\\033[HFULL-SCREEN'
        while [ ! -e '\(end.path)' ]; do sleep 0.2; done
        printf '\\033[?1049lENDED\\n'
        sleep 600
        """.write(to: script, atomically: true, encoding: .utf8)

        let (app, first) = try launchConnected()
        let pane = try XCTUnwrap(first.selectedSession?.panes.first)
        let created = BattyCLI.runExpectingSuccess(["tab", "new", "--pane", pane.id.uuidString, "--json", "-c", "/bin/sh '\(script.path)'"])
        let tab = try XCTUnwrap(CLITopology.jsonObject(in: created.output)?["tabID"] as? String, created.summary)
        waitForOutput(of: tab, "before the quit") { $0.contains("FULL-SCREEN") }
        quit(app)

        let (relaunched, _) = try launchConnected()
        defer { relaunched.terminate() }
        waitForOutput(of: tab, "after the relaunch") { $0.contains("FULL-SCREEN") && !$0.contains { $0.hasPrefix("log-") } }
        XCTAssertTrue(FileManager.default.createFile(atPath: end.path, contents: nil))
        let expected = (1 ... 200).map { "log-\($0)." } + ["ENDED"]
        waitForOutput(of: tab, "after the program ended") { $0.filter { $0.hasPrefix("log-") || $0 == "ENDED" } == expected }
    }

    @MainActor
    private func waitForOutput(of tab: String, _ moment: String, _ predicate: @escaping ([String]) -> Bool) {
        var last: CLIResult?
        let matched = BattyUITestHarness.waitFor({
            last = BattyCLI.run(["pane", "output", "--tab", tab, "--tail", "400"])
            return last.map { $0.status == 0 && predicate($0.lines) } ?? false
        }, timeout: 20)
        XCTAssertTrue(matched, "wrong text \(moment): \(last?.summary ?? "<none>")")
    }

    @MainActor
    func testADamagedLayoutFileOpensAWorkingWindowAndIsKept() throws {
        try "x".write(to: layoutFile, atomically: false, encoding: .utf8)
        let (app, topology) = try launchConnected()
        defer { app.terminate() }
        XCTAssertFalse(topology.sessions.isEmpty)
        XCTAssertTrue(topology.sessions.contains { $0.panes.map(\.kind) == ["terminal"] }, "no terminal Pane to work in")
        XCTAssertTrue(BattyUITestHarness.waitFor({ (try? self.setAsideFiles().count) == 1 }, timeout: 15), "the damaged file was not kept")
    }
}
