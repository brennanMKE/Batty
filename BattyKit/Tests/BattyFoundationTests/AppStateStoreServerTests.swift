// AppStateStoreServerTests.swift

@testable import BattyHostTestSupport
import AppKit
import BattyXPCCore
import Foundation
import Testing
@testable import BattyKit
@testable import BattySystemSupport
@testable import BattyKitTestSupport
@testable import BattyServe

/// A store whose servers use fakes: no real scans, probes or signals.
@MainActor
final class ServerStoreFixture {
    let testDefaults = TestDefaults()
    var defaults: UserDefaults { testDefaults.defaults }
    let clock = TestClock()
    let scanner = FakePortScanner()
    let probe = FakeHTTPProbe()
    let signaller = FakeProcessSignaller()
    let tailscale = FakeTailscaleRunner()
    let store: AppStateStore
    var copied: [String] = []
    var opened: [URL] = []
    /// True gives a terminal server a process table whose listener descends
    /// from its own Tab's shell, so Stop signals instead of refusing.
    var ownsListener = false
    /// The command line every entry reports for its listener.
    var commandLine: String?
    /// Every process table handed to an entry, in creation order.
    private(set) var processTables: [FakeProcessTable] = []

    init() {
        store = AppStateStore(preferences: testDefaults.defaults, featureFlags: FeatureFlags(sharedProjectImages: false))
        let clock = clock, scanner = scanner, probe = probe, signaller = signaller
        store.makeServerEntry = { [unowned self] port, url, backend in
            let tabID = self.ownsListener ? (backend as? TerminalTabServerBackend)?.tabID : nil
            let processTable = FakeProcessTable(tabID: tabID ?? UUID())
            self.processTables.append(processTable)
            signaller.table = processTable
            return ServerEntry(
                port: port, url: url, backend: backend, clock: clock, scanner: scanner,
                probe: probe, commandLineProvider: { [unowned self] _ in self.commandLine },
                signaller: signaller, processTable: processTable, opener: { _ in }, startsBackendOnSetUp: false
            )
        }
        store.serverPortScanner = scanner
        store.serverPortProbe = probe
        store.serverCommandLine = { [weak self] _ in self?.commandLine }
        store.locatePhoton = { _ in nil }
        store.tailnet.runner = tailscale
        store.tailnet.locate = { FakeTailscaleRunner.executable }
        store.copyToPasteboard = { [weak self] in self?.copied.append($0) }
        store.openURLInBrowser = { [weak self] in self?.opened.append($0) }
    }

    var session: SessionRuntime { store.sessions[0] }
    var callingPaneID: UUID { session.tree.focusedPaneID }

    func start(port: Int = 8083, command: String = "go run .", split: ServerSplit? = nil, paneID: UUID? = nil, url: String? = nil) throws -> ServerXPCResult {
        try typed(store.startServerForXPC(ServerStartRequest(paneID: paneID ?? callingPaneID, port: port, command: command, workingDirectory: "/tmp", url: url, split: split)).get())
    }

    func start(port: Int = 8083, processView: Bool?) throws -> ServerXPCResult {
        try typed(store.startServerForXPC(ServerStartRequest(paneID: callingPaneID, port: port, command: "go run .", workingDirectory: "/tmp", processView: processView)).get())
    }

    func start(port: Int = 8083, name: String?) throws -> ServerXPCResult {
        try typed(store.startServerForXPC(ServerStartRequest(paneID: callingPaneID, port: port, command: "go run .", workingDirectory: "/tmp", name: name)).get())
    }

    /// A started server whose command still waits for its shell.
    func startWaiting(port: Int = 8083, command: String = "go run .") throws -> ServerXPCResult {
        try store.startServerForXPC(ServerStartRequest(paneID: callingPaneID, port: port, command: command, workingDirectory: "/tmp")).get()
    }

    /// `result` with its command typed, as once its shell is ready.
    func typed(_ result: ServerXPCResult) -> ServerXPCResult {
        type(result.entry)
        return result
    }

    func type(_ entry: ServerEntry) {
        (entry.backend as? TerminalTabServerBackend)?.noteTyped()
    }

    /// A started server, listening, with its Process Status Pane open.
    func listeningServer() async throws -> (result: ServerXPCResult, terminal: UUID, processPane: UUID) {
        ownsListener = true
        let result = try start()
        let terminal = try #require(store.serverReply(result).terminalPaneID)
        scanner.listener = FakeProcessTable.listener
        await result.entry.performTick()
        let processPane = try #require(processStatusPanes.first?.id)
        return (result, terminal, processPane)
    }

    /// A listening server whose terminal backend reruns through a fake sink,
    /// so a Restart reaches Starting again.
    func rerunnableListeningServer() async throws -> (result: ServerXPCResult, processPane: UUID) {
        let (result, _, processPane) = try await listeningServer()
        let tabID = try #require((result.entry.backend as? TerminalTabServerBackend)?.tabID)
        let sink = FakeServerTerminalSink()
        let table = try #require(processTables.last)
        sink.onRun = { _ in table.startServerJob(startSeconds: 100) }
        result.entry.replaceBackend(TerminalTabServerBackend(tabID: tabID, command: "go run .", workingDirectory: "/tmp", spawnBaseline: nil, lookup: { _ in sink }))
        await result.entry.performTick()
        return (result, processPane)
    }

    func stop(_ entry: ServerEntry, closeTerminal: Bool? = nil) async throws -> ServerReply {
        let result = try store.stopServerForXPC(ServerControlRequest(serverID: entry.id, closeTerminal: closeTerminal)).get()
        await entry.awaitPendingWork()
        return store.serverReply(result)
    }

    func terminalTab(_ result: ServerXPCResult) -> TabRuntime? {
        (result.entry.backend as? TerminalTabServerBackend).flatMap { store.tabRuntime(id: $0.tabID) }
    }

    /// Shares `port`; the fake scanner must report a listener first.
    func share(port: Int = 8083, name: String? = nil, processView: Bool? = nil, split: ServerSplit? = nil) async throws -> ServerXPCResult {
        try await store.shareServerForXPC(ServerShareRequest(paneID: callingPaneID, port: port, name: name, split: split, processView: processView)).get()
    }

    var processStatusPanes: [PaneRuntime] {
        session.tree.allPanes.filter { $0.kind == .processStatus }
    }

    func processTarget(_ id: UUID?) -> ProcessStatusPaneContent.Target? {
        (pane(id)?.content as? ProcessStatusPaneContent)?.target
    }

    func pane(_ id: UUID?) -> PaneRuntime? {
        session.tree.allPanes.first { $0.id == id }
    }
}

/// The direction of the split whose children are exactly `a` and `b`.
@MainActor
private func splitDirection(between a: UUID, and b: UUID, in node: SplitTreeNode) -> SplitDirection? {
    guard case .split(_, let direction, _, let left, let right) = node else { return nil }
    let leftIDs = Set(left.allLeafPanes.map(\.id)), rightIDs = Set(right.allLeafPanes.map(\.id))
    if (leftIDs.contains(a) && rightIDs.contains(b)) || (leftIDs.contains(b) && rightIDs.contains(a)) { return direction }
    return splitDirection(between: a, and: b, in: left) ?? splitDirection(between: a, and: b, in: right)
}

@MainActor
struct AppStateStoreServerTests {
    @Test func startRegistersAnEntryAndSplitsATerminalPaneRightOfTheCaller() throws {
        let fixture = ServerStoreFixture()
        let caller = fixture.callingPaneID
        let result = try fixture.start()
        let reply = fixture.store.serverReply(result)
        #expect(result.created)
        #expect(fixture.store.servers.entries.map(\.id) == [result.entry.id])
        #expect(reply.serverID == result.entry.id)
        let terminalID = try #require(reply.terminalPaneID)
        #expect(fixture.pane(terminalID)?.tabs.map(\.id) == reply.terminalTabID.map { [$0] })
        #expect(splitDirection(between: caller, and: terminalID, in: fixture.session.tree.root) == .horizontal)
        #expect(fixture.session.tree.allPanes.count == 2)
        #expect(fixture.session.tree.allPanes.allSatisfy { $0.kind == .terminal })
    }

    @Test func serverTerminalBaselineIsTheTabsOwn() throws {
        let fixture = ServerStoreFixture()
        let made = try #require(fixture.store.makeServerTerminal(from: fixture.callingPaneID, direction: .horizontal, workingDirectory: "/tmp"))
        #expect(made.spawnBaseline == made.tab.spawnBaseline)
    }

    @Test func startHonorsSplitDownOverride() throws {
        let fixture = ServerStoreFixture()
        let caller = fixture.callingPaneID
        let result = try fixture.start(split: .down)
        let terminalID = try #require(fixture.store.serverReply(result).terminalPaneID)
        #expect(splitDirection(between: caller, and: terminalID, in: fixture.session.tree.root) == .vertical)
    }

    @Test func startKeepsFocusOnTheCallingPane() throws {
        let fixture = ServerStoreFixture()
        let caller = fixture.callingPaneID
        _ = try fixture.start()
        #expect(fixture.session.tree.focusedPaneID == caller)
    }

    @Test func startTwiceOnSamePortReusesEntryAndTabAndRestarts() async throws {
        let fixture = ServerStoreFixture()
        let first = try fixture.start()
        let firstReply = fixture.store.serverReply(first)
        let paneCount = fixture.session.tree.allPanes.count
        let second = try fixture.start()
        #expect(fixture.store.servers.entries.count == 1)
        await second.entry.awaitPendingWork()
        #expect(!second.created)
        #expect(second.entry === first.entry)
        #expect(fixture.store.serverReply(second).terminalTabID == firstReply.terminalTabID)
        #expect(fixture.session.tree.allPanes.count == paneCount)
    }

    @Test func startOnSamePortWithNewCommandReplacesTheCommand() throws {
        let fixture = ServerStoreFixture()
        let first = try fixture.startWaiting(command: "go run .")
        _ = try fixture.startWaiting(command: "go run ./cmd/site")
        #expect(first.entry.backend.command == "go run ./cmd/site")
    }

    @Test func startAfterTerminalClosedRegistersAFreshEntry() async throws {
        let fixture = ServerStoreFixture()
        let first = try fixture.start()
        let oldTerminal = try #require(fixture.store.serverReply(first).terminalPaneID)
        fixture.session.tree.removePane(id: oldTerminal)
        await first.entry.performTick()
        #expect(fixture.store.servers.entries.isEmpty)
        let second = try fixture.start()
        #expect(second.created)
        #expect(second.entry.id != first.entry.id)
        let newTerminal = try #require(fixture.store.serverReply(second).terminalPaneID)
        #expect(newTerminal != oldTerminal)
    }

    @Test func differentPortsGetDifferentEntries() throws {
        let fixture = ServerStoreFixture()
        let a = try fixture.start(port: 8083)
        let b = try fixture.start(port: 8084)
        #expect(a.entry.id != b.entry.id)
        #expect(b.created)
        #expect(fixture.store.servers.entries.count == 2)
    }

    @Test func samePortFromAnotherSessionReusesTheEntry() throws {
        let fixture = ServerStoreFixture()
        let a = try fixture.start()
        let other = try #require(fixture.store.addSession(title: "Other"))
        let b = try fixture.start(paneID: other.tree.focusedPaneID)
        #expect(a.entry === b.entry)
        #expect(!b.created)
    }

