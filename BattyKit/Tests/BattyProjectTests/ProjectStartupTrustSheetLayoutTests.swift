// ProjectStartupTrustSheetLayoutTests.swift

import SwiftUI
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

@MainActor
struct ProjectStartupTrustSheetLayoutTests {
    /// One path that can break at spaces, and one name that can't.
    nonisolated static let folders = [
        "~/Developer/" + String(repeating: "customer support website/", count: 7) + "web",
        "~/" + String(repeating: "customersupportwebsite", count: 8),
    ]

    @Test(arguments: folders)
    func aLongFolderWrapsAndIsNeverCut(folder: String) async throws {
        let request = ProjectStartupTrustRequest(
            id: UUID(), openID: UUID(), projectID: UUID(), projectName: "App", commandsHash: "x",
            rows: [ProjectStartupCommandRow(paneIndex: 0, tabIndex: 0, label: "Pane 1", folder: folder, command: "make")])
        let snapshot = HeaderSnapshot(
            ProjectStartupTrustSheet(request: request, onChoose: { _ in }, onCancel: {}), size: CGSize(width: 460, height: 480))
        defer { snapshot.probe.tearDown() }
        await snapshot.probe.settleConverged()

        let shown = try #require(snapshot.texts.max { $0.characters < $1.characters })
        #expect(shown.lines > 1, "\(shown)")
        #expect(snapshot.texts.allSatisfy { !$0.isTruncated }, "\(snapshot.texts)")
        #expect(shown.characters >= folder.count - shown.lines, "a space at a line's end may not count: \(shown)")
        #expect(shown.frame.maxX <= 440, "\(shown)")
    }

    @Test(arguments: [true, false])
    func onlyAnApprovalThatIsKeptCanBeRemembered(canRemember: Bool) async {
        var request = ProjectStartupTrustRequest(
            id: UUID(), openID: UUID(), projectID: UUID(), projectName: "App", commandsHash: "x",
            rows: [ProjectStartupCommandRow(paneIndex: 0, tabIndex: 0, label: "Pane 1", folder: "~/app", command: "make")])
        request.canRemember = canRemember
        let snapshot = HeaderSnapshot(
            ProjectStartupTrustSheet(request: request, onChoose: { _ in }, onCancel: {}), size: CGSize(width: 460, height: 480))
        defer { snapshot.probe.tearDown() }
        await snapshot.probe.settleConverged()
        let shown = snapshot.texts.contains { $0.characters == "Don\u{2019}t ask again until the commands change".count }
        #expect(shown == canRemember, "\(snapshot.texts)")
    }

    @Test(arguments: [String(repeating: "customer support ", count: 9) + "Mac", String(repeating: "customersupport", count: 9)])
    func theReasonWrapsAndIsNeverCut(server: String) async throws {
        let reason = ProjectOpensHereInstead.notPaired(server: server)
        let request = ProjectStartupTrustRequest(
            id: UUID(), openID: UUID(), projectID: UUID(), projectName: "App", commandsHash: "x",
            rows: [ProjectStartupCommandRow(paneIndex: 0, tabIndex: 0, label: "Pane 1", folder: "~/app", command: "make")],
            instead: reason)
        let snapshot = HeaderSnapshot(
            ProjectStartupTrustSheet(request: request, onChoose: { _ in }, onCancel: {}), size: CGSize(width: 460, height: 560))
        defer { snapshot.probe.tearDown() }
        await snapshot.probe.settleConverged()

        let shown = try #require(snapshot.texts.max { $0.characters < $1.characters })
        #expect(shown.lines > 1, "\(shown)")
        #expect(snapshot.texts.allSatisfy { !$0.isTruncated }, "\(snapshot.texts)")
        #expect(shown.characters >= (try #require(reason.explanation)).count - shown.lines, "\(shown)")
        #expect(shown.frame.maxX <= 440, "\(shown)")
    }
}
