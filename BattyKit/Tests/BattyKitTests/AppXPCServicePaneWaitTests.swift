// AppXPCServicePaneWaitTests.swift

import Foundation
import Testing
@testable import BattyKit

/// The real ``TabRuntimeCommandWaitTab`` with a private host store, counting
/// what the service does with it.
@MainActor
private final class ObservedWaitTabFactory {
    let hostStore = TerminalHostStore()
    private(set) var armCount = 0
    private(set) var observerAdds = 0
    private var armWaiters: [CheckedContinuation<Void, Never>] = []
    private var observeWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    func make(_ tab: TabRuntime) -> any CommandWaitTab {
        Forwarding(inner: TabRuntimeCommandWaitTab(tab: tab, hostStore: hostStore), factory: self)
    }

    func armed() async {
        if armCount > 0 { return }
        await withCheckedContinuation { armWaiters.append($0) }
    }

    /// Returns once `count` waits in total have installed their observer.
    func observed(_ count: Int = 1) async {
        if observerAdds >= count { return }
        await withCheckedContinuation { observeWaiters.append((count, $0)) }
    }

    fileprivate func didArm() {
        armCount += 1
        let waiters = armWaiters
        armWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    fileprivate func didObserve() {
        observerAdds += 1
        let ready = observeWaiters.filter { observerAdds >= $0.count }
        observeWaiters.removeAll { observerAdds >= $0.count }
        for waiter in ready { waiter.continuation.resume() }
    }

    private final class Forwarding: CommandWaitTab {
        let inner: TabRuntimeCommandWaitTab
        unowned let factory: ObservedWaitTabFactory

        init(inner: TabRuntimeCommandWaitTab, factory: ObservedWaitTabFactory) {
            self.inner = inner
            self.factory = factory
        }

        func armCommand(_ line: String, events: @escaping (StartupCommandDeliveryEvent) -> Void) {
            inner.armCommand(line, events: events)
            factory.didArm()
        }

        var commandRunPhase: CommandRunPhase { inner.commandRunPhase }

        func addCommandRunObserver(_ observer: @escaping (CommandRunPhase) -> Void) -> UUID {
            let id = inner.addCommandRunObserver(observer)
            factory.didObserve()
            return id
        }

        func removeCommandRunObserver(_ id: UUID) { inner.removeCommandRunObserver(id) }
        func addClosedObserver(_ handler: @escaping () -> Void) -> UUID { inner.addClosedObserver(handler) }
        func removeClosedObserver(_ id: UUID) { inner.removeClosedObserver(id) }
        func armCommandExitNotice(for command: String) { inner.armCommandExitNotice(for: command) }
    }
}

/// `pane wait` and `pane state` over XPC (#0710), against real Tabs.
@MainActor
struct AppXPCServicePaneWaitTests {
    private func makeService(_ store: AppStateStore, clock: TestClock = TestClock(), factory: ObservedWaitTabFactory, registry: AppXPCConnectionRegistry? = nil) -> AppXPCService {
        AppXPCService(store: { store }, clock: clock, connectionRegistry: registry, resolvedShell: { "/bin/zsh" }, commandWaitTab: { factory.make($0) })
    }

