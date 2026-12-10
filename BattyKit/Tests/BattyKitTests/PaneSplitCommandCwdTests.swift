// PaneSplitCommandCwdTests.swift

import BattyXPCCore
import Testing
@testable import batty

nonisolated struct PaneSplitCommandCwdTests {
    @Test func cwdParses() throws {
        let command = try PaneSplitCommand.parse(["--cwd", "/tmp", "-c", "make", "--wait"])
        #expect(command.cwd == "/tmp")
    }

    @Test(arguments: [nil, PaneContentKind.terminal])
    func cwdIsAcceptedWithOmittedOrTerminalView(view: PaneContentKind?) {
        #expect(PaneSplitCommand.cwdValidationError(cwd: "/tmp", view: view) == nil)
    }

    @Test(arguments: PaneContentKind.paneSplitKinds(flags: .current).filter { $0 != .terminal })
    func cwdIsRejectedWithEveryNonTerminalView(view: PaneContentKind) {
        let message = PaneSplitCommand.cwdValidationError(cwd: "/tmp", view: view)
        #expect(message?.contains("--cwd is not valid with --view \(view.rawValue)") == true)
        #expect(PaneSplitCommand.cwdValidationError(cwd: nil, view: view) == nil)
    }

    @Test func viewLogsIsAnUnknownValueWithFlagsOff() {
        #expect(!FeatureFlags.current.remoteViews)
        #expect(throws: (any Error).self) { try PaneSplitCommand.parse(["--view", "logs"]) }
    }
}