    @Test func shareOfANonListeningPortFails() async {
        let fixture = ServerStoreFixture()
        let count = fixture.session.tree.allPanes.count
        await #expect(throws: ServerXPCError.nothingListening(8083)) { try await fixture.share() }
        #expect(fixture.store.servers.entries.isEmpty)
        #expect(fixture.session.tree.allPanes.count == count)
    }

    @Test func shareRegistersAnExternalEntryAndOpensOneProcessStatusPaneOnTheListener() async throws {
        let fixture = ServerStoreFixture()
        let caller = fixture.callingPaneID
        fixture.scanner.listener = FakeProcessTable.listener
        let result = try await fixture.share(name: "web")
        #expect(result.created)
        #expect(result.entry.backend.kind == .external)
        #expect(ServerEntryDisplay.name(for: result.entry) == "web")
        let reply = fixture.store.serverReply(result)
        #expect(reply.kind == .external)
        #expect(reply.name == "web")
        let processPane = try #require(reply.processPaneID)
        #expect(fixture.processStatusPanes.map(\.id) == [processPane])
        #expect(fixture.processTarget(processPane) == .pinned(FakeProcessTable.listener))
        #expect(splitDirection(between: caller, and: processPane, in: fixture.session.tree.root) == .horizontal)
        #expect(fixture.session.tree.focusedPaneID == caller)
    }

    @Test func shareReplyIsListeningWithThePidOfAnAlreadyListeningPort() async throws {
        let fixture = ServerStoreFixture()
        fixture.scanner.listener = FakeProcessTable.listener
        let reply = fixture.store.serverReply(try await fixture.share())
        #expect(reply.state == .listening)
        #expect(reply.pid == FakeProcessTable.listener)
    }

    @Test func shareOfAnAlreadySharedPortKeepsItsState() async throws {
        let fixture = ServerStoreFixture()
        fixture.scanner.listener = FakeProcessTable.listener
        let first = try await fixture.share()
        let second = try await fixture.share()
        #expect(!second.created)
        #expect(second.entry.state == first.entry.state)
        #expect(fixture.store.serverReply(second).pid == FakeProcessTable.listener)
    }

    @Test func repeatedShareReusesTheEntryAndTheProcessStatusPane() async throws {
        let fixture = ServerStoreFixture()
        fixture.scanner.listener = FakeProcessTable.listener
        let first = try await fixture.share()
        let second = try await fixture.share()
        #expect(second.entry === first.entry)
        #expect(!second.created)
        #expect(fixture.processStatusPanes.count == 1)
        #expect(fixture.store.serverReply(second).processPaneID == fixture.store.serverReply(first).processPaneID)
    }

    @Test func shareWithNoProcessViewOpensNoPane() async throws {
        let fixture = ServerStoreFixture()
        fixture.scanner.listener = FakeProcessTable.listener
        let count = fixture.session.tree.allPanes.count
        let result = try await fixture.share(processView: false)
        #expect(fixture.session.tree.allPanes.count == count)
        #expect(fixture.store.serverReply(result).processPaneID == nil)
    }

    @Test func shareAfterTheProcessStatusPaneWasClosedOpensANewOne() async throws {
        let fixture = ServerStoreFixture()
        fixture.scanner.listener = FakeProcessTable.listener
        let first = try #require(fixture.store.serverReply(try await fixture.share()).processPaneID)
        fixture.session.tree.removePane(id: first)
        #expect(fixture.processStatusPanes.isEmpty)
        let second = try #require(fixture.store.serverReply(try await fixture.share()).processPaneID)
        #expect(second != first)
        #expect(fixture.processStatusPanes.map(\.id) == [second])
    }

    @Test func shareOnAStartedPortReturnsTheManagedEntry() async throws {
        let fixture = ServerStoreFixture()
        let started = try fixture.start(processView: false)
        fixture.scanner.listener = FakeProcessTable.listener
        let shared = try await fixture.share()
        #expect(shared.entry === started.entry)
        #expect(!shared.created)
        #expect(shared.entry.backend.kind == .terminal)
    }

    @Test func stopRefusesASharedServer() async throws {
        let fixture = ServerStoreFixture()
        fixture.scanner.listener = FakeProcessTable.listener
        let entry = try await fixture.share().entry
        await entry.performTick()
        #expect(throws: ServerXPCError.notManaged) { try fixture.store.stopServerForXPC(ServerControlRequest(port: 8083)).get() }
        await entry.awaitPendingWork()
        #expect(fixture.signaller.sent.isEmpty)
        #expect(fixture.store.servers.entry(port: 8083) === entry)
    }

    @Test func restartRefusesASharedServer() async throws {
        let fixture = ServerStoreFixture()
        fixture.scanner.listener = FakeProcessTable.listener
        let entry = try await fixture.share().entry
        await entry.performTick()
        #expect(throws: ServerXPCError.notManaged) { try fixture.store.restartServerForXPC(ServerControlRequest(serverID: entry.id)).get() }
        await entry.awaitPendingWork()
        #expect(fixture.signaller.sent.isEmpty)
    }

    @Test func unshareRemovesASharedServerWithoutSignalling() async throws {
        let fixture = ServerStoreFixture()
        fixture.scanner.listener = FakeProcessTable.listener
        let shared = try await fixture.share()
        await shared.entry.performTick()
        let processPane = fixture.store.serverReply(shared).processPaneID
        let result = try fixture.store.unshareServerForXPC(ServerControlRequest(port: 8083)).get()
        #expect(result.entry === shared.entry)
        #expect(fixture.store.serverReply(result).state == .listening)
        #expect(fixture.store.servers.entries.isEmpty)
        #expect(fixture.signaller.sent.isEmpty)
        #expect(processPane != nil)
        #expect(fixture.processStatusPanes.isEmpty)
    }

    @Test func unshareRefusesAStartedServer() throws {
        let fixture = ServerStoreFixture()
        let started = try fixture.start()
        #expect(throws: ServerXPCError.managedServer) { try fixture.store.unshareServerForXPC(ServerControlRequest(serverID: started.entry.id)).get() }
        #expect(fixture.store.servers.entries.count == 1)
    }

    @Test func unshareFromTheRowMenuRemovesOnlySharedServers() async throws {
        let fixture = ServerStoreFixture()
        let started = try fixture.start(port: 8083)
        fixture.scanner.listener = FakeProcessTable.listener
        let shared = try await fixture.share(port: 9000)
        fixture.store.unshareServer(started.entry)
        fixture.store.unshareServer(shared.entry)
        #expect(fixture.store.servers.entries.map(\.id) == [started.entry.id])
        #expect(fixture.signaller.sent.isEmpty)
    }

    /// A program outside every Tab, such as a server the user runs in
    /// another app.
    static let foreignPid: pid_t = 100_050

    @Test func startOnAListedPortAppliesTheNewURL() throws {
        let fixture = ServerStoreFixture()
        _ = try fixture.start()
        let second = try fixture.start(url: "http://127.0.0.1:8083/admin")
        #expect(fixture.store.serverReply(second).url == "http://127.0.0.1:8083/admin")
    }

    @Test func startAgainWithoutAURLKeepsTheOldOne() throws {
        let fixture = ServerStoreFixture()
        _ = try fixture.start(url: "http://127.0.0.1:8083/admin")
        #expect(fixture.store.serverReply(try fixture.start()).url == "http://127.0.0.1:8083/admin")
    }

    @Test func shareOnAListedPortAppliesTheNewURL() async throws {
        let fixture = ServerStoreFixture()
        fixture.scanner.listener = FakeProcessTable.listener
        _ = try await fixture.share()
        let request = ServerShareRequest(paneID: fixture.callingPaneID, port: 8083, url: "http://127.0.0.1:8083/admin")
        let shared = try await fixture.store.shareServerForXPC(request).get()
        #expect(!shared.created)
        #expect(fixture.store.serverReply(shared).url == "http://127.0.0.1:8083/admin")
    }

    @Test(arguments: ["app.test", "ftp://localhost/", "http://", "not a url", ""])
    func anInvalidURLStartsNothing(_ url: String) async throws {
        let fixture = ServerStoreFixture()
        let panes = fixture.session.tree.allPanes.count
        #expect(throws: ServerXPCError.invalidURL(url)) { try fixture.start(url: url) }
        fixture.scanner.listener = FakeProcessTable.listener
        guard case .failure(.invalidURL) = await fixture.store.shareServerForXPC(ServerShareRequest(port: 8083, url: url)) else {
            Issue.record("share took \(url)")
            return
        }
        #expect(fixture.session.tree.allPanes.count == panes)
        #expect(fixture.store.servers.entries.isEmpty)
    }

