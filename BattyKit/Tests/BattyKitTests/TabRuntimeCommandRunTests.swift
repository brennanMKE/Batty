// TabRuntimeCommandRunTests.swift

import Foundation
import Testing
@testable import BattyKit

@MainActor
private final class RefusingSink: TerminalInputSink {
    func paste(text: String) -> Bool { false }
    func pressReturn() -> Bool { false }
}

/// A Tab's ``CommandRunTracker`` as `pane wait`/`pane state` read it (#0710).
@MainActor
struct TabRuntimeCommandRunTests {
    private func collect(_ tab: TabRuntime) -> () -> [BellIntakeEvent] {
        final class Box { var events: [BellIntakeEvent] = [] }
        let box = Box()
        tab.setBellIntake { _, event in box.events.append(event) }
        return { box.events }
    }

    private func commandLine(_ tab: TabRuntime) -> String? {
        tab.terminal.renderedConfig.split(separator: "\n").map(String.init).first { $0.hasPrefix("command = ") }
    }

    /// The token the rendered wrapper carries.
    private func token(_ tab: TabRuntime) throws -> UUID {
        let line = try #require(commandLine(tab))
        let range = try #require(line.range(of: "batty-exit-"))
        return try #require(UUID(uuidString: String(line[range.upperBound...].prefix(36))))
    }

    private func report(_ tab: TabRuntime, _ status: String) throws {
        tab.terminalDelegate.terminalDidRequestDesktopNotification(title: CommandExitNotice.reportTitle(token: try token(tab)), body: status)
    }

    @Test func aShellTabIsUntracked() {
        let tab = TabRuntime()
        #expect(tab.commandRun.phase == .none)
        tab.terminalDelegate.surfaceDidAttach()
        #expect(tab.commandRun.phase == .none)
    }

    @Test func aCommandTabWithoutNotifyRendersTheTokenButNoVisibleExitLine() {
        let tab = TabRuntime(command: "make test")
        let line = commandLine(tab)
        #expect(line?.contains("batty-exit-") == true)
        #expect(line?.contains("exited %d") == false)
        #expect(tab.terminal.renderedConfig.contains("wait-after-command = true"))
        #expect(tab.commandRun.phase == .pending)
        #expect(tab.commandRun.command == "make test")
    }

    @Test func aNotifyCommandTabRendersTheVisibleExitLine() {
        let tab = TabRuntime(command: "make test", notifyOnExit: true)
        #expect(commandLine(tab)?.contains("exited %d") == true)
    }

    @Test func surfaceAttachMarksTheCommandRunning() {
        let clock = TestClock()
        let tab = TabRuntime(command: "make", commandRunClock: clock)
        tab.terminalDelegate.surfaceDidAttach()
        #expect(tab.commandRun.phase == .running(startedAt: clock.now))
    }

    @Test func ownExitReportWithoutNotifyRecordsTheExitAndAddsNoFeedEntry() async throws {
        let clock = TestClock()
        let tab = TabRuntime(command: "make", commandRunClock: clock)
        let events = collect(tab)
        tab.terminalDelegate.surfaceDidAttach()
        await clock.advance(by: .seconds(4))
        try report(tab, "3")
        #expect(tab.commandRun.phase == .exited(exitCode: 3, durationNanos: 4_000_000_000, endedAt: clock.now))
        #expect(events().isEmpty)
        #expect(tab.bellCount == 0)
    }

    @Test func ownExitReportWithNotifyRecordsTheExitAndRingsOnce() throws {
        let clock = TestClock()
        let tab = TabRuntime(command: "make", notifyOnExit: true, commandRunClock: clock)
        let events = collect(tab)
        tab.terminalDelegate.surfaceDidAttach()
        try report(tab, "2")
        #expect(tab.commandRun.phase == .exited(exitCode: 2, durationNanos: 0, endedAt: clock.now))
        #expect(events().count == 1)
        #expect(tab.lastBellMessage == "make exited 2")
    }

    @Test func aForeignTokenOnACommandTabIsAnOrdinaryNotification() {
        let tab = TabRuntime(command: "make")
        let events = collect(tab)
        tab.terminalDelegate.terminalDidRequestDesktopNotification(title: CommandExitNotice.reportTitle(token: UUID()), body: "0")
        #expect(events().count == 1)
        #expect(tab.commandRun.phase == .pending)
    }

    @Test func armTrackedCommandRecordsTheFirstFinishAfterTyping() async {
        let clock = TestClock()
        let tab = TabRuntime(commandRunClock: clock)
        tab.terminalDelegate.onCommandFinished?(9, 1)
        let delivery = tab.armTrackedCommand("make test", sink: RecordingTerminalInputSink())
        #expect(tab.commandRun.phase == .pending)
        tab.terminalDelegate.onCommandFinished?(8, 1)
        tab.terminalDelegate.terminalDidChangeWorkingDirectory("/work")
        #expect(await awaitBounded { await delivery.waitUntilFinished() })
        #expect(tab.commandRun.phase == .running(startedAt: clock.now))
        tab.terminalDelegate.onCommandFinished?(2, 700)
        tab.terminalDelegate.onCommandFinished?(0, 800)
        #expect(tab.commandRun.phase == .exited(exitCode: 2, durationNanos: 700, endedAt: clock.now))
    }

