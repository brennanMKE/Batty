// AppXPCServicePaneOutputTests.swift

import Foundation
import Testing
@testable import BattyKit

/// `pane output` over XPC, against real Tabs with a fake screen.
@MainActor
struct AppXPCServicePaneOutputTests {
    private func makeService(_ store: AppStateStore) -> AppXPCService {
        let hostStore = TerminalHostStore()
        return AppXPCService(store: { store }, clock: TestClock(), resolvedShell: { "/bin/zsh" }, commandWaitTab: { TabRuntimeCommandWaitTab(tab: $0, hostStore: hostStore) })
    }

    private func start(_ service: AppXPCService, verb: String, payload: some Encodable) throws -> Task<XPCResponse, Never> {
        let requestData = try JSONEncoder().encode(XPCRequest(verb: verb, payload: try JSONEncoder().encode(payload)))
        return Task { @MainActor in
            let data: Data = await withCheckedContinuation { continuation in
                service.perform(requestData, connectionID: nil) { continuation.resume(returning: $0) }
            }
            return (try? JSONDecoder().decode(XPCResponse.self, from: data)) ?? XPCResponse(ok: false, error: "undecodable")
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, _ response: XPCResponse) throws -> T {
        try JSONDecoder().decode(T.self, from: try #require(response.payload))
    }

    @discardableResult
    private func fake(_ tab: TabRuntime, _ text: String) -> FakeTerminalTextSource {
        let source = FakeTerminalTextSource()
        source.text = text
        tab.outputTextSource = source
        return source
    }

    /// A `pane split` Pane (with `-c` when `command` is given) and its Tab.
    private func agentPane(_ store: AppStateStore, _ service: AppXPCService, command: String? = nil) async throws -> (paneID: UUID, tab: TabRuntime) {
        let request = PaneSplitRequest(paneID: store.sessions[0].focusedPaneAnyKind.id, direction: .horizontal, command: command)
        let reply = try decode(PaneSplitReply.self, try await start(service, verb: XPCVerb.paneSplit, payload: request).value)
        let pane = try #require(store.sessions[0].tree.allPanes.first { $0.id == reply.paneID })
        return (reply.paneID, try #require(pane.tabs.first))
    }

    private func newTab(_ service: AppXPCService, paneID: UUID, command: String? = nil) async throws -> UUID {
        let reply = try decode(TabNewReply.self, try await start(service, verb: XPCVerb.tabNew, payload: TabNewRequest(paneID: paneID, sourceTabID: nil, command: command, workingDirectory: nil, background: nil)).value)
        return reply.tabID
    }

    private func output(_ service: AppXPCService, pane: UUID? = nil, tab: UUID? = nil, tail: Int? = nil) async throws -> XPCResponse {
        try await start(service, verb: XPCVerb.paneOutput, payload: PaneOutputRequest(paneID: pane, tabID: tab, tail: tail)).value
    }

    @Test func outputOfAUserTabIsRefused() async throws {
        let store = AppStateStore()
        let service = makeService(store)
        let pane = store.sessions[0].focusedPaneAnyKind
        let tab = try #require(pane.tabs.first)
        fake(tab, "secret")
        let byTab = try await output(service, tab: tab.id)
        #expect(byTab.ok == false)
        #expect(byTab.error == "tab \(tab.id.uuidString) was opened by the user; pane output reads only tabs opened with batty pane split or tab new")
        let byPane = try await output(service, pane: pane.id)
        #expect(byPane.error == "pane \(pane.id.uuidString) has no tab opened with batty pane split or tab new; pane output reads only those")
    }

    @Test func outputByPaneFindsItsOnlyAgentTab() async throws {
        let store = AppStateStore()
        let service = makeService(store)
        let (paneID, tab) = try await agentPane(store, service, command: "make")
        fake(tab, "compiling\n")
        let reply = try decode(PaneOutputReply.self, try await output(service, pane: paneID))
        #expect(reply.tabID == tab.id)
        #expect(reply.paneID == paneID)
        #expect(reply.lines == ["compiling"])
        #expect(reply.truncated == false)
    }

    @Test func outputByPaneSkipsAUserTabAddedLater() async throws {
        let store = AppStateStore()
        let service = makeService(store)
        let (paneID, tab) = try await agentPane(store, service)
        let userTab = try #require(store.addTab(toPaneID: paneID))
        #expect(userTab.openedByAgent == false)
        fake(tab, "agent")
        let reply = try decode(PaneOutputReply.self, try await output(service, pane: paneID))
        #expect(reply.tabID == tab.id)
        #expect(try await output(service, tab: userTab.id).ok == false)
    }

    @Test func outputByPaneWithSeveralAgentTabsAsksForTab() async throws {
        let store = AppStateStore()
        let service = makeService(store)
        let (paneID, _) = try await agentPane(store, service)
        _ = try await newTab(service, paneID: paneID)
        #expect(try await output(service, pane: paneID).error == "pane \(paneID.uuidString) has 2 tabs opened by batty; pass --tab")
    }

    @Test func outputByPaneWithNoAgentTabFails() async throws {
        let store = AppStateStore()
        let service = makeService(store)
        let pane = store.sessions[0].focusedPaneAnyKind
        #expect(try await output(service, pane: pane.id).error?.contains("has no tab opened with batty") == true)
    }

    @Test func outputWithATabOutsideThePaneFails() async throws {
        let store = AppStateStore()
        let service = makeService(store)
        let (_, tab) = try await agentPane(store, service)
        let other = try #require(store.sessions[0].tree.allPanes.first { !$0.tabs.contains { $0.id == tab.id } })
        #expect(try await output(service, pane: other.id, tab: tab.id).error == "tab \(tab.id.uuidString) is not in pane \(other.id.uuidString)")
    }

    @Test func outputOfAnUnknownIdFails() async throws {
        let store = AppStateStore()
        let service = makeService(store)
        #expect(try await output(service, pane: UUID()).error == "unknown pane id")
        #expect(try await output(service, tab: UUID()).error == "unknown tab id")
        #expect(try await output(service).error == "--pane or --tab is required")
    }

    @Test func outputOfAClosedTabFailsAsUnknown() async throws {
        let store = AppStateStore()
        let service = makeService(store)
        let (paneID, _) = try await agentPane(store, service)
        let tabID = try await newTab(service, paneID: paneID)
        store.closeTab(id: tabID)
        #expect(try await output(service, tab: tabID).error == "unknown tab id")
    }

    @Test func outputOfANonTerminalPaneFails() async throws {
        let store = AppStateStore()
        let service = makeService(store)
        let split = PaneSplitRequest(paneID: store.sessions[0].focusedPaneAnyKind.id, direction: .horizontal, kind: .gitStatus)
        let reply = try decode(PaneSplitReply.self, try await start(service, verb: XPCVerb.paneSplit, payload: split).value)
        #expect(try await output(service, pane: reply.paneID).error == "pane is not a terminal pane")
    }

    @Test func outputOfAPlainAgentTabReportsStateNone() async throws {
        let store = AppStateStore()
        let service = makeService(store)
        let (paneID, _) = try await agentPane(store, service)
        let tabID = try await newTab(service, paneID: paneID)
        fake(try #require(store.tabRuntime(id: tabID)), "$ echo typed\ntyped")
        let reply = try decode(PaneOutputReply.self, try await output(service, tab: tabID))
        #expect(reply.state == .none)
        #expect(reply.exitCode == nil)
        #expect(reply.lines == ["$ echo typed", "typed"])
    }

    @Test func outputReportsExitedStateAndExitCode() async throws {
        let store = AppStateStore()
        let service = makeService(store)
        let (paneID, tab) = try await agentPane(store, service, command: "make")
        fake(tab, "error\n\(HeldScreenFooter.text)\n")
        let token = try #require(tab.commandExitReport).token
        #expect(tab.commandRun.exitReported(title: CommandExitNotice.reportTitle(token: token), body: "3"))
        let reply = try decode(PaneOutputReply.self, try await output(service, pane: paneID))
        #expect(reply.state == .exited)
        #expect(reply.exitCode == 3)
        #expect(reply.lines == ["error"])
    }

    @Test func outputHonoursTail() async throws {
        let store = AppStateStore()
        let service = makeService(store)
        let (paneID, tab) = try await agentPane(store, service)
        fake(tab, (1 ... 50).map(String.init).joined(separator: "\n"))
        #expect(try decode(PaneOutputReply.self, try await output(service, pane: paneID, tail: 3)).lines == ["48", "49", "50"])
        #expect(try decode(PaneOutputReply.self, try await output(service, pane: paneID)).lines.count == 50)
    }

    @Test(arguments: [0, 1001])
    func outputRejectsATailOutOfRange(tail: Int) async throws {
        let store = AppStateStore()
        let service = makeService(store)
        let (paneID, _) = try await agentPane(store, service)
        let response = try await output(service, pane: paneID, tail: tail)
        #expect(response.ok == false)
        #expect(response.error == "tail must be between 1 and 1000")
    }

    @Test func outputReplyIsByteCapped() async throws {
        let store = AppStateStore()
        let service = makeService(store)
        let (paneID, tab) = try await agentPane(store, service)
        let line = String(repeating: "x", count: 1023)
        fake(tab, Array(repeating: line, count: 600).joined(separator: "\n"))
        let reply = try decode(PaneOutputReply.self, try await output(service, pane: paneID, tail: 600))
        #expect(reply.truncated)
        #expect(reply.lines.count == 256)
        #expect(reply.lines.reduce(0) { $0 + $1.utf8.count + 1 } - 1 <= PaneOutputLimits.maximumBytes)
    }

    /// A `--wait` Tab types its command into a shell; after it exits the
    /// screen is still the agent's to read.
    @Test func outputWaitTabIsReadableAfterItsCommandExits() async throws {
        let store = AppStateStore()
        let service = makeService(store)
        let pane = store.sessions[0].focusedPaneAnyKind
        guard case let .created(_, _, tabID) = store.newTabForXPC(paneID: pane.id, sourceTabID: nil, command: nil, workingDirectory: nil, background: false) else {
            Issue.record("tab not created")
            return
        }
        let tab = try #require(store.tabRuntime(id: tabID))
        tab.commandRun.beginTyped(command: "echo before-exit")
        tab.commandRun.willType()
        tab.commandRun.commandFinished(exitCode: 0, durationNanos: 1)
        fake(tab, "$ echo before-exit\nbefore-exit\n$ ")
        let reply = try decode(PaneOutputReply.self, try await output(service, tab: tabID))
        #expect(reply.state == .exited)
        #expect(reply.exitCode == 0)
        #expect(reply.lines.contains("before-exit"))
    }
}