    @Test func shareOfAPortWhoseListedServerDoesNotHoldItIsRefused() async throws {
        let fixture = ServerStoreFixture()
        fixture.ownsListener = true
        fixture.commandLine = "node server.js"
        _ = try fixture.start(name: "api")
        fixture.scanner.listener = Self.foreignPid
        await #expect(throws: ServerXPCError.listedPortHeld(port: 8083, name: "api", holder: ServerPortHolder(pid: Self.foreignPid, name: "node"))) {
            try await fixture.share()
        }
    }

    @Test func stopByTheMovedPortNamesTheListedOne() async throws {
        let fixture = ServerStoreFixture()
        fixture.ownsListener = true
        let entry = try fixture.start(port: 5173).entry
        fixture.scanner.ports = [FakeProcessTable.listener: [5174]]
        await entry.performTick()
        #expect(fixture.store.serverListItem(entry).otherPorts == [5174])
        #expect(throws: ServerXPCError.movedPort(listed: 5173, listens: 5174)) {
            try fixture.store.stopServerForXPC(ServerControlRequest(port: 5174)).get()
        }
    }

    @Test func startOnASharedPortThatStillListensFails() async throws {
        let fixture = ServerStoreFixture()
        fixture.scanner.listener = FakeProcessTable.listener
        let shared = try await fixture.share(processView: false)
        await shared.entry.performTick()
        let count = fixture.session.tree.allPanes.count
        #expect(throws: ServerXPCError.portShared(8083)) { try fixture.start() }
        #expect(shared.entry.backend.kind == .external)
        #expect(fixture.session.tree.allPanes.count == count)
        #expect(fixture.signaller.sent.isEmpty)
    }

    @Test func startOnASharedPortNoLongerListeningTakesItOver() async throws {
        let fixture = ServerStoreFixture()
        fixture.scanner.listener = FakeProcessTable.listener
        let shared = try await fixture.share(processView: false)
        fixture.scanner.listener = nil
        await shared.entry.performTick()
        let started = try fixture.start()
        #expect(started.entry === shared.entry)
        #expect(started.entry.backend.kind == .terminal)
        #expect(fixture.store.serverReply(started).terminalPaneID != nil)
        #expect(fixture.signaller.sent.isEmpty)
    }

    @Test func startOpensTheProcessStatusPaneOnceThePortListens() async throws {
        let fixture = ServerStoreFixture()
        let caller = fixture.callingPaneID
        let result = try fixture.start()
        let terminalID = try #require(fixture.store.serverReply(result).terminalPaneID)
        await result.entry.performTick()
        #expect(fixture.processStatusPanes.isEmpty)
        fixture.scanner.listener = FakeProcessTable.listener
        await result.entry.performTick()
        let processPane = try #require(fixture.processStatusPanes.first?.id)
        #expect(fixture.processStatusPanes.count == 1)
        #expect(fixture.processTarget(processPane) == .pinned(FakeProcessTable.listener))
        #expect(splitDirection(between: terminalID, and: processPane, in: fixture.session.tree.root) == .vertical)
        #expect(fixture.session.tree.focusedPaneID == caller)
        #expect(fixture.store.serverReply(result).processPaneID == processPane)
    }

    @Test func startWithNoProcessViewOpensNoPane() async throws {
        let fixture = ServerStoreFixture()
        let result = try fixture.start(processView: false)
        fixture.scanner.listener = FakeProcessTable.listener
        await result.entry.performTick()
        #expect(fixture.processStatusPanes.isEmpty)
    }

    @Test func restartRetargetsTheProcessStatusPaneToTheNewListener() async throws {
        let fixture = ServerStoreFixture()
        let result = try fixture.start()
        fixture.scanner.listener = FakeProcessTable.listener
        await result.entry.performTick()
        let processPane = try #require(fixture.processStatusPanes.first?.id)
        fixture.scanner.listener = 100_950
        await result.entry.performTick()
        #expect(fixture.processTarget(processPane) == .pinned(100_950))
        #expect(fixture.processStatusPanes.count == 1)
    }

    @Test func stopClosesTheProcessStatusPaneAndKeepsTheTerminal() async throws {
        let fixture = ServerStoreFixture()
        let (result, terminal, processPane) = try await fixture.listeningServer()
        let reply = try await fixture.stop(result.entry)
        #expect(result.entry.state == .stopped(exitCode: nil, reason: .requested))
        #expect(fixture.pane(processPane) == nil)
        #expect(fixture.pane(terminal) != nil)
        #expect(reply.closedPaneIDs == [processPane])
        #expect(reply.closedTabIDs == nil)
        #expect(reply.processPanePending == nil)
    }

    @Test func serverStopWithCloseTerminalStillClosesTheServersTab() async throws {
        let fixture = ServerStoreFixture()
        let (result, _, _) = try await fixture.listeningServer()
        let tab = try #require(fixture.terminalTab(result))
        tab.terminalDelegate.surfaceDidAttach()
        #expect(tab.commandRun.phase == .none)
        let reply = try await fixture.stop(result.entry, closeTerminal: true)
        #expect(reply.closedTabIDs == [tab.id])
        #expect(fixture.store.tabRuntime(id: tab.id) == nil)
    }

    @Test func stopWithCloseTerminalClosesTheTerminalTabAndPane() async throws {
        let fixture = ServerStoreFixture()
        let (result, terminal, processPane) = try await fixture.listeningServer()
        let tabID = try #require(fixture.store.serverReply(result).terminalTabID)
        let reply = try await fixture.stop(result.entry, closeTerminal: true)
        #expect(fixture.pane(processPane) == nil)
        #expect(fixture.pane(terminal) == nil)
        #expect(fixture.session.tree.allPanes.map(\.id) == [fixture.callingPaneID])
        #expect(reply.closedPaneIDs == [processPane, terminal])
        #expect(reply.closedTabIDs == [tabID])
    }


    @Test func stopWithCloseTerminalReportsTheTerminalTabsRemovedBellRows() async throws {
        let fixture = ServerStoreFixture()
        let (result, _, _) = try await fixture.listeningServer()
        let tabID = try #require(fixture.store.serverReply(result).terminalTabID)
        fixture.store.seedBellRow(tabID: tabID)
        fixture.store.seedBellRow(tabID: tabID, seen: true)
        let kept = fixture.store.seedBellRow(tabID: UUID())
        let reply = try await fixture.stop(result.entry, closeTerminal: true)
        #expect(reply.closedTabIDs == [tabID])
        #expect(reply.removedBellCount == 2)
        #expect(reply.removedUnreadBellCount == 1)
        #expect(fixture.store.bellFeed.entries.map(\.id) == [kept.id])
    }

    @Test func stopWithoutCloseTerminalReportsNoRemovedBellRows() async throws {
        let fixture = ServerStoreFixture()
        let (result, _, _) = try await fixture.listeningServer()
        let tabID = try #require(fixture.store.serverReply(result).terminalTabID)
        let row = fixture.store.seedBellRow(tabID: tabID)
        let reply = try await fixture.stop(result.entry)
        #expect(reply.removedBellCount == nil)
        #expect(reply.removedUnreadBellCount == nil)
        #expect(fixture.store.bellFeed.entries.map(\.id) == [row.id])
    }

    @Test func stopWithCloseTerminalKeepsAPaneThatHasOtherTabs() async throws {
        let fixture = ServerStoreFixture()
        let (result, terminal, processPane) = try await fixture.listeningServer()
        let tabID = try #require(fixture.store.serverReply(result).terminalTabID)
        let extra = try #require(fixture.store.addTab(toPaneID: terminal))
        let reply = try await fixture.stop(result.entry, closeTerminal: true)
        #expect(fixture.pane(terminal)?.tabs.map(\.id) == [extra.id])
        #expect(reply.closedTabIDs == [tabID])
        #expect(reply.closedPaneIDs == [processPane])
    }

    @Test func stopKeepsAProcessStatusPaneTheUserRetargeted() async throws {
        let fixture = ServerStoreFixture()
        let (result, terminal, processPane) = try await fixture.listeningServer()
        let content = try #require(fixture.pane(processPane)?.content as? ProcessStatusPaneContent)
        content.retarget(to: .pinned(100_950))
        let reply = try await fixture.stop(result.entry)
        #expect(fixture.pane(processPane) != nil)
        #expect(fixture.pane(terminal) != nil)
        #expect(reply.closedPaneIDs == nil)
    }

    @Test func stopKeepsAProcessStatusPaneThatIsTheOnlyPaneInItsSession() async throws {
        let fixture = ServerStoreFixture()
        let (result, _, processPane) = try await fixture.listeningServer()
        let other = try #require(fixture.store.addSession(title: "Other"))
        let otherTerminal = other.tree.focusedPaneID
        let lone = try #require(fixture.store.splitPane(id: otherTerminal, direction: .vertical, kind: .processStatus, processStatusPid: FakeProcessTable.listener))
        other.tree.removePane(id: otherTerminal)
        fixture.session.tree.removePane(id: processPane)
        result.entry.processStatusPaneID = lone
        let reply = try await fixture.stop(result.entry)
        #expect(other.tree.allPanes.map(\.id) == [lone])
        #expect(reply.closedPaneIDs == nil)
    }

    @Test func unshareClosesTheProcessStatusPane() async throws {
        let fixture = ServerStoreFixture()
        fixture.scanner.listener = FakeProcessTable.listener
        let processPane = try #require(fixture.store.serverReply(try await fixture.share()).processPaneID)
        let result = try fixture.store.unshareServerForXPC(ServerControlRequest(port: 8083)).get()
        #expect(fixture.pane(processPane) == nil)
        #expect(fixture.pane(fixture.callingPaneID) != nil)
        #expect(fixture.store.serverReply(result).closedPaneIDs == [processPane])
    }

    @Test func removeFromListClosesTheProcessStatusPane() async throws {
        let fixture = ServerStoreFixture()
        fixture.scanner.listener = FakeProcessTable.listener
        let shared = try await fixture.share()
        let processPane = try #require(fixture.store.serverReply(shared).processPaneID)
        fixture.store.unshareServer(shared.entry)
        #expect(fixture.store.servers.entries.isEmpty)
        #expect(fixture.pane(processPane) == nil)
        #expect(fixture.pane(fixture.callingPaneID) != nil)
    }

    @Test func unshareKeepsAProcessStatusPaneTheUserRetargeted() async throws {
        let fixture = ServerStoreFixture()
        fixture.scanner.listener = FakeProcessTable.listener
        let processPane = try #require(fixture.store.serverReply(try await fixture.share()).processPaneID)
        let content = try #require(fixture.pane(processPane)?.content as? ProcessStatusPaneContent)
        content.retarget(to: .pinned(100_950))
        let result = try fixture.store.unshareServerForXPC(ServerControlRequest(port: 8083)).get()
        #expect(fixture.pane(processPane) != nil)
        #expect(fixture.store.serverReply(result).closedPaneIDs == nil)
    }

    @Test func aCrashedServerClosesItsProcessStatusPane() async throws {
        let fixture = ServerStoreFixture()
        let (result, terminal, processPane) = try await fixture.listeningServer()
        result.entry.receive(.commandFinished(exitCode: 1))
        #expect(result.entry.state == .crashed(exitCode: 1))
        #expect(fixture.store.servers.entries.isEmpty)
        #expect(fixture.pane(processPane) == nil)
        #expect(fixture.pane(terminal) != nil)
    }

    @Test func aServerThatExitsByItselfClosesItsProcessStatusPane() async throws {
        let fixture = ServerStoreFixture()
        let (result, terminal, processPane) = try await fixture.listeningServer()
        result.entry.receive(.commandFinished(exitCode: 0))
        #expect(fixture.store.servers.entries.isEmpty)
        #expect(fixture.pane(processPane) == nil)
        #expect(fixture.pane(terminal) != nil)
    }

    @Test func closingTheServerTerminalClosesItsProcessStatusPane() async throws {
        let fixture = ServerStoreFixture()
        let (result, _, processPane) = try await fixture.listeningServer()
        let tabID = try #require(fixture.store.serverReply(result).terminalTabID)
        _ = fixture.store.closeTabForXPC(id: tabID)
        await result.entry.performTick()
        #expect(result.entry.state == .stopped(exitCode: nil, reason: .terminalClosed))
        #expect(fixture.store.servers.entries.isEmpty)
        #expect(fixture.pane(processPane) == nil)
    }

    @Test func aCrashKeepsAProcessStatusPaneThatIsTheOnlyPaneInItsSession() async throws {
        let fixture = ServerStoreFixture()
        let (result, _, processPane) = try await fixture.listeningServer()
        let other = try #require(fixture.store.addSession(title: "Other"))
        let otherTerminal = other.tree.focusedPaneID
        let lone = try #require(fixture.store.splitPane(id: otherTerminal, direction: .vertical, kind: .processStatus, processStatusPid: FakeProcessTable.listener))
        other.tree.removePane(id: otherTerminal)
        fixture.session.tree.removePane(id: processPane)
        result.entry.processStatusPaneID = lone
        result.entry.receive(.commandFinished(exitCode: 1))
        #expect(fixture.store.servers.entries.isEmpty)
        #expect(other.tree.allPanes.map(\.id) == [lone])
    }

    @Test func aCrashKeepsAProcessStatusPaneTheUserRetargeted() async throws {
        let fixture = ServerStoreFixture()
        let (result, _, processPane) = try await fixture.listeningServer()
        let content = try #require(fixture.pane(processPane)?.content as? ProcessStatusPaneContent)
        content.retarget(to: .pinned(100_950))
        result.entry.receive(.commandFinished(exitCode: 1))
        #expect(fixture.store.servers.entries.isEmpty)
        #expect(fixture.pane(processPane) != nil)
    }

    @Test func aStopReplyDoesNotListTheProcessStatusPaneTwice() async throws {
        let fixture = ServerStoreFixture()
        let (result, _, processPane) = try await fixture.listeningServer()
        let reply = try await fixture.stop(result.entry)
        #expect(fixture.store.servers.entries.isEmpty)
        #expect(reply.closedPaneIDs == [processPane])
    }

    @Test func stopFromTheServersListClosesTheProcessStatusPane() async throws {
        let fixture = ServerStoreFixture()
        let (result, terminal, processPane) = try await fixture.listeningServer()
        result.entry.stop()
        await result.entry.awaitPendingWork()
        #expect(fixture.pane(processPane) == nil)
        #expect(fixture.pane(terminal) != nil)
    }

    @Test func refusedStopClosesNothing() async throws {
        let fixture = ServerStoreFixture()
        let result = try fixture.start()
        let terminal = try #require(fixture.store.serverReply(result).terminalPaneID)
        fixture.scanner.listener = FakeProcessTable.listener
        await result.entry.performTick()
        let processPane = try #require(fixture.processStatusPanes.first?.id)
        let reply = try await fixture.stop(result.entry, closeTerminal: true)
        #expect(result.entry.stopRefusal != nil)
        #expect(fixture.pane(processPane) != nil)
        #expect(fixture.pane(terminal) != nil)
        #expect(reply.closedPaneIDs == nil)
        #expect(reply.closedTabIDs == nil)
    }

    @Test func aRefusedCloseTerminalStopDoesNotCarryOverToAServersListStop() async throws {
        let fixture = ServerStoreFixture()
        let result = try fixture.start()
        let entry = result.entry
        let terminal = try #require(fixture.store.serverReply(result).terminalPaneID)
        let tabID = try #require(fixture.store.serverReply(result).terminalTabID)
        fixture.scanner.listener = FakeProcessTable.listener
        await entry.performTick()
        let processPane = try #require(fixture.processStatusPanes.first?.id)
        _ = try await fixture.stop(entry, closeTerminal: true)
        #expect(entry.stopRefusal != nil)
        #expect(fixture.pane(processPane) != nil)
        #expect(fixture.pane(terminal) != nil)

        let table = try #require(fixture.processTables.last)
        table.environments[FakeProcessTable.shell] = ["HOME=/tmp", ServerJobResolver.tabEnvironmentEntry(tabID)]
        await entry.performTick()
        try #require(entry.stopRefusal == nil)
        try #require(entry.canStop)

        entry.stop()
        await entry.awaitPendingWork()
        guard case .stopped(_, .requested) = entry.state else {
            Issue.record("expected a requested stop, got \(entry.state)")
            return
        }
        #expect(fixture.pane(processPane) == nil)
        #expect(fixture.pane(terminal)?.tabs.contains { $0.id == tabID } == true)
        #expect(entry.closedOnStop.tabIDs.isEmpty)
    }

    @Test func aCloseTerminalStopThatReturnedEarlyDoesNotCarryOverToAServersListStop() async throws {
        let fixture = ServerStoreFixture()
        let result = try fixture.start()
        let entry = result.entry
        let terminal = try #require(fixture.store.serverReply(result).terminalPaneID)
        let tabID = try #require(fixture.store.serverReply(result).terminalTabID)
        fixture.scanner.listener = FakeProcessTable.listener
        await entry.performTick()
        entry.stop()
        await entry.awaitPendingWork()
        try #require(entry.stopRefusal != nil)
        try #require(!entry.canStop)
        _ = try await fixture.stop(entry, closeTerminal: true)
        #expect(fixture.pane(terminal) != nil)

        let table = try #require(fixture.processTables.last)
        table.environments[FakeProcessTable.shell] = ["HOME=/tmp", ServerJobResolver.tabEnvironmentEntry(tabID)]
        await entry.performTick()
        try #require(entry.canStop)
        entry.stop()
        await entry.awaitPendingWork()
        #expect(fixture.signaller.signals == [SIGINT])
        #expect(fixture.pane(terminal)?.tabs.contains { $0.id == tabID } == true)
        #expect(entry.closedOnStop.tabIDs.isEmpty)
    }

    @Test func startReplyEchoesPortCommandAndCwd() throws {
        let fixture = ServerStoreFixture()
        let result = try fixture.start(port: 8090, command: "go run .")
        let reply = fixture.store.serverReply(result)
        let item = fixture.store.serverListItem(result.entry)
        #expect(reply.port == 8090)
        #expect(reply.command == "go run .")
        #expect(reply.cwd == "/tmp")
        #expect(reply.port == item.port && reply.command == item.command && reply.cwd == item.cwd)
        #expect(reply.signal == nil)
    }

    @Test func restartReplyEchoesPortCommandAndCwd() async throws {
        let fixture = ServerStoreFixture()
        let (result, _) = try await fixture.rerunnableListeningServer()
        let restarted = try fixture.store.restartServerForXPC(ServerControlRequest(serverID: result.entry.id)).get()
        await result.entry.awaitPendingWork()
        let reply = fixture.store.serverReply(restarted)
        #expect(reply.port == 8083)
        #expect(reply.command == "go run .")
        #expect(reply.cwd == "/tmp")
    }

    @Test func stopReplyCarriesSIGINTWhenBattysStopEndedTheProcess() async throws {
        let fixture = ServerStoreFixture()
        let (result, _, _) = try await fixture.listeningServer()
        let reply = try await fixture.stop(result.entry)
        #expect(fixture.signaller.signals == [SIGINT])
        #expect(reply.signal == .sigint)
    }

    @Test func stopReplyWithNothingToSignalHasNoSignal() async throws {
        let fixture = ServerStoreFixture()
        let result = try fixture.start()
        let reply = try await fixture.stop(result.entry)
        #expect(fixture.signaller.signals.isEmpty)
        #expect(reply.signal == nil)
    }

    @Test func restartReplyCarriesTheStopSignal() async throws {
        let fixture = ServerStoreFixture()
        let (result, _) = try await fixture.rerunnableListeningServer()
        let restarted = try fixture.store.restartServerForXPC(ServerControlRequest(serverID: result.entry.id)).get()
        await result.entry.awaitPendingWork()
        #expect(fixture.store.serverReply(restarted).signal == .sigint)
    }

    @Test func listItemCarriesTheTerminalTabID() async throws {
        let fixture = ServerStoreFixture()
        let result = try fixture.start()
        let tabID = fixture.store.serverListItem(result.entry).terminalTabID
        #expect(tabID != nil)
        #expect(tabID == fixture.store.serverReply(result).terminalTabID)
        let sharing = ServerStoreFixture()
        sharing.scanner.listener = FakeProcessTable.listener
        let shared = try await sharing.share()
        #expect(sharing.store.serverListItem(shared.entry).terminalTabID == nil)
    }

    @Test func shareReplyNeverCarriesAStopSignal() async throws {
        let fixture = ServerStoreFixture()
        let (result, _) = try await fixture.rerunnableListeningServer()
        _ = try fixture.store.restartServerForXPC(ServerControlRequest(serverID: result.entry.id)).get()
        await result.entry.awaitPendingWork()
        #expect(result.entry.stopSignal == SIGINT)
        let shared = try await fixture.share()
        #expect(shared.entry === result.entry)
        #expect(fixture.store.serverReply(shared).signal == nil)
    }

    @Test func startReusingARestartedServerCarriesNoStopSignal() async throws {
        let fixture = ServerStoreFixture()
        let (result, _) = try await fixture.rerunnableListeningServer()
        _ = try fixture.store.restartServerForXPC(ServerControlRequest(serverID: result.entry.id)).get()
        await result.entry.awaitPendingWork()
        await result.entry.performTick()
        let reused = try fixture.start()
        await reused.entry.awaitPendingWork()
        #expect(reused.entry === result.entry)
        #expect(!reused.created)
        #expect(reused.entry.stopSignal == SIGINT)
        #expect(fixture.store.serverReply(reused).signal == nil)
    }

    @Test func restartKeepsTheProcessStatusPane() async throws {
        let fixture = ServerStoreFixture()
        let (result, processPane) = try await fixture.rerunnableListeningServer()
        _ = try fixture.store.restartServerForXPC(ServerControlRequest(serverID: result.entry.id)).get()
        await result.entry.awaitPendingWork()
        #expect(fixture.signaller.signals == [SIGINT])
        #expect(fixture.processStatusPanes.map(\.id) == [processPane])
        #expect(result.entry.processStatusPaneID == processPane)
        #expect(result.entry.closedOnStop == ServerStopClosures())
    }

    @Test func startReplyIsPendingUntilTheProcessStatusPaneOpens() async throws {
        let fixture = ServerStoreFixture()
        let result = try fixture.start()
        #expect(fixture.store.serverReply(result).processPanePending == true)
        #expect(fixture.store.serverReply(result).processPaneID == nil)
        fixture.scanner.listener = FakeProcessTable.listener
        await result.entry.performTick()
        #expect(fixture.store.serverReply(result).processPanePending == nil)
        #expect(fixture.store.serverReply(result).processPaneID != nil)
        let skipped = try fixture.start(port: 8084, processView: false)
        #expect(fixture.store.serverReply(skipped).processPanePending == nil)
    }

    @Test func startWithNameTitlesTheTerminalTab() throws {
        let fixture = ServerStoreFixture()
        let result = try fixture.start(name: "s5-api")
        #expect(fixture.terminalTab(result)?.titleOverride == "s5-api")
    }

    @Test func startWithoutNameLeavesTheTabTitleUnset() throws {
        let fixture = ServerStoreFixture()
        let result = try fixture.start()
        let tab = try #require(fixture.terminalTab(result))
        #expect(tab.titleOverride == nil)
    }

    @Test func startAgainWithANewNameRetitlesAnUnrenamedTab() throws {
        let fixture = ServerStoreFixture()
        let result = try fixture.start(name: "api")
        _ = try fixture.start(name: "web")
        #expect(fixture.terminalTab(result)?.titleOverride == "web")
        #expect(result.entry.customName == "web")
    }

    @Test func startAgainWithANewNameKeepsTheUsersRename() throws {
        let fixture = ServerStoreFixture()
        let result = try fixture.start(name: "api")
        let tab = try #require(fixture.terminalTab(result))
        fixture.store.renameTab(tab, to: "mine")
        _ = try fixture.start(name: "web")
        #expect(tab.titleOverride == "mine")
        #expect(result.entry.customName == "web")
    }

    @Test func aClosedProcessStatusPaneIsNotReopenedOnTheNextListener() async throws {
        let fixture = ServerStoreFixture()
        let result = try fixture.start()
        fixture.scanner.listener = FakeProcessTable.listener
        await result.entry.performTick()
        let processPane = try #require(fixture.processStatusPanes.first?.id)
        fixture.session.tree.removePane(id: processPane)
        fixture.scanner.listener = 100_950
        await result.entry.performTick()
        #expect(fixture.processStatusPanes.isEmpty)
    }

    @Test func listReturnsEveryServerInRegistrationOrder() async throws {
        let fixture = ServerStoreFixture()
        let started = try fixture.start(port: 8083)
        fixture.scanner.listener = FakeProcessTable.listener
        let shared = try await fixture.share(port: 9000, name: "web")
        let reply = try fixture.store.listServersForXPC().get()
        #expect(reply.servers.map(\.serverID) == [started.entry.id, shared.entry.id])
        #expect(reply.servers.map(\.kind) == [.terminal, .external])
        #expect(reply.servers.map(\.port) == [8083, 9000])
        #expect(reply.servers[1].name == "web")
        #expect(reply.servers[0].terminalPaneID != nil)
        #expect(reply.servers[1].processPaneID != nil)
        #expect(reply.servers.allSatisfy { $0.tailnetURL == nil })
    }

    @Test func listItemCarriesSessionCommandCwdAndStartedAt() throws {
        let fixture = ServerStoreFixture()
        let result = try fixture.store.startServerForXPC(ServerStartRequest(paneID: fixture.callingPaneID, port: 8090, command: "python3 -m http.server 8090", workingDirectory: "/tmp/project")).get()
        let item = fixture.store.serverListItem(result.entry)
        #expect(item.sessionID == fixture.session.id)
        #expect(item.command == "python3 -m http.server 8090")
        #expect(item.cwd == "/tmp/project")
        #expect(item.root == nil)
        #expect(item.startedAt == "1970-01-01T00:00:00Z")
    }

    @Test func listItemSessionIDIsTheProcessStatusPanesForASharedServer() async throws {
        let fixture = ServerStoreFixture()
        fixture.scanner.listener = FakeProcessTable.listener
        let shared = try await fixture.share()
        let item = fixture.store.serverListItem(shared.entry)
        #expect(item.processPaneID != nil)
        #expect(item.sessionID == fixture.session.id)
        #expect(item.cwd == nil)
    }

    @Test func startReplyCarriesTheCallingSessionID() throws {
        let fixture = ServerStoreFixture()
        let result = try fixture.start()
        #expect(fixture.store.serverReply(result).sessionID == fixture.session.id)
    }

    @Test func stopReplyCarriesTheOwningSessionID() async throws {
        let fixture = ServerStoreFixture()
        let (result, _, _) = try await fixture.listeningServer()
        let reply = try await fixture.stop(result.entry, closeTerminal: true)
        #expect(reply.sessionID == fixture.session.id)
    }

    @Test func shareReplyCarriesTheProcessPanesSessionID() async throws {
        let fixture = ServerStoreFixture()
        fixture.scanner.listener = FakeProcessTable.listener
        let shared = try await fixture.share()
        let reply = fixture.store.serverReply(shared)
        #expect(reply.processPaneID != nil)
        #expect(reply.sessionID == fixture.session.id)
    }

    @Test func replyAndListCarryHTTPStatusOnceTheProbeAnswers() async throws {
        let fixture = ServerStoreFixture()
        fixture.probe.result = .answered(status: 404)
        let result = try fixture.start()
        #expect(fixture.store.serverReply(result).httpStatus == nil)
        #expect(fixture.store.serverListItem(result.entry).httpStatus == nil)
        fixture.scanner.listener = FakeProcessTable.listener
        await result.entry.performTick()
        #expect(fixture.store.serverReply(result).httpStatus == 404)
        #expect(fixture.store.serverListItem(result.entry).httpStatus == 404)
    }

    @Test func httpStatusIsNilAfterTheProbeStopsAnswering() async throws {
        let fixture = ServerStoreFixture()
        fixture.probe.result = .answered(status: 200)
        let result = try fixture.start()
        fixture.scanner.listener = FakeProcessTable.listener
        await result.entry.performTick()
        #expect(fixture.store.serverReply(result).httpStatus == 200)
        fixture.probe.result = .noResponse("refused")
        let probesBefore = fixture.probe.probes
        for _ in 0..<ServerEntry.probeEveryTicks where fixture.probe.probes == probesBefore {
            await result.entry.performTick()
        }
        #expect(fixture.probe.probes > probesBefore)
        #expect(fixture.store.serverReply(result).httpStatus == nil)
        #expect(fixture.store.serverListItem(result.entry).httpStatus == nil)
    }

    @Test func restartMovesStartedAtForward() async throws {
        let fixture = ServerStoreFixture()
        let (result, _) = try await fixture.rerunnableListeningServer()
        let before = result.entry.startedAt
        await fixture.clock.advance(by: .seconds(90))
        _ = try fixture.store.restartServerForXPC(ServerControlRequest(serverID: result.entry.id)).get()
        await result.entry.awaitPendingWork()
        #expect(result.entry.startedAt == before.addingTimeInterval(90))
        #expect(result.entry.state == .starting)
        #expect(fixture.store.serverListItem(result.entry).startedAt == "1970-01-01T00:01:30Z")
    }

    @Test func stopAndRestartResolveByPortAppWide() async throws {
        let fixture = ServerStoreFixture()
        let started = try fixture.startWaiting()
        let other = try #require(fixture.store.addSession(title: "Other"))
        let restarted = try fixture.store.restartServerForXPC(ServerControlRequest(paneID: other.tree.focusedPaneID, port: 8083)).get()
        #expect(restarted.entry === started.entry)
        await restarted.entry.awaitPendingWork()
        let second = try fixture.startWaiting(port: 8084)
        let stopped = try fixture.store.stopServerForXPC(ServerControlRequest(paneID: other.tree.focusedPaneID, port: 8084)).get()
        #expect(stopped.entry === second.entry)
        await stopped.entry.awaitPendingWork()
        #expect(stopped.entry.state == .stopped(exitCode: nil, reason: .requested))
        #expect(fixture.store.servers.entry(port: 8084) == nil)
    }

    @Test func stopResolvesByServerID() async throws {
        let fixture = ServerStoreFixture()
        let started = try fixture.startWaiting()
        let stopped = try fixture.store.stopServerForXPC(ServerControlRequest(serverID: started.entry.id)).get()
        #expect(stopped.entry === started.entry)
        await stopped.entry.awaitPendingWork()
        #expect(fixture.store.servers.entry(id: started.entry.id) == nil)
    }

    @Test func unknownPortIsAFailure() {
        let fixture = ServerStoreFixture()
        #expect(throws: ServerXPCError.unknownServer) {
            try fixture.store.stopServerForXPC(ServerControlRequest(paneID: fixture.callingPaneID, port: 9999)).get()
        }
        #expect(throws: ServerXPCError.unknownServer) {
            try fixture.store.stopServerForXPC(ServerControlRequest(serverID: UUID())).get()
        }
    }
}

