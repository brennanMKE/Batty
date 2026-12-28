// RemoteRequestProjectTests.swift

import XCTest

/// `batty project create --from-session` in a remote terminal: saved at once, without a question
/// and without the Project Editor, and the Sidebar shows the Project's name.
nonisolated final class RemoteRequestProjectTests: RemoteRequestUITestCase {
    private static let project: [String: any Sendable] = [
        "from-session": true, "name": "Remote Site", "color": "teal", "remote": server, "remote-root": "/srv/uitest", "opens-on": "remote",
    ]

    @MainActor
    func testCreateSavesTheSessionWithoutAQuestion() throws {
        let app = try launchWithAskingTab()
        defer { app.terminate() }

        let answer = try requests.waitForAnswer(to: requests.ask("project.create", Self.project))
        assertStatus("ok", of: answer)
        let result = try XCTUnwrap(answer["result"] as? [String: Any], "\(answer)")
        XCTAssertEqual(result["created"] as? Bool, true, "\(result)")
        XCTAssertEqual(result["name"] as? String, "Remote Site", "\(result)")
        XCTAssertEqual(result["color"] as? String, "teal", "\(result)")
        XCTAssertEqual(result["remote"] as? String, Self.server, "\(result)")

        let stored = try XCTUnwrap(ProjectFixture.read(storeFile)?.first)
        XCTAssertEqual(ProjectFixture.names(in: storeFile), ["Remote Site"])
        XCTAssertEqual((stored["remote"] as? [String: Any])?["rootPath"] as? String, "/srv/uitest", "\(stored)")
        XCTAssertTrue(BattyUITestHarness.sessionRow(named: "Remote Site", in: app).waitForExistence(timeout: 10), "the Sidebar doesn't show the Project's name")
        XCTAssertFalse(isMarked(app), "a save shows a bubble")
        XCTAssertFalse(editorWindow(in: app).exists, "a save opened the Project Editor")
        keepScreenshot("project")
    }
}
