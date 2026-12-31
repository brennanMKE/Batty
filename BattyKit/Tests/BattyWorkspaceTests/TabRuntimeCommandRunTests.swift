// TabRuntimeCommandRunTests.swift

@testable import BattyHostTestSupport
import AppKit
import Foundation
import GhosttyTerminal
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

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
        try tab.renderedExitToken()
    }

    private func report(_ tab: TabRuntime, _ status: String) throws {
        try tab.reportWrappedExit(status)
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

    @Test(arguments: [false, true])
    func aForeignReportIsNeverShown(oldForm: Bool) {
        let tab = TabRuntime(command: "make")
        let events = collect(tab)
        tab.terminalDelegate.terminalDidChangeTitle("building")
        if oldForm {
            tab.sendOldExitReport(token: UUID(), status: "0")
        } else {
            tab.sendExitReport(token: UUID(), status: "0")
        }
        #expect(events().isEmpty)
        #expect(tab.terminalTitle == "building")
        #expect(tab.commandRun.phase == .pending)
    }

    @Test(arguments: [false, true])
    func aShellTabDropsAReport(oldForm: Bool) {
        let tab = TabRuntime()
        let events = collect(tab)
        tab.terminalDelegate.terminalDidChangeTitle("~/work")
        if oldForm {
            tab.sendOldExitReport(token: UUID(), status: "2")
        } else {
            tab.sendExitReport(token: UUID(), status: "2")
        }
        #expect(events().isEmpty)
        #expect(tab.bellCount == 0)
        #expect(tab.terminalTitle == "~/work")
    }

    @Test func anExitReportNeverBecomesTheTitle() throws {
        let tab = TabRuntime(command: "make")
        tab.terminalDelegate.terminalDidChangeTitle("vim")
        let running = tab.runningCommandDisplayName
        try report(tab, "0")
        #expect(tab.terminalTitle == "vim")
        #expect(tab.runningCommandDisplayName == running)
        #expect(!tab.commandRun.phase.isRunning)
    }

    // MARK: - Through the real libghostty (#1158)

    private final class Hosted {
        let window: NSWindow
        let view: AppTerminalView
        let controller: TerminalController
        let session: InMemoryTerminalSession

        init(window: NSWindow, view: AppTerminalView, controller: TerminalController, session: InMemoryTerminalSession) {
            self.window = window
            self.view = view
            self.controller = controller
            self.session = session
        }
    }

    private func host(_ tab: TabRuntime) async throws -> Hosted {
        let session = InMemoryTerminalSession(write: { _ in }, resize: { _ in })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800), styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView = NSView(frame: window.contentLayoutRect)
        let view = AppTerminalView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        let controller = TerminalController()
        view.delegate = tab.terminalDelegate
        view.configuration = TerminalSurfaceOptions(backend: .inMemory(session))
        view.controller = controller
        window.contentView?.addSubview(view)
        await awaitTerminalStatePublish(maxTurns: 200) { tab.terminal.surfaceSize != nil }
        try #require(tab.terminal.surfaceSize != nil, "no surface in the unit host")
        return Hosted(window: window, view: view, controller: controller, session: session)
    }

    private func tearDown(_ hosted: Hosted) {
        hosted.view.controller = nil
        hosted.view.removeFromSuperview()
        hosted.window.contentView = nil
    }

    private func osc2(_ title: String) -> String { "\u{1B}]2;\(title)\u{07}" }

    /// Every title the Tab was given, in order.
    private func collectTitles(_ tab: TabRuntime) -> () -> [String] {
        final class Box { var titles: [String] = [] }
        let box = Box()
        let production = tab.terminalDelegate.onTitleChange
        tab.terminalDelegate.onTitleChange = { title in
            box.titles.append(title)
            production?(title)
        }
        return { box.titles }
    }

    /// libghostty drops a notification that follows another within a second,
    /// which used to lose the report of a command that ends with its own.
    @Test(arguments: [
        "",
        "\u{1B}]9;Deploy finished\u{07}",
        "\u{1B}]9;Deploy finished\u{07}\u{1B}]9;Deploy finished\u{07}",
    ])
    func commandExitIsSeenAfterItsOwnNotification(before: String) async throws {
        let tab = TabRuntime(command: "deploy.sh", notifyOnExit: true)
        let events = collect(tab)
        let titles = collectTitles(tab)
        let hosted = try await host(tab)
        defer { tearDown(hosted) }

        let report = osc2(CommandExitNotice.reportText(token: try token(tab), status: "3"))
        hosted.session.receive(Data((before + osc2("deploying") + report + osc2("end")).utf8))
        #expect(hosted.session.waitForPendingOutput())
        hosted.controller.tick()
        await awaitTerminalStatePublish { tab.terminal.title == "end" }

        #expect(tab.terminal.title == "end")
        #expect(Array(titles().suffix(2)) == ["deploying", "end"])
        #expect(events().count == (before.isEmpty ? 1 : 2))
        #expect(tab.lastBellMessage == "deploy.sh exited 3")
        guard case .exited(exitCode: 3?, durationNanos: _, endedAt: _) = tab.commandRun.phase else {
            Issue.record("phase is \(tab.commandRun.phase)")
            return
        }
    }

    @Test func theLastRealTitleStaysAfterTheReport() async throws {
        let tab = TabRuntime(command: "deploy.sh")
        let hosted = try await host(tab)
        defer { tearDown(hosted) }

        let report = osc2(CommandExitNotice.reportText(token: try token(tab), status: "0"))
        hosted.session.receive(Data((osc2("deploying") + report).utf8))
        #expect(hosted.session.waitForPendingOutput())
        hosted.controller.tick()
        await awaitTerminalStatePublish {
            if case .exited = tab.commandRun.phase { return tab.terminal.title == "deploying" }
            return false
        }

        #expect(tab.terminal.title == "deploying")
        #expect(tab.terminalTitle == "deploying")
        guard case .exited(exitCode: 0?, durationNanos: _, endedAt: _) = tab.commandRun.phase else {
            Issue.record("phase is \(tab.commandRun.phase)")
            return
        }
    }

    /// After a relaunch the Tab is new and BattyHost replays the ring, which
    /// may hold the report of a command an earlier Tab started.
    @Test func aReportInAReplayedRingIsNeverShown() async throws {
        let tab = TabRuntime()
        let events = collect(tab)
        let titles = collectTitles(tab)
        let hosted = try await host(tab)
        defer { tearDown(hosted) }

        let report = osc2(CommandExitNotice.reportText(token: UUID(), status: "3"))
        hosted.session.receiveReplay(Data((osc2("deploying") + report).utf8))
        hosted.session.receive(Data(osc2("end").utf8))
        #expect(hosted.session.waitForPendingOutput())
        hosted.controller.tick()
        await awaitTerminalStatePublish { tab.terminal.title == "end" }

        #expect(Array(titles().suffix(2)) == ["deploying", "end"])
        #expect(events().isEmpty)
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