@MainActor
struct ServerTailnetVerbTests {
    @Test func tailnetVerbOnAnUnknownServerFails() async {
        let fixture = ServerStoreFixture()
        await #expect(throws: ServerXPCError.unknownServer) { try await fixture.store.tailnetServerForXPC(ServerTailnetRequest(port: 3000)).get() }
        #expect(fixture.tailscale.serveCalls.isEmpty)
    }

    @Test func shareWithTailnetSharesAfterRegistering() async throws {
        let fixture = ServerStoreFixture()
        fixture.scanner.listener = FakeProcessTable.listener
        let result = try await fixture.store.shareServerForXPC(ServerShareRequest(paneID: fixture.callingPaneID, port: 3000, processView: false, tailnet: true)).get()
        let reply = fixture.store.serverReply(result)
        #expect(reply.tailnetURL == "https://host.tailnet.ts.net:3000/")
        #expect(reply.tailnetError == nil)
        #expect(fixture.tailscale.serveCalls == [TailscaleArgs.serveOn(port: 3000)])
    }

    @Test func shareWithTailnetFailureKeepsTheShareAndReportsTheError() async throws {
        let fixture = ServerStoreFixture()
        fixture.tailscale.status = TailscaleFixtures.loggedOut
        fixture.scanner.listener = FakeProcessTable.listener
        let result = try await fixture.store.shareServerForXPC(ServerShareRequest(paneID: fixture.callingPaneID, port: 3000, processView: false, tailnet: true)).get()
        let reply = fixture.store.serverReply(result)
        #expect(fixture.store.servers.entries.map(\.id) == [result.entry.id])
        #expect(reply.tailnetURL == nil)
        #expect(reply.tailnetError == TailnetError.loggedOut.message)
    }

