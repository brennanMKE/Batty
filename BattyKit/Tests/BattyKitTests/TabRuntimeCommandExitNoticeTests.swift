// TabRuntimeCommandExitNoticeTests.swift

import Foundation
import Testing
@testable import BattyKit

@MainActor
private final class RefusingSink: TerminalInputSink {
    func paste(text: String) -> Bool { false }
    func pressReturn() -> Bool { false }
}

/// `--notify` on a Tab (#0709): the exit-reporting command line and the
/// one Bell Feed event its report turns into.
@MainActor
struct TabRuntimeCommandExitNoticeTests {
    private func messages(_ events: [BellIntakeEvent]) -> [String?] {
        events.compactMap { event in
            if case let .desktopNotification(message, _) = event { return message }
            return nil
        }
    }

    private func collect(_ tab: TabRuntime) -> () -> [BellIntakeEvent] {
        final class Box { var events: [BellIntakeEvent] = [] }
        let box = Box()
        tab.setBellIntake { _, event in box.events.append(event) }
        return { box.events }
    }

    private func token(_ tab: TabRuntime) throws -> UUID {
        var token: UUID?
        if case let .wrapper(armed, _) = tab.pendingExitNotice { token = armed }
        return try #require(token)
    }

    private func commandLine(_ tab: TabRuntime) -> String? {
        tab.terminal.renderedConfig.split(separator: "\n").map(String.init).first { $0.hasPrefix("command = ") }
    }

    @Test func notifyCommandTabRendersTheExitReportingLine() {
        let tab = TabRuntime(command: "make test", notifyOnExit: true)
        let config = tab.terminal.renderedConfig
        #expect(config.contains("batty-exit-"))
        #expect(config.contains("wait-after-command = true"))
    }

    /// #0710: every `-c` Tab reports its exit for `pane wait`; only
    /// `--notify` adds the visible line and the Feed entry.
    @Test func commandTabWithoutNotifyRendersNoVisibleExitLine() {
        let tab = TabRuntime(command: "make test")
        let line = commandLine(tab)
        #expect(line?.contains("batty-exit-") == true)
        #expect(line?.contains("exited %d") == false)
        #expect(tab.pendingExitNotice == nil)
    }

    @Test func notifyWithoutACommandArmsNothing() {
        let tab = TabRuntime(notifyOnExit: true)
        #expect(tab.pendingExitNotice == nil)
        #expect(!tab.terminal.renderedConfig.contains("batty-exit-"))
    }

    @Test func exitReportRingsOneNotificationNamingTheStatus() throws {
        let tab = TabRuntime(command: "scripts/deploy.sh --prod", notifyOnExit: true)
        let events = collect(tab)
        let token = try token(tab)
        tab.terminalDelegate.terminalDidRequestDesktopNotification(title: CommandExitNotice.reportTitle(token: token), body: "3")
        #expect(messages(events()) == ["deploy.sh exited 3"])
        #expect(events().count == 1)
        #expect(tab.lastBellMessage == "deploy.sh exited 3")
        #expect(tab.bellCount == 1)
    }

    @Test func aSecondExitReportIsAnOrdinaryNotification() throws {
        let tab = TabRuntime(command: "make", notifyOnExit: true)
        let events = collect(tab)
        let title = CommandExitNotice.reportTitle(token: try token(tab))
        tab.terminalDelegate.terminalDidRequestDesktopNotification(title: title, body: "0")
        tab.terminalDelegate.terminalDidRequestDesktopNotification(title: title, body: "0")
        let received = messages(events())
        #expect(received.count == 2)
        #expect(received.first == "make exited 0")
        #expect(received.filter { $0?.contains("exited") == true }.count == 1)
    }

    @Test func aForeignTokenIsAnOrdinaryNotification() throws {
        let tab = TabRuntime(command: "make", notifyOnExit: true)
        let events = collect(tab)
        tab.terminalDelegate.terminalDidRequestDesktopNotification(title: CommandExitNotice.reportTitle(token: UUID()), body: "0")
        #expect(messages(events()).first??.contains("exited") == false)
        #expect(tab.pendingExitNotice != nil)
    }

    @Test func exitReportOnAShellTabIsAnOrdinaryNotification() {
        let tab = TabRuntime()
        let events = collect(tab)
        tab.terminalDelegate.terminalDidRequestDesktopNotification(title: CommandExitNotice.reportTitle(token: UUID()), body: "2")
        #expect(messages(events()).count == 1)
        #expect(messages(events()).first??.contains("exited") == false)
    }

    @Test func exitReportBeforeWiringIsDeliveredWhenWired() throws {
        let tab = TabRuntime(command: "make", notifyOnExit: true)
        tab.terminalDelegate.terminalDidRequestDesktopNotification(title: CommandExitNotice.reportTitle(token: try token(tab)), body: "7")
        let events = collect(tab)
        #expect(messages(events()) == ["make exited 7"])
    }

    @Test func appearanceRefreshKeepsTheSameExitReportingLine() {
        let tab = TabRuntime(command: "make", notifyOnExit: true)
        let before = commandLine(tab)
        tab.refreshAppearance(.resolved(defaults: .standard), appWide: .off)
        tab.attachContext(paneID: UUID(), sessionID: UUID())
        #expect(before?.contains("batty-exit-") == true)
        #expect(commandLine(tab) == before)
    }

    @Test func typedNoticeIgnoresCommandFinishedBeforeTyping() {
        let tab = TabRuntime()
        let events = collect(tab)
        tab.armTypedCommandExitNotice(for: "make")
        tab.armStartupCommand("make", sink: RecordingTerminalInputSink())
        tab.terminalDelegate.onCommandFinished?(0, 0)
        #expect(events().isEmpty)
        #expect(tab.pendingExitNotice == .typed(label: "make", typed: false))
    }

    @Test func typedNoticeRingsOnTheFirstCommandFinishedAfterTyping() async {
        let tab = TabRuntime()
        let events = collect(tab)
        tab.armTypedCommandExitNotice(for: "make test")
        var seen: [StartupCommandDeliveryEvent] = []
        let delivery = tab.armStartupCommand("make test", sink: RecordingTerminalInputSink(), events: { seen.append($0) })
        tab.terminalDelegate.terminalDidChangeWorkingDirectory("/work")
        #expect(await awaitBounded { await delivery.waitUntilFinished() })
        #expect(seen == [.willType])
        tab.terminalDelegate.onCommandFinished?(2, 0)
        tab.terminalDelegate.onCommandFinished?(0, 0)
        #expect(messages(events()) == ["make exited 2"])
        #expect(tab.pendingExitNotice == nil)
    }

    @Test func typedNoticeIsClearedWhenDeliveryIsRefused() async {
        let tab = TabRuntime()
        let events = collect(tab)
        tab.armTypedCommandExitNotice(for: "make")
        var seen: [StartupCommandDeliveryEvent] = []
        let delivery = tab.armStartupCommand("make", sink: RefusingSink(), events: { seen.append($0) })
        tab.terminalDelegate.terminalDidChangeWorkingDirectory("/work")
        #expect(await awaitBounded { await delivery.waitUntilFinished() })
        #expect(seen.contains(.refused))
        #expect(tab.pendingExitNotice == nil)
        tab.terminalDelegate.onCommandFinished?(0, 0)
        #expect(events().isEmpty)
    }
}
