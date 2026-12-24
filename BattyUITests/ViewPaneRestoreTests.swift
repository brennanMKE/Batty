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