    @Test func listIncludesTheTailnetURL() async throws {
        let fixture = ServerStoreFixture()
        fixture.scanner.listener = FakeProcessTable.listener
        _ = try await fixture.share(port: 3000, processView: false)
        _ = try await fixture.store.tailnetServerForXPC(ServerTailnetRequest(port: 3000)).get()
        let list = try fixture.store.listServersForXPC().get()
        #expect(list.servers.map(\.tailnetURL) == ["https://host.tailnet.ts.net:3000/"])
    }

    @Test func tailnetOffOnAServerNotSharedIsANoOp() async throws {
        let fixture = ServerStoreFixture()
        fixture.scanner.listener = FakeProcessTable.listener
        _ = try await fixture.share(port: 3000, processView: false)
        let result = try await fixture.store.tailnetServerForXPC(ServerTailnetRequest(port: 3000, off: true)).get()
        #expect(result.entry.tailnetURL == nil)
        #expect(fixture.tailscale.serveCalls.isEmpty)
    }
}

@MainActor
struct ServerEntryActionsTests {
    @Test func copyURLWritesTheLoopbackURL() throws {
        let fixture = ServerStoreFixture()
        let entry = try fixture.start(port: 8123).entry
        fixture.store.copyServerURL(entry)
        #expect(fixture.copied == ["http://127.0.0.1:8123/"])
    }

    @Test func copyURLUsesAnExplicitURL() throws {
        let fixture = ServerStoreFixture()
        let entry = try fixture.start(url: "http://localhost:8083/app").entry
        fixture.store.copyServerURL(entry)
        #expect(fixture.copied == ["http://localhost:8083/app"])
    }

    @Test func copyTailnetURLDoesNothingWithoutOne() throws {
        let fixture = ServerStoreFixture()
        let entry = try fixture.start().entry
        fixture.store.copyServerTailnetURL(entry)
        #expect(fixture.copied.isEmpty)
    }

    @Test func openTailnetURLDoesNothingWithoutOne() throws {
        let fixture = ServerStoreFixture()
        let entry = try fixture.start().entry
        fixture.store.openServerTailnetURLInBrowser(entry)
        #expect(fixture.opened.isEmpty)
    }

    @Test func openTailnetURLOpensTheTailnetURL() async throws {
        let fixture = ServerStoreFixture()
        fixture.scanner.listener = FakeProcessTable.listener
        let result = try await fixture.store.shareServerForXPC(ServerShareRequest(paneID: fixture.callingPaneID, port: 3000, processView: false, tailnet: true)).get()
        fixture.store.openServerTailnetURLInBrowser(result.entry)
        #expect(fixture.opened.map(\.absoluteString) == ["https://host.tailnet.ts.net:3000/"])
    }

    @Test func copyTailnetURLCopiesTheTailnetURL() async throws {
        let fixture = ServerStoreFixture()
        fixture.scanner.listener = FakeProcessTable.listener
        let result = try await fixture.store.shareServerForXPC(ServerShareRequest(paneID: fixture.callingPaneID, port: 3000, processView: false, tailnet: true)).get()
        fixture.store.copyServerTailnetURL(result.entry)
        #expect(fixture.copied == ["https://host.tailnet.ts.net:3000/"])
    }

    @Test func openInBrowserOpensTheEntryURL() throws {
        let fixture = ServerStoreFixture()
        let entry = try fixture.start(port: 8124).entry
        fixture.store.openServerInBrowser(entry)
        #expect(fixture.opened.map(\.absoluteString) == ["http://127.0.0.1:8124/"])
    }

    @Test func showTerminalJumpsToTheServersTab() throws {
        let fixture = ServerStoreFixture()
        let caller = fixture.callingPaneID
        let result = try fixture.start()
        let reply = fixture.store.serverReply(result)
        let terminalID = try #require(reply.terminalPaneID)
        #expect(fixture.session.tree.focusedPaneID == caller)
        fixture.store.showServerTerminal(result.entry)
        #expect(fixture.session.tree.focusedPaneID == terminalID)
        #expect(fixture.pane(terminalID)?.activeTabID == reply.terminalTabID)
    }