    @Test func armTrackedCommandTypesTheSubshellLineAndRecordsTheOriginal() async {
        let tab = TabRuntime(commandRunClock: TestClock())
        let sink = RecordingTerminalInputSink()
        let delivery = tab.armTrackedCommand("echo hi; exit 3", sink: sink)
        tab.terminalDelegate.terminalDidChangeWorkingDirectory("/work")
        #expect(await awaitBounded { await delivery.waitUntilFinished() })
        #expect(sink.events.first == .paste("( echo hi; exit 3 )"))
        #expect(tab.commandRun.command == "echo hi; exit 3")
    }

    @Test func armTrackedCommandTypesTheParenOnItsOwnLineAfterAHash() async {
        let tab = TabRuntime(commandRunClock: TestClock())
        let sink = RecordingTerminalInputSink()
        let delivery = tab.armTrackedCommand("gh issue view #12", sink: sink)
        tab.terminalDelegate.terminalDidChangeWorkingDirectory("/work")
        #expect(await awaitBounded { await delivery.waitUntilFinished() })
        #expect(sink.events == [.paste("( gh issue view #12"), .pressReturn, .paste(")"), .pressReturn])
        #expect(tab.commandRun.command == "gh issue view #12")
    }

    @Test func armTrackedCommandRecordsARefusedDeliveryAsNotRun() async {
        let tab = TabRuntime(commandRunClock: TestClock())
        var seen: [StartupCommandDeliveryEvent] = []
        let delivery = tab.armTrackedCommand("make", sink: RefusingSink(), events: { seen.append($0) })
        tab.terminalDelegate.terminalDidChangeWorkingDirectory("/work")
        #expect(await awaitBounded { await delivery.waitUntilFinished() })
        #expect(seen.contains(.refused))
        #expect(tab.commandRun.phase == .notRun)
    }

    @Test func appearanceRefreshKeepsTheTokenAndTheTrackedState() throws {
        let tab = TabRuntime(command: "make")
        tab.terminalDelegate.surfaceDidAttach()
        let before = try token(tab)
        let phase = tab.commandRun.phase
        tab.refreshAppearance(.resolved(defaults: .standard), appWide: .off)
        tab.attachContext(paneID: UUID(), sessionID: UUID())
        #expect(try token(tab) == before)
        #expect(tab.commandRun.phase == phase)
    }

    @Test func needsConfirmCloseIsTrueWhileACommandRuns() {
        let tab = TabRuntime(command: "make watch")
        tab.startWrappedCommand()
        #expect(tab.commandRun.phase.isRunning)
        #expect(tab.needsConfirmClose)
    }

    @Test func needsConfirmCloseIsFalseWhilePending() {
        let tab = TabRuntime(command: "make watch")
        #expect(tab.commandRun.phase == .pending)
        #expect(!tab.needsConfirmClose)
    }

    @Test func needsConfirmCloseIsFalseAfterItExits() throws {
        let tab = TabRuntime(command: "make watch")
        tab.startWrappedCommand()
        #expect(tab.needsConfirmClose)
        try tab.reportWrappedExit("0")
        #expect(!tab.needsConfirmClose)
    }

    @Test func needsConfirmCloseIsFalseForAShellTab() {
        let tab = TabRuntime()
        tab.startWrappedCommand()
        #expect(tab.commandRun.phase == .none)
        #expect(!tab.needsConfirmClose)
    }

    @Test func needsConfirmCloseIsTrueWhileATrackedTypedCommandRuns() async {
        let tab = TabRuntime(commandRunClock: TestClock())
        let delivery = tab.armTrackedCommand("make test", sink: RecordingTerminalInputSink())
        #expect(!tab.needsConfirmClose)
        tab.terminalDelegate.terminalDidChangeWorkingDirectory("/work")
        #expect(await awaitBounded { await delivery.waitUntilFinished() })
        #expect(tab.commandRun.phase.isRunning)
        #expect(tab.needsConfirmClose)
    }

    @Test func needsConfirmCloseIsFalseAfterATypedCommandIsNotRun() async {
        let tab = TabRuntime(commandRunClock: TestClock())
        let delivery = tab.armTrackedCommand("make", sink: RefusingSink())
        tab.terminalDelegate.terminalDidChangeWorkingDirectory("/work")
        #expect(await awaitBounded { await delivery.waitUntilFinished() })
        #expect(tab.commandRun.phase == .notRun)
        #expect(!tab.needsConfirmClose)
    }
}
