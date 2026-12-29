// RemoteRequestProjectTests.swift

import XCTest

/// `batty project create --from-session` in a remote terminal: saved at once, without a question
/// and without the Project Editor. The Session becomes the new Project's, and the Sidebar shows its
/// name, only when all of its terminals are on the server (#1345).
nonisolated final class RemoteRequestProjectTests: RemoteRequestUITestCase {
    @MainActor
    private func create(_ name: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) throws -> [String: Any] {
        let answer = try requests.waitForAnswer(to: requests.ask("project.create", [
            "from-session": true, "name": name, "color": "teal", "remote-root": "/srv/uitest",
        ]), file: file, line: line)
        assertStatus("ok", of: answer, file: file, line: line)
        let result = try XCTUnwrap(answer["result"] as? [String: Any], "\(answer)", file: file, line: line)
        XCTAssertEqual(result["created"] as? Bool, true, "\(result)", file: file, line: line)
        XCTAssertEqual(result["name"] as? String, name, "\(result)", file: file, line: line)
        XCTAssertEqual(result["color"] as? String, "teal", "\(result)", file: file, line: line)

        let stored = try XCTUnwrap(ProjectFixture.read(storeFile)?.first { $0["name"] as? String == name }, "\(name) isn't stored", file: file, line: line)
        XCTAssertEqual(stored["rootPath"] as? String, "/srv/uitest", "\(stored)", file: file, line: line)
        XCTAssertNil(stored["remote"], "\(stored)", file: file, line: line)
        XCTAssertEqual((stored["hosts"] as? [String: Any])?.count, 1, "\(stored)", file: file, line: line)
        XCTAssertFalse(editorWindow(in: app).exists, "a save opened the Project Editor", file: file, line: line)
        return result
    }

    private func saysATabWasLeftOut(_ result: [String: Any]) -> Bool {
        (result["warnings"] as? [String] ?? []).contains { $0.hasPrefix("1 Tab of this Session isn't on \(Self.server), so it was left out") }
    }

    @MainActor
    func testCreateSavesTheSessionWithoutAQuestion() throws {
        let app = try launchWithAskingTab()
        defer { app.terminate() }
        let session = try XCTUnwrap(BattyCLI.topology()?.selectedSession)
        let pane = try XCTUnwrap(session.pane(session.focusedPaneID))
        let localTabs = pane.tabIDs.filter { $0 != pane.activeTabID }
        XCTAssertEqual(localTabs.count, 1, "the Session doesn't have one Tab beside the asking one")

        // With the Tab of this Mac the Session stays as it is.
        let mixed = try create("Mixed Site", in: app)
        XCTAssertTrue(saysATabWasLeftOut(mixed), "\(mixed)")
        XCTAssertEqual(ProjectFixture.names(in: storeFile), ["Mixed Site"])
        XCTAssertEqual(BattyCLI.topology()?.session(session.id)?.name, session.name, "the Session took the Project's name")
        XCTAssertTrue(BattyUITestHarness.sessionRow(named: session.name, in: app).exists, "the Sidebar doesn't show the Session's own name")
        XCTAssertFalse(BattyUITestHarness.sessionRow(named: "Mixed Site", in: app).exists, "the Sidebar shows the Project's name")

        // With only the server's terminal it becomes the Project's.
        BattyCLI.runExpectingSuccess(["tab", "close", "--tab", try XCTUnwrap(localTabs.first).uuidString])
        XCTAssertNotNil(BattyCLI.waitForTopology { $0.session(session.id)?.pane(pane.id)?.tabIDs.count == 1 }, "the Tab of this Mac didn't close")
        let remote = try create("Remote Site", in: app)
        XCTAssertFalse(saysATabWasLeftOut(remote), "\(remote)")
        XCTAssertEqual(Set(ProjectFixture.names(in: storeFile)), ["Mixed Site", "Remote Site"])
        XCTAssertTrue(BattyUITestHarness.sessionRow(named: "Remote Site", in: app).waitForExistence(timeout: 10), "the Sidebar doesn't show the Project's name")
        XCTAssertEqual(BattyCLI.topology()?.session(session.id)?.name, "Remote Site")
        XCTAssertFalse(editorWindow(in: app).exists, "a save opened the Project Editor")
        keepScreenshot("project")
    }
}