    @Test func showServerTerminalInAnotherWindowBringsItForward() throws {
        let fixture = ServerStoreFixture()
        let entry = try fixture.start().entry
        let tabID = try #require(fixture.store.serverTerminalTabID(entry))
        let owner = fixture.store.windows[0]
        let other = fixture.store.openWindowRuntime(for: WindowID())
        // Never shown. A registered Window is the one the user last used.
        let nsWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        nsWindow.isReleasedWhenClosed = false
        fixture.store.keyWindowProvider = { nil }
        fixture.store.registerNSWindow(nsWindow, for: other.id)
        #expect(fixture.store.defaultTargetWindow() === other, "precondition")
        var activated: [WindowID] = []
        fixture.store.windowActivationObserver = { activated.append($0.id) }
        fixture.store.showServerTerminal(entry)
        #expect(activated == [owner.id])
        #expect(owner.locate(tabID: tabID)?.isFocused == true)
    }

    @Test func showServerTerminalInThisWindowActivatesNothing() throws {
        let fixture = ServerStoreFixture()
        let entry = try fixture.start().entry
        let tabID = try #require(fixture.store.serverTerminalTabID(entry))
        _ = fixture.store.openWindowRuntime(for: WindowID())
        #expect(fixture.store.defaultTargetWindow() === fixture.store.windows[0], "precondition")
        var activated: [WindowID] = []
        fixture.store.windowActivationObserver = { activated.append($0.id) }
        fixture.store.showServerTerminal(entry)
        #expect(activated.isEmpty)
        #expect(fixture.store.windows[0].locate(tabID: tabID)?.isFocused == true)
    }

    @Test func showTerminalIsANoOpForASharedServer() async throws {
        let fixture = ServerStoreFixture()
        let caller = fixture.callingPaneID
        fixture.scanner.listener = FakeProcessTable.listener
        let entry = try await fixture.share(processView: false).entry
        #expect(fixture.store.serverTerminalTabID(entry) == nil)
        fixture.store.showServerTerminal(entry)
        #expect(fixture.session.tree.focusedPaneID == caller)
    }

    @Test func rowOffersStopAndRestartOnlyForManagedKinds() {
        #expect(ServerEntryDisplay.offersStopAndRestart(kind: .terminal))
        #expect(ServerEntryDisplay.offersStopAndRestart(kind: .inApp))
        #expect(!ServerEntryDisplay.offersStopAndRestart(kind: .external))
    }
}

@MainActor
struct AppXPCServiceServerTests {
    private func respond(_ fixture: ServerStoreFixture, verb: String, payload: Data?) async -> XPCResponse {
        await AppXPCService.serverResponse(verb: verb, payload: payload, store: fixture.store, clock: fixture.clock)
    }

    private func startPayload(_ fixture: ServerStoreFixture, wait: Bool = false) throws -> Data {
        try JSONEncoder().encode(ServerStartRequest(paneID: fixture.callingPaneID, port: 8083, command: "go run .", workingDirectory: "/tmp", wait: wait, waitTimeoutSeconds: 30))
    }

