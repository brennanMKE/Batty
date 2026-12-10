// CommandNotifyCLITests.swift

import BattyXPCCore
import Foundation
import Testing
@testable import batty

nonisolated struct CommandNotifyCLITests {
    @Test func notifyRequiresACommand() {
        #expect(CommandNotifyCLI.validationError(notify: true, command: nil, view: nil) == "--notify requires -c/--command")
        #expect(CommandNotifyCLI.validationError(notify: true, command: "", view: nil) == "--notify requires -c/--command")
        #expect(CommandNotifyCLI.validationError(notify: false, command: nil, view: nil) == nil)
    }

    @Test(arguments: PaneContentKind.paneSplitKinds(flags: .current).filter { $0 != .terminal })
    func notifyIsRejectedWithEveryNonTerminalView(kind: PaneContentKind) {
        #expect(CommandNotifyCLI.validationError(notify: true, command: "x", view: kind) == "--notify is not valid with --view \(kind.rawValue)")
    }

    @Test func notifyIsAcceptedWithAndWithoutWait() {
        #expect(CommandNotifyCLI.validationError(notify: true, command: "make", view: nil) == nil)
        #expect(CommandNotifyCLI.validationError(notify: true, command: "make", view: .terminal) == nil)
        #expect(CommandWaitCLI.validationError(wait: true, timeout: nil, command: "make") == nil)
    }

    @Test func paneSplitParsesNotify() throws {
        #expect(try PaneSplitCommand.parse(["--notify", "-c", "make"]).notify)
        #expect(try PaneSplitCommand.parse(["-c", "make"]).notify == false)
    }

    @Test func tabNewParsesNotify() throws {
        #expect(try TabNewCommand.parse(["--notify", "-c", "make"]).notify)
        #expect(try TabNewCommand.parse(["-c", "make"]).notify == false)
    }
}
