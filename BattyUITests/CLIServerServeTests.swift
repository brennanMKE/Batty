// CLIServerServeTests.swift

import XCTest

/// `batty server serve` against the real app (#0649). The server
/// runs inside Batty, so the sandboxed runner never binds a socket.
nonisolated final class CLIServerServeTests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
        BattyUITestHarness.sweepSentinels()
    }

    override func tearDownWithError() throws {
        BattyUITestHarness.sweepSentinels()
    }

    // MARK: - Helpers

    @MainActor
    private func launch(extraEnvironment: [String: String] = [:]) throws -> (app: XCUIApplication, session: CLITopology.Session) {
        let app = extraEnvironment.isEmpty
            ? BattyUITestHarness.launchBatty()
            : BattyUITestHarness.launchBatty(script: [], extraEnvironment: extraEnvironment)
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10), "Batty did not open a window")
        let (_, initial) = try BattyCLI.connect(to: app, from: CLIServerServeTests.self)
        return (app, try XCTUnwrap(initial.selectedSession))
    }

    private func site(heading: String = "Batty preview fixture one") throws -> URL {
        let scratch = try BattyCLI.makeScratchDirectory()
        let root = scratch.appending(path: "site")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try page(heading).write(to: root.appending(path: "index.html"), atomically: true, encoding: .utf8)
        return root
    }

    private func page(_ heading: String) -> String {
        "<!doctype html><html><head><title>fixture</title></head><body><h1>\(heading)</h1></body></html>\n"
    }

    private func serve(_ root: URL, from pane: UUID, _ extra: [String] = []) -> CLIResult {
        BattyCLI.run(["server", "serve", root.path, "--pane", pane.uuidString, "--json"] + extra)
    }

    private func reply(_ result: CLIResult) throws -> [String: Any] {
        try XCTUnwrap(CLITopology.jsonObject(in: result.output), "no JSON reply: \(result.summary)")
    }

    @MainActor
    private func text(of element: XCUIElement) -> String {
        let label = element.label
        return label.isEmpty ? (element.value as? String ?? "") : label
    }

    // MARK: - Tests

    @MainActor
    func testServeListsTheFolderInServers() throws {
        let (app, session) = try launch(extraEnvironment: ["BATTY_UI_TEST_FAKE_PHOTON": "absent"])
        defer { app.terminate() }
        let root = try site()
        let refused = serve(root, from: session.focusedPaneID, ["--engine", "photon"])
        XCTAssertNotEqual(refused.status, 0, refused.summary)
        XCTAssertTrue(refused.summary.contains("isn't installed"), refused.summary)
        let result = serve(root, from: session.focusedPaneID)
        XCTAssertEqual(result.status, 0, result.summary)
        let json = try reply(result)
        let serverID = try XCTUnwrap((json["serverID"] as? String).flatMap(UUID.init(uuidString:)))
        XCTAssertTrue((json["url"] as? String)?.hasPrefix("http://127.0.0.1:") == true)
        XCTAssertEqual(BattyCLI.topology()?.session(session.id)?.panes.count, session.panes.count, "serve opened a Pane")
        let button = BattyScreen.element("toolbar.servers", in: app)
        XCTAssertTrue(button.waitForExistence(timeout: 10), "no Servers toolbar button while serving")
        button.click()
        let row = BattyScreen.element("servers.row.\(serverID.uuidString)", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertTrue(row.descendants(matching: .any).matching(NSPredicate(format: "label == 'site' OR value == 'site'")).firstMatch.waitForExistence(timeout: 5), "the row is not named after the folder")
        let state = row.descendants(matching: .any).matching(identifier: "servers.state").firstMatch
        XCTAssertTrue(BattyUITestHarness.waitFor({ self.text(of: state) == "Serving" }, timeout: 15), "state reads \(text(of: state))")
        app.typeKey(.escape, modifierFlags: [])

        // The port is free again as soon as `server stop` returns.
        let url = try XCTUnwrap(json["url"] as? String)
        let port = try XCTUnwrap(URLComponents(string: url)?.port)
        BattyCLI.runExpectingSuccess(["server", "stop", serverID.uuidString])
        let again = serve(root, from: session.focusedPaneID, ["--port", String(port)])
        XCTAssertEqual(again.status, 0, again.summary)
        XCTAssertEqual(try reply(again)["url"] as? String, url)
        if let id = try reply(again)["serverID"] as? String { _ = BattyCLI.run(["server", "stop", id]) }
    }

    // MARK: - Engines (#0693)

    @MainActor
    func testServeUsesPhotonWhenPresentAndOpensATerminalPane() throws {
        let (app, session) = try launch(extraEnvironment: ["BATTY_UI_TEST_FAKE_PHOTON": "present"])
        defer { app.terminate() }
        let builtin = serve(try site(), from: session.focusedPaneID, ["--engine", "builtin"])
        XCTAssertEqual(builtin.status, 0, builtin.summary)
        let builtinJSON = try reply(builtin)
        XCTAssertEqual(builtinJSON["kind"] as? String, "static")
        XCTAssertNil(builtinJSON["terminalPaneID"] as? String)
        XCTAssertEqual(BattyCLI.topology()?.session(session.id)?.panes.count, session.panes.count, "a built-in serve opened a Pane")
        if let id = builtinJSON["serverID"] as? String { BattyCLI.runExpectingSuccess(["server", "stop", id]) }

        let result = serve(try site(), from: session.focusedPaneID)
        XCTAssertEqual(result.status, 0, result.summary)
        let json = try reply(result)
        XCTAssertEqual(json["kind"] as? String, "photon")
        XCTAssertEqual(json["engine"] as? String, "photon")
        XCTAssertNotNil(json["terminalPaneID"] as? String, "a photon serve has no terminal Pane")
        XCTAssertGreaterThan(BattyCLI.topology()?.session(session.id)?.panes.count ?? 0, session.panes.count, "photon serve opened no Pane")
        XCTAssertTrue(BattyScreen.element("toolbar.servers", in: app).waitForExistence(timeout: 10), "no Servers toolbar button while serving")
        if let id = json["serverID"] as? String { _ = BattyCLI.run(["server", "stop", id]) }
    }
}