    @Test func serverStartReplyCarriesServerIDTerminalPaneAndTerminalTabIDs() async throws {
        let fixture = ServerStoreFixture()
        let response = await respond(fixture, verb: XPCVerb.serverStart, payload: try startPayload(fixture))
        #expect(response.ok)
        let reply = try JSONDecoder().decode(ServerReply.self, from: try #require(response.payload))
        #expect(reply.created)
        #expect(reply.serverID == fixture.store.servers.entries.first?.id)
        #expect(reply.terminalPaneID != nil)
        #expect(reply.terminalTabID != nil)
        #expect(reply.url == "http://127.0.0.1:8083/")
        #expect(reply.state == .starting)
        #expect(reply.waitResult == nil)
    }

    @Test func waitRepliesWhenListening() async throws {
        let fixture = ServerStoreFixture()
        let payload = try startPayload(fixture, wait: true)
        let task = Task { await respond(fixture, verb: XPCVerb.serverStart, payload: payload) }
        await fixture.clock.waitForSleepers(2)
        let content = try #require(fixture.store.servers.entries.first)
        fixture.type(content)
        fixture.scanner.listener = 4321
        await content.performTick()
        let response = await task.value
        #expect(response.ok)
        let reply = try JSONDecoder().decode(ServerReply.self, from: try #require(response.payload))
        #expect(reply.state == .listening)
        #expect(reply.pid == 4321)
        #expect(reply.waitResult == .listening)
        #expect(reply.terminalPaneID != nil)
        #expect(reply.terminalTabID != nil)
    }

    @Test func startWaitRepliesExitedWithExitCode() async throws {
        let fixture = ServerStoreFixture()
        let payload = try startPayload(fixture, wait: true)
        let task = Task { await respond(fixture, verb: XPCVerb.serverStart, payload: payload) }
        await fixture.clock.waitForSleepers(2)
        let content = try #require(fixture.store.servers.entries.first)
        fixture.type(content)
        content.receive(.commandFinished(exitCode: 2))
        let response = await task.value
        #expect(response.ok)
        let reply = try JSONDecoder().decode(ServerReply.self, from: try #require(response.payload))
        #expect(reply.waitResult == .exited)
        #expect(reply.exitCode == 2)
        #expect(reply.serverID == content.id)
    }

    @Test func startWaitRepliesStoppedWhenStoppedWhileStarting() async throws {
        let fixture = ServerStoreFixture()
        fixture.ownsListener = true
        let payload = try startPayload(fixture, wait: true)
        let task = Task { await respond(fixture, verb: XPCVerb.serverStart, payload: payload) }
        await fixture.clock.waitForSleepers(2)
        let content = try #require(fixture.store.servers.entries.first)
        fixture.type(content)
        _ = try await fixture.stop(content)
        let response = await task.value
        #expect(response.ok)
        let reply = try JSONDecoder().decode(ServerReply.self, from: try #require(response.payload))
        #expect(reply.waitResult == .stopped)
        #expect(fixture.store.servers.entries.isEmpty)
    }

    @Test func startWaitTimesOutOnTheInjectedClock() async throws {
        let fixture = ServerStoreFixture()
        let payload = try startPayload(fixture, wait: true)
        let task = Task { await respond(fixture, verb: XPCVerb.serverStart, payload: payload) }
        await fixture.clock.waitForSleepers(2)
        await fixture.clock.advance(by: .seconds(30))
        let response = await task.value
        #expect(response.ok)
        let reply = try JSONDecoder().decode(ServerReply.self, from: try #require(response.payload))
        #expect(reply.waitResult == .timedOut)
        #expect(reply.state == .starting)
        #expect(fixture.store.servers.entries.count == 1)
    }

    @Test(arguments: [1e300, Double.greatestFiniteMagnitude, 0, -1, 86_401])
    func anOutOfRangeWaitTimeoutIsRefusedBeforeStarting(_ seconds: Double) async throws {
        let fixture = ServerStoreFixture()
        let panesBefore = fixture.session.tree.allPanes.count
        let start = try JSONEncoder().encode(ServerStartRequest(paneID: fixture.callingPaneID, port: 8083, command: "go run .", workingDirectory: "/tmp", wait: true, waitTimeoutSeconds: seconds))
        let startResponse = await respond(fixture, verb: XPCVerb.serverStart, payload: start)
        #expect(!startResponse.ok)
        #expect(startResponse.error?.hasPrefix("wait timeout must be") == true)

        #expect(fixture.session.tree.allPanes.count == panesBefore)
    }

    @Test(arguments: [Double.infinity, -Double.infinity, Double.nan, 1e300])
    func firstStateReturnsAtOnceForAnInvalidTimeout(_ seconds: Double) async throws {
        let fixture = ServerStoreFixture()
        let content = try fixture.start().entry
        #expect(await AppXPCService.firstState(content, clock: fixture.clock, timeout: seconds, where: AppXPCService.serverWaitEnds) == nil)
    }

    @Test func serverStopReplyListsClosedPaneIDs() async throws {
        let fixture = ServerStoreFixture()
        let (result, terminal, processPane) = try await fixture.listeningServer()
        let tabID = try #require(fixture.store.serverReply(result).terminalTabID)
        let payload = try JSONEncoder().encode(ServerControlRequest(serverID: result.entry.id, closeTerminal: true))
        let response = await respond(fixture, verb: XPCVerb.serverStop, payload: payload)
        #expect(response.ok)
        let reply = try JSONDecoder().decode(ServerReply.self, from: try #require(response.payload))
        #expect(reply.state == .stopped)
        #expect(reply.closedPaneIDs == [processPane, terminal])
        #expect(reply.closedTabIDs == [tabID])
    }

    @Test func serverListReplyListsTheServers() async throws {
        let fixture = ServerStoreFixture()
        let started = try fixture.start()
        let response = await respond(fixture, verb: XPCVerb.serverList, payload: nil)
        #expect(response.ok)
        let reply = try JSONDecoder().decode(ServerListReply.self, from: try #require(response.payload))
        #expect(reply.servers.map(\.serverID) == [started.entry.id])
    }

    @Test func serverShareOfANonListeningPortIsAFailure() async throws {
        let fixture = ServerStoreFixture()
        let payload = try JSONEncoder().encode(ServerShareRequest(paneID: fixture.callingPaneID, port: 8083))
        let response = await respond(fixture, verb: XPCVerb.serverShare, payload: payload)
        #expect(!response.ok)
        #expect(response.error == "nothing of yours is listening on 127.0.0.1:8083")
    }

    @Test func serverUnshareRepliesWithTheRemovedServer() async throws {
        let fixture = ServerStoreFixture()
        fixture.scanner.listener = FakeProcessTable.listener
        let shared = try await fixture.share(processView: false)
        let payload = try JSONEncoder().encode(ServerControlRequest(port: 8083))
        let response = await respond(fixture, verb: XPCVerb.serverUnshare, payload: payload)
        #expect(response.ok)
        let reply = try JSONDecoder().decode(ServerReply.self, from: try #require(response.payload))
        #expect(reply.serverID == shared.entry.id)
        #expect(fixture.store.servers.entries.isEmpty)
    }

    private func decodeReply(_ response: XPCResponse) throws -> ServerReply {
        try JSONDecoder().decode(ServerReply.self, from: try #require(response.payload))
    }

    private func decodeWait(_ response: XPCResponse) throws -> ServerWaitReply {
        try JSONDecoder().decode(ServerWaitReply.self, from: try #require(response.payload))
    }

    private func restartPayload(_ entry: ServerEntry, wait: Bool = true, timeout: Double? = 30) throws -> Data {
        try JSONEncoder().encode(ServerControlRequest(serverID: entry.id, wait: wait ? true : nil, waitTimeoutSeconds: wait ? timeout : nil))
    }

    private func waitPayload(_ request: ServerWaitRequest) throws -> Data {
        try JSONEncoder().encode(request)
    }

    @Test func restartWaitRepliesListeningWithPidAndProcessPaneID() async throws {
        let fixture = ServerStoreFixture()
        let (result, processPane) = try await fixture.rerunnableListeningServer()
        let payload = try restartPayload(result.entry)
        let task = Task { await respond(fixture, verb: XPCVerb.serverRestart, payload: payload) }
        await fixture.clock.waitForSleepers(2)
        #expect(result.entry.state == .starting)
        fixture.scanner.listener = 100_950
        await result.entry.performTick()
        let response = await task.value
        #expect(response.ok)
        let reply = try decodeReply(response)
        #expect(reply.waitResult == .listening)
        #expect(reply.state == .listening)
        #expect(reply.pid == 100_950)
        #expect(reply.processPaneID == processPane)
    }

    @Test func restartWaitRepliesExitedWithExitCode() async throws {
        let fixture = ServerStoreFixture()
        let (result, _) = try await fixture.rerunnableListeningServer()
        let payload = try restartPayload(result.entry)
        let task = Task { await respond(fixture, verb: XPCVerb.serverRestart, payload: payload) }
        await fixture.clock.waitForSleepers(2)
        result.entry.receive(.commandFinished(exitCode: 2))
        let response = await task.value
        #expect(response.ok)
        let reply = try decodeReply(response)
        #expect(reply.waitResult == .exited)
        #expect(reply.exitCode == 2)
    }

    @Test func restartWaitTimesOutOnTheInjectedClock() async throws {
        let fixture = ServerStoreFixture()
        let (result, _) = try await fixture.rerunnableListeningServer()
        fixture.scanner.listener = nil
        let payload = try restartPayload(result.entry)
        let task = Task { await respond(fixture, verb: XPCVerb.serverRestart, payload: payload) }
        await fixture.clock.waitForSleepers(2)
        await fixture.clock.advance(by: .seconds(30))
        let response = await task.value
        #expect(response.ok)
        let reply = try decodeReply(response)
        #expect(reply.waitResult == .timedOut)
        #expect(reply.state == .starting)
    }

    /// A started server whose command was typed and never listens.
    private func typedServer(_ fixture: ServerStoreFixture) throws -> (entry: ServerEntry, sink: FakeServerTerminalSink) {
        fixture.ownsListener = true
        let entry = try fixture.start().entry
        let tabID = try #require((entry.backend as? TerminalTabServerBackend)?.tabID)
        let sink = FakeServerTerminalSink()
        entry.replaceBackend(TerminalTabServerBackend(tabID: tabID, command: "npm run dev", workingDirectory: "/tmp", spawnBaseline: nil, lookup: { _ in sink }))
        sink.fireWillType()
        #expect(entry.state == .starting && sink.typed == ["npm run dev"], "precondition")
        return (entry, sink)
    }

    @Test func stopOfAServerThatIsNotListeningYetStopsItsJob() async throws {
        let fixture = ServerStoreFixture()
        let (entry, _) = try typedServer(fixture)
        let response = await respond(fixture, verb: XPCVerb.serverStop, payload: try JSONEncoder().encode(ServerControlRequest(serverID: entry.id)))
        let reply = try decodeReply(response)
        #expect(reply.state == .stopped)
        #expect(reply.signal == .sigint)
        #expect(fixture.signaller.signals == [SIGINT])
        #expect(fixture.store.servers.entries.isEmpty)
    }

    @Test func stopOfAServerKnownOnlyByItsURLIsNotASilentSuccess() async throws {
        let fixture = ServerStoreFixture()
        fixture.probe.result = .answered(status: 200)
        let (entry, _) = try typedServer(fixture)
        await entry.performTick()
        #expect(entry.state == .listening(pid: nil), "precondition")
        let response = await respond(fixture, verb: XPCVerb.serverStop, payload: try JSONEncoder().encode(ServerControlRequest(serverID: entry.id)))
        #expect(try decodeReply(response).state == .stopped)
        #expect(fixture.signaller.signals == [SIGINT])
    }

    @Test(arguments: [XPCVerb.serverStop, XPCVerb.serverRestart])
    func stopErrorsAreNotOK(_ verb: String) async throws {
        let fixture = ServerStoreFixture()
        fixture.signaller.failure = EPERM
        let (entry, sink) = try typedServer(fixture)
        let response = await respond(fixture, verb: verb, payload: try JSONEncoder().encode(ServerControlRequest(serverID: entry.id)))
        #expect(!response.ok)
        #expect(response.error?.hasPrefix("stop failed: ") == true)
        #expect(fixture.store.servers.entries.map(\.id) == [entry.id])
        #expect(sink.ran.isEmpty)
    }

    @Test func startOnAListedPortReportsAFailedStop() async throws {
        let fixture = ServerStoreFixture()
        fixture.signaller.failure = EPERM
        let (entry, sink) = try typedServer(fixture)
        let response = await respond(fixture, verb: XPCVerb.serverStart, payload: try startPayload(fixture))
        #expect(!response.ok)
        #expect(response.error?.hasPrefix("stop failed: ") == true)
        #expect(entry.backend.command == "npm run dev")
        #expect(sink.ran.isEmpty)
    }

    /// The hunter's case: another program already serves the port.
    @Test func startOnATakenPortOpensNoPaneAndNamesTheHolder() async throws {
        let fixture = ServerStoreFixture()
        fixture.ownsListener = true
        fixture.commandLine = "/usr/local/bin/node server.js"
        fixture.scanner.listener = 100_050
        let panes = fixture.session.tree.allPanes.count
        let response = await respond(fixture, verb: XPCVerb.serverStart, payload: try startPayload(fixture, wait: true))
        #expect(response.error == "port 8083 is already in use by node (pid 100050); nothing was started. Use another port, or batty server share --port 8083 to list that server")
        #expect(fixture.session.tree.allPanes.count == panes)
        #expect(fixture.store.servers.entries.isEmpty)
    }

    @Test func startOnAPortOfAnotherUserIsRefused() async throws {
        let fixture = ServerStoreFixture()
        fixture.probe.result = .answered(status: 200)
        let response = await respond(fixture, verb: XPCVerb.serverStart, payload: try startPayload(fixture))
        #expect(response.error == "port 8083 is already in use by a program of another user; nothing was started. Use another port")
        #expect(fixture.store.servers.entries.isEmpty)
    }

    @Test func aPortHeldByAMovedServerNamesItsEntry() async throws {
        let fixture = ServerStoreFixture()
        fixture.ownsListener = true
        fixture.commandLine = "node"
        _ = try fixture.start(port: 5173)
        fixture.scanner.listener = FakeProcessTable.listener
        let response = await respond(fixture, verb: XPCVerb.serverStart, payload: try startPayload(fixture))
        #expect(response.error == "port 8083 is already in use by node (pid \(FakeProcessTable.listener)), part of the server listed on port 5173; stop that one first")
    }

    @Test(arguments: [XPCVerb.serverRestart, XPCVerb.serverStart])
    func restartOnATakenPortLeavesTheCommandRunning(_ verb: String) async throws {
        let fixture = ServerStoreFixture()
        let (entry, sink) = try typedServer(fixture)
        fixture.scanner.listener = 100_050
        let payload = verb == XPCVerb.serverStart ? try startPayload(fixture) : try restartPayload(entry, wait: false)
        let response = await respond(fixture, verb: verb, payload: payload)
        #expect(response.error?.contains("(pid 100050)") == true)
        #expect(fixture.signaller.sent.isEmpty && sink.ran.isEmpty)
        #expect(entry.backend.command == "npm run dev")
    }

    @Test func restartOfADockerServerIsNotRefused() async throws {
        let fixture = ServerStoreFixture()
        let (entry, sink) = try typedServer(fixture)
        let table = try #require(fixture.processTables.last)
        sink.onRun = { _ in table.startServerJob(startSeconds: 100) }
        fixture.scanner.listener = 100_050
        await entry.performTick()
        #expect(entry.state == .listening(pid: 100_050) && entry.listenerSource == .other, "precondition")
        let response = await respond(fixture, verb: XPCVerb.serverRestart, payload: try restartPayload(entry, wait: false))
        #expect(response.ok)
        #expect(sink.ran == ["npm run dev"])
        #expect(fixture.signaller.sent.map(\.0) == [.processGroup(FakeProcessTable.jobLeader)])
        await entry.performTick()
        #expect(entry.state == .listening(pid: 100_050), "Docker's one process serves the next run too")
    }

    @Test func startWaitReportsTheOtherPortAtTheTimeout() async throws {
        let fixture = ServerStoreFixture()
        fixture.ownsListener = true
        let payload = try startPayload(fixture, wait: true)
        let task = Task { await respond(fixture, verb: XPCVerb.serverStart, payload: payload) }
        await fixture.clock.waitForSleepers(2)
        let entry = try #require(fixture.store.servers.entries.first)
        fixture.type(entry)
        fixture.scanner.ports = [FakeProcessTable.listener: [8084]]
        await entry.performTick()
        await fixture.clock.advance(by: .seconds(30))
        let reply = try decodeReply(await task.value)
        #expect(reply.waitResult == .timedOut)
        #expect(reply.otherPorts == [8084])
        #expect(reply.commandPending == nil)
    }

    @Test func startWaitSaysThatTheCommandWasNotTyped() async throws {
        let fixture = ServerStoreFixture()
        let payload = try startPayload(fixture, wait: true)
        let task = Task { await respond(fixture, verb: XPCVerb.serverStart, payload: payload) }
        await fixture.clock.waitForSleepers(2)
        await fixture.clock.advance(by: .seconds(30))
        #expect(try decodeReply(await task.value).commandPending == true)
    }

    @Test func serverWaitReportsThePortHolder() async throws {
        let fixture = ServerStoreFixture()
        fixture.ownsListener = true
        fixture.commandLine = "node"
        let result = try fixture.start()
        let table = try #require(fixture.processTables.last)
        table.endJob(FakeProcessTable.jobLeader)
        await result.entry.performTick()
        await result.entry.performTick()
        fixture.scanner.listener = 100_050
        await result.entry.performTick()
        let reply = AppXPCService.serverWaitTimedOutReply(store: fixture.store) { $0 === result.entry }
        #expect(reply.waitResult == .timedOut)
        #expect(reply.server?.portHolder == ServerPortHolder(pid: 100_050, name: "node"))
    }

    @Test func twoStartsForOnePortMakeOneEntry() async throws {
        let fixture = ServerStoreFixture()
        let gate = AsyncGate()
        fixture.scanner.gate = gate
        let payload = try startPayload(fixture)
        let first = Task { await respond(fixture, verb: XPCVerb.serverStart, payload: payload) }
        await gate.waitUntilEntered()
        fixture.scanner.gate = nil
        let second = await respond(fixture, verb: XPCVerb.serverStart, payload: payload)
        gate.open()
        let replies = [try decodeReply(await first.value), try decodeReply(second)]
        #expect(Set(replies.map(\.serverID)).count == 1)
        #expect(replies.map(\.created).sorted { $0 && !$1 } == [true, false])
        #expect(fixture.store.servers.entries.count == 1)
    }

    @Test func stopLeavesAForeignHolderAloneAndNamesIt() async throws {
        let fixture = ServerStoreFixture()
        fixture.commandLine = "node"
        let (entry, _) = try typedServer(fixture)
        fixture.scanner.listener = 100_050
        let response = await respond(fixture, verb: XPCVerb.serverStop, payload: try JSONEncoder().encode(ServerControlRequest(serverID: entry.id)))
        let reply = try decodeReply(response)
        #expect(reply.state == .stopped)
        #expect(reply.portHolder == ServerPortHolder(pid: 100_050, name: "node"))
        #expect(fixture.signaller.sent.map(\.0) == [.processGroup(FakeProcessTable.jobLeader)])
    }

    @Test func restartWithoutWaitHasNoWaitResult() async throws {
        let fixture = ServerStoreFixture()
        let (result, _) = try await fixture.rerunnableListeningServer()
        let response = await respond(fixture, verb: XPCVerb.serverRestart, payload: try restartPayload(result.entry, wait: false))
        #expect(response.ok)
        #expect(try decodeReply(response).waitResult == nil)
    }

    @Test(arguments: [1e300, Double.greatestFiniteMagnitude, 0, -1, 86_401])
    func restartWaitWithAnOutOfRangeTimeoutIsRefused(_ seconds: Double) async throws {
        let fixture = ServerStoreFixture()
        let (result, _, _) = try await fixture.listeningServer()
        let response = await respond(fixture, verb: XPCVerb.serverRestart, payload: try restartPayload(result.entry, timeout: seconds))
        #expect(!response.ok)
        #expect(response.error?.hasPrefix("wait timeout must be") == true)
        #expect(fixture.signaller.signals.isEmpty)
    }

    @Test func shareWaitRepliesListeningOnTheFirstTick() async throws {
        let fixture = ServerStoreFixture()
        fixture.scanner.listener = FakeProcessTable.listener
        let payload = try JSONEncoder().encode(ServerShareRequest(paneID: fixture.callingPaneID, port: 8083, processView: false, wait: true, waitTimeoutSeconds: 30))
        let task = Task { await respond(fixture, verb: XPCVerb.serverShare, payload: payload) }
        await fixture.clock.waitForSleepers(2)
        let entry = try #require(fixture.store.servers.entries.first)
        await entry.performTick()
        let response = await task.value
        #expect(response.ok)
        let reply = try decodeReply(response)
        #expect(reply.waitResult == .listening)
        #expect(reply.pid == FakeProcessTable.listener)
    }

    @Test func serverWaitByNameResolvesWhenTheServerStartsLater() async throws {
        let fixture = ServerStoreFixture()
        let payload = try waitPayload(ServerWaitRequest(name: "api", waitTimeoutSeconds: 30))
        let task = Task { await respond(fixture, verb: XPCVerb.serverWait, payload: payload) }
        await fixture.clock.waitForSleepers(1)
        #expect(fixture.store.servers.pendingEntryWaiterCount == 1)
        let started = try fixture.start(name: "api")
        fixture.scanner.listener = FakeProcessTable.listener
        await started.entry.performTick()
        let response = await task.value
        #expect(response.ok)
        let reply = try decodeWait(response)
        #expect(reply.waitResult == .listening)
        #expect(reply.server?.serverID == started.entry.id)
        #expect(reply.server?.processPaneID != nil)
        #expect(reply.server?.sessionID == fixture.session.id)
    }

    @Test func serverWaitByPortReturnsAtOnceForAListeningServer() async throws {
        let fixture = ServerStoreFixture()
        let (result, _, _) = try await fixture.listeningServer()
        let response = await respond(fixture, verb: XPCVerb.serverWait, payload: try waitPayload(ServerWaitRequest(port: 8083)))
        #expect(response.ok)
        let reply = try decodeWait(response)
        #expect(reply.waitResult == .listening)
        #expect(reply.server?.serverID == result.entry.id)
        #expect(reply.server?.pid == FakeProcessTable.listener)
    }

    @Test func serverWaitReportsExitedWhenTheCommandExits() async throws {
        let fixture = ServerStoreFixture()
        let started = try fixture.start()
        let payload = try waitPayload(ServerWaitRequest(serverID: started.entry.id, waitTimeoutSeconds: 30))
        let task = Task { await respond(fixture, verb: XPCVerb.serverWait, payload: payload) }
        await fixture.clock.waitForSleepers(2)
        started.entry.receive(.commandFinished(exitCode: 2))
        let response = await task.value
        #expect(response.ok)
        let reply = try decodeWait(response)
        #expect(reply.waitResult == .exited)
        #expect(reply.exitCode == 2)
        #expect(reply.server?.state == .crashed)
    }

    @Test func serverWaitReportsStoppedWhenTheServerIsStoppedWhileWaiting() async throws {
        let fixture = ServerStoreFixture()
        fixture.ownsListener = true
        let started = try fixture.start()
        let payload = try waitPayload(ServerWaitRequest(port: 8083, waitTimeoutSeconds: 30))
        let task = Task { await respond(fixture, verb: XPCVerb.serverWait, payload: payload) }
        await fixture.clock.waitForSleepers(2)
        _ = try await fixture.stop(started.entry)
        let response = await task.value
        #expect(response.ok)
        let reply = try decodeWait(response)
        #expect(reply.waitResult == .stopped)
        #expect(fixture.store.servers.entries.isEmpty)
    }

    @Test func serverWaitByNameResolvesWhenAnUnnamedSharesNewListenerTakesTheName() async throws {
        let fixture = ServerStoreFixture()
        let payload = try waitPayload(ServerWaitRequest(name: "python3", waitTimeoutSeconds: 30))
        let task = Task { await respond(fixture, verb: XPCVerb.serverWait, payload: payload) }
        try #require(await awaitBounded { @MainActor in await fixture.store.servers.waitForPendingEntryWaiters(1) })
        #expect(fixture.store.servers.pendingEntryWaiterCount == 1)
        fixture.scanner.listener = FakeProcessTable.listener
        let shared = try await fixture.share(processView: false)
        #expect(fixture.store.servers.pendingEntryWaiterCount == 1)
        fixture.commandLine = "python3 -m http.server 8083"
        fixture.scanner.listener = FakeProcessTable.listener + 1
        await shared.entry.performTick()
        try #require(fixture.store.servers.pendingEntryWaiterCount == 0)
        let response = try #require(await awaitTaskValueBounded(task))
        #expect(response.ok)
        let reply = try decodeWait(response)
        #expect(reply.waitResult == .listening)
        #expect(reply.server?.serverID == shared.entry.id)
        #expect(reply.server?.pid == FakeProcessTable.listener + 1)
        #expect(fixture.store.servers.pendingEntryWaiterCount == 0)
    }

    @Test func serverWaitByNameResolvesWhenAShareAdoptsAListenerWithThatProgramName() async throws {
        let fixture = ServerStoreFixture()
        let payload = try waitPayload(ServerWaitRequest(name: "python3", waitTimeoutSeconds: 30))
        let task = Task { await respond(fixture, verb: XPCVerb.serverWait, payload: payload) }
        try #require(await awaitBounded { @MainActor in await fixture.store.servers.waitForPendingEntryWaiters(1) })
        #expect(fixture.store.servers.pendingEntryWaiterCount == 1)
        fixture.commandLine = "python3 -m http.server 8083"
        fixture.scanner.listener = FakeProcessTable.listener
        let shared = try await fixture.share(processView: false)
        try #require(fixture.store.servers.pendingEntryWaiterCount == 0)
        let response = try #require(await awaitTaskValueBounded(task))
        #expect(response.ok)
        let reply = try decodeWait(response)
        #expect(reply.waitResult == .listening)
        #expect(reply.server?.serverID == shared.entry.id)
        #expect(reply.server?.pid == FakeProcessTable.listener)
    }

    @Test func serverWaitByNameFollowsANewListenersProgramName() async throws {
        let fixture = ServerStoreFixture()
        fixture.commandLine = "node server.js"
        fixture.scanner.listener = FakeProcessTable.listener
        let shared = try await fixture.share(processView: false)
        await shared.entry.performTick()
        let payload = try waitPayload(ServerWaitRequest(name: "python3", waitTimeoutSeconds: 30))
        let task = Task { await respond(fixture, verb: XPCVerb.serverWait, payload: payload) }
        await fixture.clock.waitForSleepers(1)
        try #require(await awaitBounded { @MainActor in await fixture.store.servers.waitForPendingEntryWaiters(1) })
        #expect(fixture.store.servers.pendingEntryWaiterCount == 1)
        fixture.commandLine = "python3 -m http.server 8083"
        fixture.scanner.listener = FakeProcessTable.listener + 1
        await shared.entry.performTick()
        try #require(fixture.store.servers.pendingEntryWaiterCount == 0)
        let response = try #require(await awaitTaskValueBounded(task))
        #expect(response.ok)
        let reply = try decodeWait(response)
        #expect(reply.waitResult == .listening)
        #expect(reply.server?.pid == FakeProcessTable.listener + 1)
    }

    @Test func serverWaitTimedOutReplyReportsAListeningMatch() async throws {
        let fixture = ServerStoreFixture()
        let (result, _, _) = try await fixture.listeningServer()
        let reply = AppXPCService.serverWaitTimedOutReply(store: fixture.store, matcher: { $0.port == 8083 })
        #expect(reply.waitResult == .listening)
        #expect(reply.server?.serverID == result.entry.id)
    }

    @Test func serverWaitTimedOutReplyStaysTimedOutForAStartingMatch() throws {
        let fixture = ServerStoreFixture()
        let started = try fixture.start()
        let reply = AppXPCService.serverWaitTimedOutReply(store: fixture.store, matcher: { $0.port == 8083 })
        #expect(reply.waitResult == .timedOut)
        #expect(reply.server?.serverID == started.entry.id)
    }

    @Test func serverWaitTimesOutWithNoMatchingServer() async throws {
        let fixture = ServerStoreFixture()
        let payload = try waitPayload(ServerWaitRequest(name: "api", waitTimeoutSeconds: 30))
        let task = Task { await respond(fixture, verb: XPCVerb.serverWait, payload: payload) }
        await fixture.clock.waitForSleepers(1)
        await fixture.clock.advance(by: .seconds(30))
        let response = await task.value
        #expect(response.ok)
        let reply = try decodeWait(response)
        #expect(reply.waitResult == .timedOut)
        #expect(reply.server == nil)
        #expect(fixture.store.servers.pendingEntryWaiterCount == 0)
    }

    @Test func serverWaitRefusesAnAmbiguousName() async throws {
        let fixture = ServerStoreFixture()
        let a = try fixture.start(port: 8083, name: "api")
        let b = try fixture.start(port: 8084, name: "api")
        let response = await respond(fixture, verb: XPCVerb.serverWait, payload: try waitPayload(ServerWaitRequest(name: "api")))
        #expect(!response.ok)
        #expect(response.error == ServerXPCError.ambiguousName("api", [a.entry.id, b.entry.id]).message)
        #expect(response.error?.hasPrefix("2 servers are named api; pass the id (") == true)
    }

    @Test func serverWaitRefusesAnUnknownID() async throws {
        let fixture = ServerStoreFixture()
        let response = await respond(fixture, verb: XPCVerb.serverWait, payload: try waitPayload(ServerWaitRequest(serverID: UUID())))
        #expect(!response.ok)
        #expect(response.error == "no server with that id or port")
    }

    @Test func paneStateOnAServerTerminalTabReportsTheServer() async throws {
        let fixture = ServerStoreFixture()
        let (result, terminal, _) = try await fixture.listeningServer()
        let payload = try JSONEncoder().encode(PaneStateRequest(paneID: terminal, tabID: nil))
        let response = AppXPCService.paneStateResponse(payload: payload, store: fixture.store)
        #expect(response.ok)
        let reply = try JSONDecoder().decode(PaneStateReply.self, from: try #require(response.payload))
        #expect(reply.state == .none)
        #expect(reply.server?.serverID == result.entry.id)
        #expect(reply.server?.state == .listening)
    }

    @Test func paneStateOnAPlainTabHasNoServer() async throws {
        let fixture = ServerStoreFixture()
        _ = try fixture.start()
        let payload = try JSONEncoder().encode(PaneStateRequest(paneID: fixture.callingPaneID, tabID: nil))
        let response = AppXPCService.paneStateResponse(payload: payload, store: fixture.store)
        #expect(response.ok)
        let reply = try JSONDecoder().decode(PaneStateReply.self, from: try #require(response.payload))
        #expect(reply.server == nil)
    }

    @Test func malformedPayloadIsAFailure() async {
        let fixture = ServerStoreFixture()
        let response = await respond(fixture, verb: XPCVerb.serverStart, payload: Data("{}".utf8))
        #expect(!response.ok)
        #expect(response.error == "malformed server start request")
    }
}
