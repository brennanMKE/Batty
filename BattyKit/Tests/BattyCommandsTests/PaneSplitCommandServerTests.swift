// PaneSplitCommandServerTests.swift

import BattyXPCCore
import Foundation
import Testing
@testable import batty

nonisolated struct PaneSplitCommandServerTests {
    static let on = FeatureFlags(sharedProjectImages: true, remoteTerminals: true, remoteViews: true)

    @Test func serverParses() throws {
        let command = try PaneSplitCommand.parse(["--view", "system-metrics", "--server", "cameron"])
        #expect(command.server == "cameron")
        #expect(command.view == .systemMetrics)
        #expect(PaneSplitCommand.serverValidationError(server: command.server, view: command.view, flags: Self.on) == nil)
    }

    @Test(arguments: [
        FeatureFlags(sharedProjectImages: true),
        FeatureFlags(sharedProjectImages: true, remoteTerminals: true),
        FeatureFlags(sharedProjectImages: true, remoteViews: true),
    ])
    func serverWithFlagsOffIsRefused(flags: FeatureFlags) {
        #expect(PaneSplitCommand.serverValidationError(server: "cameron", view: .systemMetrics, flags: flags) == "--server isn't available in this build")
        #expect(PaneSplitCommand.serverValidationError(server: nil, view: .systemMetrics, flags: flags) == nil)
    }

    @Test(arguments: [nil, PaneContentKind.terminal])
    func serverWithoutViewOrWithTerminalIsRefused(view: PaneContentKind?) {
        #expect(PaneSplitCommand.serverValidationError(server: "cameron", view: view, flags: Self.on) == "--server needs --view system-metrics, git-status, process-status or logs")
    }

    @Test func serverWithLMStudioIsRefused() {
        #expect(PaneSplitCommand.serverValidationError(server: "cameron", view: .lmStudioDashboard, flags: Self.on) == "--server needs --view system-metrics, git-status, process-status or logs")
    }

    @Test(arguments: [PaneContentKind.systemMetrics, .gitStatus, .processStatus, .logs])
    func serverIsAcceptedWithEachServerKind(view: PaneContentKind) {
        #expect(PaneSplitCommand.serverValidationError(server: "cameron", view: view, flags: Self.on) == nil)
    }

    @Test func serverWithPidIsAccepted() throws {
        let command = try PaneSplitCommand.parse(["--view", "process-status", "--server", "cameron", "--pid", "42"])
        #expect(PaneSplitCommand.serverValidationError(server: command.server, view: command.view, flags: Self.on) == nil)
        #expect(command.pid == 42)
    }

    @Test(arguments: ["", "   "])
    func emptyServerIsRefused(name: String) {
        #expect(PaneSplitCommand.serverValidationError(server: name, view: .systemMetrics, flags: Self.on) == "--server needs a server's short name")
    }

    @Test func pathIsSentAsTypedWithServer() {
        #expect(PaneSplitCommand.wirePath("src/app", server: "cameron", currentDirectory: "/Users/x") == "src/app")
        #expect(PaneSplitCommand.wirePath("~/code", server: "cameron", currentDirectory: "/Users/x") == "~/code")
        #expect(PaneSplitCommand.wirePath(nil, server: "cameron", currentDirectory: "/Users/x") == nil)
    }

    @Test func pathIsResolvedWithoutServer() {
        #expect(PaneSplitCommand.wirePath("src/app", server: nil, currentDirectory: "/Users/x") == "/Users/x/src/app")
        #expect(PaneSplitCommand.wirePath("/opt/repo", server: nil, currentDirectory: "/Users/x") == "/opt/repo")
    }

    @Test func aBareTildeForAViewIsTheHomeFolder() {
        let home = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path
        #expect(PaneSplitCommand.wirePath("~", server: nil, currentDirectory: "/work") == home)
        #expect(PaneSplitCommand.wirePath("~/x", server: nil, currentDirectory: "/work") == home + "/x")
    }

    @Test func aTildeForAServerIsSentAsTyped() {
        #expect(PaneSplitCommand.wirePath("~", server: "cameron", currentDirectory: "/work") == "~")
        #expect(PaneSplitCommand.wirePath("~deploy/x", server: "cameron", currentDirectory: "/work") == "~deploy/x")
    }

    @Test func serverIsListedInHelpWithProdFlags() {
        #expect(PaneSplitCommand.listsServer(flags: .current))
        #expect(PaneSplitCommand.helpMessage().contains("--server"))
        #expect(!PaneSplitCommand.listsServer(flags: FeatureFlags(sharedProjectImages: true, remoteTerminals: true)))
    }
}