    private func start(_ service: AppXPCService, verb: String, payload: some Encodable, connectionID: ObjectIdentifier? = nil) throws -> Task<XPCResponse, Never> {
        let requestData = try JSONEncoder().encode(XPCRequest(verb: verb, payload: try JSONEncoder().encode(payload)))
        return Task { @MainActor in
            let data: Data = await withCheckedContinuation { continuation in
                service.perform(requestData, connectionID: connectionID) { continuation.resume(returning: $0) }
            }
            return (try? JSONDecoder().decode(XPCResponse.self, from: data)) ?? XPCResponse(ok: false, error: "undecodable")
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, _ response: XPCResponse) throws -> T {
        try JSONDecoder().decode(T.self, from: try #require(response.payload))
    }

    /// A `pane split -c` Pane and its Tab.
    private func commandPane(_ store: AppStateStore, _ service: AppXPCService, command: String = "make") async throws -> (paneID: UUID, tab: TabRuntime) {
        let request = PaneSplitRequest(paneID: store.sessions[0].focusedPaneAnyKind.id, direction: .horizontal, command: command)
        let reply = try decode(PaneSplitReply.self, try await start(service, verb: XPCVerb.paneSplit, payload: request).value)
        let tabID = try #require(reply.tabID)
        return (reply.paneID, try #require(store.tabRuntime(id: tabID)))
    }

    private func report(_ tab: TabRuntime, _ status: Int) throws {
        let line = try #require(tab.terminal.renderedConfig.split(separator: "\n").map(String.init).first { $0.hasPrefix("command = ") })
        let range = try #require(line.range(of: "batty-exit-"))
        let token = try #require(UUID(uuidString: String(line[range.upperBound...].prefix(36))))
        tab.terminalDelegate.terminalDidRequestDesktopNotification(title: CommandExitNotice.reportTitle(token: token), body: "\(status)")
    }

    private func wait(_ service: AppXPCService, pane: UUID? = nil, tab: UUID? = nil, timeout: Double? = nil, connectionID: ObjectIdentifier? = nil) throws -> Task<XPCResponse, Never> {
        try start(service, verb: XPCVerb.paneWait, payload: PaneWaitRequest(paneID: pane, tabID: tab, waitTimeoutSeconds: timeout), connectionID: connectionID)
    }

    // MARK: - pane wait

    @Test func paneWaitAfterATimedOutSplitWaitReturnsTheExitStatus() async throws {
        let store = AppStateStore()
        let clock = TestClock()
        let factory = ObservedWaitTabFactory()
        let service = makeService(store, clock: clock, factory: factory)
        let split = PaneSplitRequest(paneID: store.sessions[0].focusedPaneAnyKind.id, direction: .vertical, command: "make test", wait: true, waitTimeoutSeconds: 1)
        let first = try start(service, verb: XPCVerb.paneSplit, payload: split)
        await factory.armed()
        #expect(await clock.waitForSleepers(1))
        let tab = try #require(store.sessions[0].tree.allPanes.flatMap(\.tabs).first { $0.commandRun.phase == .pending })
        tab.commandRun.willType()
        #expect(await clock.waitForSleepers(1))
        await clock.advance(by: .seconds(1))
        let timedOut = try decode(PaneSplitReply.self, await first.value)
        #expect(timedOut.waitResult == .timedOut)

        let second = try wait(service, pane: timedOut.paneID)
        await factory.observed(2)
        tab.commandRun.commandFinished(exitCode: 3, durationNanos: 2_000_000_000)
        let resumed = try decode(PaneWaitReply.self, await second.value)
        #expect(resumed.exitCode == 3)
        #expect(resumed.durationMs == 2000)
        #expect(resumed.waitResult == .exited)
        #expect(resumed.paneID == timedOut.paneID)
        #expect(resumed.tabID == timedOut.tabID)
        #expect(factory.armCount == 1)
    }

    @Test func paneWaitOnAPlainCommandPaneReturnsTheWrappedExitStatus() async throws {
        let store = AppStateStore()
        let factory = ObservedWaitTabFactory()
        let service = makeService(store, factory: factory)
        let (paneID, tab) = try await commandPane(store, service)
        tab.terminalDelegate.surfaceDidAttach()
        let task = try wait(service, pane: paneID)
        await factory.observed()
        try report(tab, 1)
        let reply = try decode(PaneWaitReply.self, await task.value)
        #expect(reply.exitCode == 1)
        #expect(reply.waitResult == .exited)
        #expect(reply.sessionID == store.sessions[0].id)
        #expect(reply.tabID == tab.id)
    }

    @Test func paneWaitReplyCarriesTheSameCommandAsPaneState() async throws {
        let store = AppStateStore()
        let factory = ObservedWaitTabFactory()
        let service = makeService(store, factory: factory)
        let (paneID, tab) = try await commandPane(store, service, command: "make")
        try report(tab, 0)
        let reply = try decode(PaneWaitReply.self, await wait(service, tab: tab.id).value)
        #expect(reply.command == "make")
        #expect(reply.command == AppXPCService.paneStateReply(sessionID: reply.sessionID, paneID: paneID, tab: tab).command)
    }

    @Test func paneWaitOnAnExitedTabRepliesAtOnce() async throws {
        let store = AppStateStore()
        let factory = ObservedWaitTabFactory()
        let service = makeService(store, factory: factory)
        let (_, tab) = try await commandPane(store, service)
        try report(tab, 0)
        let reply = try decode(PaneWaitReply.self, await wait(service, tab: tab.id).value)
        #expect(reply.exitCode == 0)
        #expect(reply.durationMs == nil)
        #expect(reply.waitResult == .exited)
    }

    @Test func paneWaitByPaneFindsItsOnlyCommandTab() async throws {
        let store = AppStateStore()
        let service = makeService(store, factory: ObservedWaitTabFactory())
        let (paneID, tab) = try await commandPane(store, service)
        let shell = try decode(TabNewReply.self, await start(service, verb: XPCVerb.tabNew, payload: TabNewRequest(paneID: paneID, sourceTabID: nil, command: nil, workingDirectory: nil, background: nil)).value)
        #expect(shell.tabID != tab.id)
        try report(tab, 5)
        let reply = try decode(PaneWaitReply.self, await wait(service, pane: paneID).value)
        #expect(reply.tabID == tab.id)
        #expect(reply.exitCode == 5)
    }

    @Test func paneWaitOnAPaneWithSeveralCommandTabsAsksForTab() async throws {
        let store = AppStateStore()
        let service = makeService(store, factory: ObservedWaitTabFactory())
        let (paneID, _) = try await commandPane(store, service)
        _ = try await start(service, verb: XPCVerb.tabNew, payload: TabNewRequest(paneID: paneID, sourceTabID: nil, command: "other", workingDirectory: nil, background: nil)).value
        let response = try await wait(service, pane: paneID).value
        #expect(response.ok == false)
        #expect(response.error == "pane \(paneID.uuidString) has 2 command tabs; pass --tab")
    }

    @Test func paneWaitWithATabOutsideThePaneFails() async throws {
        let store = AppStateStore()
        let service = makeService(store, factory: ObservedWaitTabFactory())
        let (_, tab) = try await commandPane(store, service)
        let other = store.sessions[0].tree.allPanes.first { !$0.tabs.contains { $0.id == tab.id } }!
        let response = try await wait(service, pane: other.id, tab: tab.id).value
        #expect(response.ok == false)
        #expect(response.error == "tab \(tab.id.uuidString) is not in pane \(other.id.uuidString)")
    }

    @Test func paneWaitOnAShellTabFails() async throws {
        let store = AppStateStore()
        let service = makeService(store, factory: ObservedWaitTabFactory())
        let pane = store.sessions[0].focusedPaneAnyKind
        let byPane = try await wait(service, pane: pane.id).value
        #expect(byPane.ok == false)
        #expect(byPane.error?.contains("has no command tab") == true)
        let byTab = try await wait(service, tab: try #require(pane.tabs.first).id).value
        #expect(byTab.ok == false)
        #expect(byTab.error?.contains("has no command to wait on") == true)
    }

    @Test func paneWaitOnAnUnknownIdFails() async throws {
        let store = AppStateStore()
        let service = makeService(store, factory: ObservedWaitTabFactory())
        #expect(try await wait(service, pane: UUID()).value.error == "unknown pane id")
        #expect(try await wait(service, tab: UUID()).value.error == "unknown tab id")
        #expect(try await wait(service).value.error == "--pane or --tab is required")
    }

    @Test func commandTabMessagesAreUnchangedByTheRefactor() async throws {
        let store = AppStateStore()
        let service = makeService(store, factory: ObservedWaitTabFactory())
        let pane = store.sessions[0].focusedPaneAnyKind
        #expect(try await wait(service, pane: pane.id).value.error == "pane \(pane.id.uuidString) has no command tab (start one with pane split -c or tab new -c)")
        let byState = try decode(PaneStateReply.self, try await state(service, pane: pane.id))
        #expect(byState.state == .none)
        #expect(byState.tabID == pane.activeTabID)
        #expect(try await wait(service, pane: UUID()).value.error == "unknown pane id")
    }

    @Test func paneWaitOnANonTerminalPaneFails() async throws {
        let store = AppStateStore()
        let service = makeService(store, factory: ObservedWaitTabFactory())
        let split = PaneSplitRequest(paneID: store.sessions[0].focusedPaneAnyKind.id, direction: .horizontal, kind: .gitStatus)
        let reply = try decode(PaneSplitReply.self, await start(service, verb: XPCVerb.paneSplit, payload: split).value)
        #expect(try await wait(service, pane: reply.paneID).value.error == "pane is not a terminal pane")
    }

    @Test func paneWaitTimesOutOnTheInjectedClockAndCanBeCalledAgain() async throws {
        let store = AppStateStore()
        let clock = TestClock()
        let factory = ObservedWaitTabFactory()
        let service = makeService(store, clock: clock, factory: factory)
        let (paneID, tab) = try await commandPane(store, service)
        tab.terminalDelegate.surfaceDidAttach()
        let first = try wait(service, pane: paneID, timeout: 5)
        #expect(await clock.waitForSleepers(1))
        await clock.advance(by: .seconds(5))
        let timedOut = try decode(PaneWaitReply.self, await first.value)
        #expect(timedOut.waitResult == .timedOut)
        #expect(timedOut.exitCode == nil)
        let second = try wait(service, pane: paneID, timeout: 5)
        await factory.observed(2)
        try report(tab, 0)
        #expect(try decode(PaneWaitReply.self, await second.value).waitResult == .exited)
    }

    @Test(arguments: [0, -1, 86_401])
    func paneWaitRejectsAnInvalidTimeout(_ seconds: Double) async throws {
        let store = AppStateStore()
        let service = makeService(store, factory: ObservedWaitTabFactory())
        let (paneID, _) = try await commandPane(store, service)
        let response = try await wait(service, pane: paneID, timeout: seconds).value
        #expect(response.ok == false)
        #expect(response.error?.hasPrefix("wait timeout must be") == true)
    }

    @Test func paneWaitEndsWithTabClosedWhenTheTabCloses() async throws {
        let store = AppStateStore()
        let factory = ObservedWaitTabFactory()
        let service = makeService(store, factory: factory)
        let (paneID, tab) = try await commandPane(store, service)
        let task = try wait(service, pane: paneID)
        await factory.observed()
        factory.hostStore.releaseTerminalView(forTabID: tab.id)
        #expect(try decode(PaneWaitReply.self, await task.value).waitResult == .tabClosed)
    }

    @Test func paneWaitEndsWhenTheClientDisconnects() async throws {
        let store = AppStateStore()
        let registry = AppXPCConnectionRegistry()
        let connection = NSXPCConnection(listenerEndpoint: NSXPCListener.anonymous().endpoint)
        registry.register(connection)
        let factory = ObservedWaitTabFactory()
        let service = makeService(store, factory: factory, registry: registry)
        let (paneID, tab) = try await commandPane(store, service)
        let task = try wait(service, pane: paneID, connectionID: ObjectIdentifier(connection))
        await factory.observed()
        registry.unregister(id: ObjectIdentifier(connection))
        let response = await task.value
        #expect(response.error == "wait cancelled: client disconnected")
        #expect(tab.commandRun.observerCount == 0)
    }

    @Test func isCommandWaitIncludesPaneWait() throws {
        let payload = try JSONEncoder().encode(PaneWaitRequest(paneID: UUID(), tabID: nil))
        #expect(AppXPCService.isCommandWait(XPCRequest(verb: XPCVerb.paneWait, payload: payload)))
        #expect(!AppXPCService.isCommandWait(XPCRequest(verb: XPCVerb.paneState, payload: payload)))
    }

    @Test func paneWaitSendsNoInput() async throws {
        let store = AppStateStore()
        let factory = ObservedWaitTabFactory()
        let service = makeService(store, factory: factory)
        let (paneID, tab) = try await commandPane(store, service)
        let task = try wait(service, pane: paneID)
        await factory.observed()
        #expect(tab.commandRun.phase == .pending)
        try report(tab, 0)
        _ = await task.value
        #expect(factory.armCount == 0)
        #expect(tab.startupCommandWaiting == nil)
    }

    // MARK: - pane state

    private func state(_ service: AppXPCService, pane: UUID? = nil, tab: UUID? = nil) async throws -> XPCResponse {
        try await start(service, verb: XPCVerb.paneState, payload: PaneStateRequest(paneID: pane, tabID: tab)).value
    }

    @Test func stateOfAShellTabIsNone() async throws {
        let store = AppStateStore()
        let service = makeService(store, factory: ObservedWaitTabFactory())
        let tab = try #require(store.sessions[0].focusedPaneAnyKind.tabs.first)
        let reply = try decode(PaneStateReply.self, try await state(service, tab: tab.id))
        #expect(reply.state == .none)
        #expect(reply.command == nil)
    }

    @Test func stateOfAPendingCommandTab() async throws {
        let store = AppStateStore()
        let service = makeService(store, factory: ObservedWaitTabFactory())
        let (_, tab) = try await commandPane(store, service, command: "make test")
        let reply = try decode(PaneStateReply.self, try await state(service, tab: tab.id))
        #expect(reply.state == .pending)
        #expect(reply.command == "make test")
        #expect(reply.startedAt == nil)
    }

    @Test func stateOfARunningCommandTabCarriesStartedAt() async throws {
        let store = AppStateStore()
        let service = makeService(store, factory: ObservedWaitTabFactory())
        let (_, tab) = try await commandPane(store, service)
        tab.terminalDelegate.surfaceDidAttach()
        let reply = try decode(PaneStateReply.self, try await state(service, tab: tab.id))
        #expect(reply.state == .running)
        #expect(reply.startedAt.flatMap { try? Date.ISO8601FormatStyle().parse($0) } != nil)
        #expect(reply.endedAt == nil)
    }

    @Test func stateOfAnExitedCommandTabCarriesTheStatusDurationAndEndedAt() throws {
        let tab = TabRuntime(command: "make", commandRunClock: TestClock(now: Date(timeIntervalSince1970: 1_800_000_000)))
        tab.terminalDelegate.surfaceDidAttach()
        try report(tab, 3)
        let reply = AppXPCService.paneStateReply(sessionID: UUID(), paneID: UUID(), tab: tab)
        #expect(reply.state == .exited)
        #expect(reply.exitCode == 3)
        #expect(reply.durationMs == 0)
        #expect(reply.startedAt == "2027-01-15T08:00:00Z")
        #expect(reply.endedAt == "2027-01-15T08:00:00Z")
    }

    @Test func stateOfANotRunTypedCommand() {
        let tab = TabRuntime()
        tab.commandRun.beginTyped(command: "make")
        tab.commandRun.deliveryFailed()
        let reply = AppXPCService.paneStateReply(sessionID: UUID(), paneID: UUID(), tab: tab)
        #expect(reply.state == .notRun)
        #expect(reply.command == "make")
    }

    @Test func stateByPaneResolvesItsOnlyCommandTab() async throws {
        let store = AppStateStore()
        let service = makeService(store, factory: ObservedWaitTabFactory())
        let (paneID, tab) = try await commandPane(store, service)
        let reply = try decode(PaneStateReply.self, try await state(service, pane: paneID))
        #expect(reply.tabID == tab.id)
        #expect(reply.paneID == paneID)
        #expect(reply.state == .pending)
    }

    @Test func stateByPaneWithoutACommandTabReportsTheActiveTabAsNone() async throws {
        let store = AppStateStore()
        let service = makeService(store, factory: ObservedWaitTabFactory())
        let pane = store.sessions[0].focusedPaneAnyKind
        let reply = try decode(PaneStateReply.self, try await state(service, pane: pane.id))
        #expect(reply.state == .none)
        #expect(reply.tabID == pane.activeTabID)
    }

    @Test func stateOfAnUnknownIdFails() async throws {
        let store = AppStateStore()
        let service = makeService(store, factory: ObservedWaitTabFactory())
        #expect(try await state(service, pane: UUID()).error == "unknown pane id")
        #expect(try await state(service, tab: UUID()).error == "unknown tab id")
    }

    @Test func stateOfANonTerminalPaneFails() async throws {
        let store = AppStateStore()
        let service = makeService(store, factory: ObservedWaitTabFactory())
        let split = PaneSplitRequest(paneID: store.sessions[0].focusedPaneAnyKind.id, direction: .horizontal, kind: .gitStatus)
        let reply = try decode(PaneSplitReply.self, try await start(service, verb: XPCVerb.paneSplit, payload: split).value)
        #expect(try await state(service, pane: reply.paneID).error == "pane is not a terminal pane")
    }
}
