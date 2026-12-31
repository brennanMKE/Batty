// ServerEntryPortTests.swift

@testable import BattyHostTestSupport
import BattyXPCCore
import Darwin
import Foundation
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

/// Which listener on the port counts as the server (#1138).
@MainActor
struct ServerEntryPortTests {
    let clock = TestClock()
    let scanner = FakePortScanner()
    let probe = FakeHTTPProbe()
    let signaller = FakeProcessSignaller(diesOn: [SIGINT])
    let sink = FakeServerTerminalSink()
    let tabID: UUID
    let table: FakeProcessTable
    static let docker: pid_t = 100_050

    init() {
        let id = UUID()
        tabID = id
        table = FakeProcessTable(tabID: id)
        signaller.table = table
    }

    func entry(url: URL? = nil) async -> ServerEntry {
        let sink = sink
        let backend = TerminalTabServerBackend(tabID: tabID, command: "docker compose up", workingDirectory: "/tmp", lookup: { _ in sink })
        let entry = ServerEntry(
            port: 5173, url: url, backend: backend, clock: clock, scanner: scanner, probe: probe,
            commandLineProvider: { _ in "/usr/bin/node x.js" }, signaller: signaller, processTable: table, opener: { _ in }
        )
        entry.setUp(visible: true)
        await clock.waitForSleepers(1)
        return entry
    }

    func typed(url: URL? = nil) async -> ServerEntry {
        let entry = await entry(url: url)
        sink.fireWillType()
        return entry
    }

    @Test func aListenerFromTheTerminalCountsEvenWhenItIsNotTheFirst() async {
        let entry = await typed()
        scanner.listeners = [Self.docker, FakeProcessTable.listener]
        await entry.performTick()
        #expect(entry.state == .listening(pid: FakeProcessTable.listener))
        #expect(entry.listenerSource == .terminal)
        #expect(entry.portHolder == nil)
    }

    @Test func aListenerThatWasThereBeforeTypingNeverCounts() async {
        let entry = await entry()
        scanner.listener = Self.docker
        await entry.performTick()
        sink.fireWillType()
        for _ in 0..<3 { await entry.performTick() }
        #expect(entry.state == .starting)
        #expect(entry.portHolder == ServerPortHolder(pid: Self.docker, name: "node"))
        #expect(probe.probes == 0 || entry.httpStatus == nil)
    }

    @Test func aHolderThatLeftAndCameBackAfterTypingCounts() async {
        let entry = await entry()
        scanner.listener = Self.docker
        await entry.performTick()
        sink.fireWillType()
        scanner.listener = nil
        await entry.performTick()
        #expect(entry.portHolder == nil)
        scanner.listener = Self.docker
        await entry.performTick()
        #expect(entry.state == .listening(pid: Self.docker))
    }

    @Test func aListenerFromElsewhereCountsWhileTheCommandRuns() async {
        let entry = await typed()
        scanner.listener = Self.docker
        await entry.performTick()
        #expect(entry.state == .listening(pid: Self.docker))
        #expect(entry.listenerSource == .other)
        #expect(entry.canStop, "Stop ends the terminal's own command")
        #expect(await entry.performStop())
        #expect(signaller.sent.map(\.0) == [.processGroup(FakeProcessTable.jobLeader)])
    }

    @Test func aListenerFromElsewhereStopsCountingOnceTheCommandIsOver() async {
        let entry = await typed()
        scanner.listener = Self.docker
        await entry.performTick()
        #expect(entry.state == .listening(pid: Self.docker), "precondition")
        table.endJob(FakeProcessTable.jobLeader)
        for _ in 0..<3 { await entry.performTick() }
        #expect(entry.state == .starting)
        #expect(entry.portHolder?.pid == Self.docker)
    }

    @Test func aListenerFromElsewhereDoesNotCountOnceOurCommandListensOnAnotherPort() async {
        let entry = await typed()
        scanner.listener = Self.docker
        await entry.performTick()
        #expect(entry.state == .listening(pid: Self.docker), "precondition")
        scanner.ports = [FakeProcessTable.listener: [5174]]
        await entry.performTick()
        #expect(entry.state == .starting)
        #expect(entry.otherPorts == [5174])
        #expect(entry.portHolder?.pid == Self.docker)
    }

    @Test func aListenerCountsAsUnknownWhenTheShellIsNotFound() async {
        table.environments[FakeProcessTable.shell] = []
        let entry = await typed()
        scanner.listener = FakeProcessTable.listener
        await entry.performTick()
        #expect(entry.state == .listening(pid: FakeProcessTable.listener))
        #expect(entry.listenerSource == .unknown)
    }

    @Test func theTerminalsListenerReplacesOneFromElsewhere() async {
        let entry = await typed()
        scanner.listener = Self.docker
        await entry.performTick()
        #expect(entry.listenerSource == .other, "precondition")
        scanner.listeners = [Self.docker, FakeProcessTable.listener]
        await entry.performTick()
        #expect(entry.state == .listening(pid: FakeProcessTable.listener))
        #expect(entry.listenerSource == .terminal)
    }

    @Test func otherPortsAreReportedWhileTheRequestedOneIsQuiet() async {
        let entry = await typed()
        scanner.ports = [FakeProcessTable.listener: [5174, 24_678], Self.docker: [9999]]
        await entry.performTick()
        #expect(entry.state == .starting)
        #expect(entry.otherPorts == [5174, 24_678])
    }

    @Test func otherPortsAreClearedOnceTheRequestedOneListens() async {
        let entry = await typed()
        scanner.ports = [FakeProcessTable.listener: [4000]]
        await entry.performTick()
        #expect(entry.otherPorts == [4000], "precondition")
        scanner.listener = FakeProcessTable.listener
        await entry.performTick()
        #expect(entry.state == .listening(pid: FakeProcessTable.listener))
        #expect(entry.otherPorts.isEmpty)
    }

    static let proxy = URL(string: "https://app.test/")!

    @Test func aProxyURLThatAnswersIsNotListening() async {
        probe.results["https://app.test/"] = .answered(status: 502)
        let entry = await typed(url: Self.proxy)
        await entry.performTick()
        #expect(entry.state == .starting)
        #expect(entry.httpStatus == 502)
    }

    @Test func anAnswerOnTheOwnPortIsListening() async {
        let entry = await typed(url: Self.proxy)
        probe.results["http://127.0.0.1:5173/"] = .answered(status: 200)
        await entry.performTick()
        #expect(entry.state == .listening(pid: nil))
        #expect(entry.httpStatus == nil)
    }

    @Test func anAnswerFromBeforeTheTypingIsNotListening() async {
        probe.result = .answered(status: 200)
        let entry = await entry()
        await entry.performTick()
        sink.fireWillType()
        await entry.performTick()
        #expect(entry.state == .starting)
        #expect(entry.httpStatus == nil)
        probe.result = .noResponse("refused")
        await entry.performTick()
        probe.result = .answered(status: 200)
        await entry.performTick()
        #expect(entry.state == .listening(pid: nil))
    }

    @Test func updatingTheURLClearsTheLastStatus() async {
        let entry = await typed()
        scanner.listener = FakeProcessTable.listener
        probe.result = .answered(status: 200)
        await entry.performTick()
        #expect(entry.httpStatus == 200, "precondition")
        entry.updateURL(Self.proxy)
        #expect(entry.url == Self.proxy)
        #expect(entry.httpStatus == nil && entry.isResponding == nil)
        #expect(entry.state == .listening(pid: FakeProcessTable.listener))
    }
}
