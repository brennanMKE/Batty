// TerminateCallAuditTests.swift

import Foundation
import Testing

/// Which source files may end a remote terminal (#1331). A new caller fails
/// here, so that somebody decides whether it may.
struct TerminateCallAuditTests {
    private static let sources = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Sources/BattyKit", directoryHint: .isDirectory)

    /// File name → how many lines of code call `call`. `Testing/` holds the UI tests' fake server.
    private static func callers(of call: String) throws -> [String: Int] {
        var found: [String: Int] = [:]
        let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        for case let file as URL in files where file.pathExtension == "swift" && !file.path().contains("/BattyKit/Testing/") {
            let count = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n").count { line in
                let code = line.trimmingCharacters(in: .whitespaces)
                return !code.hasPrefix("//") && !code.contains("func ") && code.contains(call)
            }
            if count > 0 { found[file.lastPathComponent] = count }
        }
        return found
    }

    @Test func onlyTheKnownPlacesSendTerminate() throws {
        #expect(try Self.callers(of: ".call(.terminate(") == [
            "RemoteTerminalBridge.swift": 1, "AppStateStore+RemoteTerminals.swift": 1, "AppStateStore+RemoteCLI.swift": 1,
        ], "may this end a terminal?")
        #expect(try Self.callers(of: ".terminate(server") == Self.callers(of: ".call(.terminate("), "may this end a terminal?")
    }

    @Test(arguments: [
        ("requestCloseTab(", ["WindowRuntime.swift": 1, "AppStateStore.swift": 1, "AppStateStore+CloseRemoteTab.swift": 1]),
        ("asShown: ", ["PaneView.swift": 2, "BattyCommands.swift": 1]),
        ("requestCloseFocusedTab(", ["AppStateStore.swift": 1, "BattyShortcuts.swift": 1, "BattyCommands.swift": 1, "CommandPaletteView.swift": 1]),
        ("closeRemoteTabForUser(", ["AppStateStore.swift": 1]),
        ("confirmRemoteClose(", ["AppStateStore.swift": 1]),
        ("remoteCloseHandler(", ["WindowRuntime.swift": 1]),
        ("remoteCloseConfirmHandler?(", ["WindowRuntime.swift": 1]),
        ("confirmPendingClose(", ["AppStateStore.swift": 1, "SessionDetailView.swift": 1]),
        ("endRemoteTerminal(for: ", ["AppStateStore+CloseRemoteTab.swift": 1, "AppStateStore+CloseSeveralTabs.swift": 1]),
        ("requestCloseOtherTabs(", ["AppStateStore.swift": 1, "PaneView.swift": 1]),
        ("requestRemoveSession(", ["AppStateStore+RunTabs.swift": 1, "SessionSidebarView.swift": 1]),
        ("endsRemote: true", ["SessionSidebarView.swift": 1]),
        ("closeSeveralForUser(", ["AppStateStore.swift": 1]),
        ("closeSeveralHandler?(", ["WindowRuntime.swift": 2]),
        ("answerCloseSeveral(", ["AppStateStore.swift": 1]),
        ("closeSeveralAnswerHandler?(", ["WindowRuntime.swift": 1]),
        ("keepRunningPendingClose(", ["SessionDetailView.swift": 1]),
        ("endOnServer(", ["AppStateStore+RemoteTerminals.swift": 1, "AppStateStore+CloseRemoteTab.swift": 1]),
    ])
    func onlyUserActionsCallTheCloseThatEnds(call: String, known: [String: Int]) throws {
        #expect(try Self.callers(of: call) == known, "may this end a terminal?")
    }
}
