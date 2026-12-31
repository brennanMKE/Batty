// AgentTabOwnershipTests.swift

@testable import BattyHostTestSupport
import Foundation
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

/// Which Tabs `pane output` may read: only those `pane split` / `tab new`
/// created over XPC.
@MainActor
struct AgentTabOwnershipTests {
    private let noContent: @MainActor (PaneContentKind) -> (any PaneContentLifecycle)? = { _ in nil }

    private func service(_ store: AppStateStore) -> AppXPCService {
        let hostStore = TerminalHostStore()
        return AppXPCService(store: { store }, clock: TestClock(), resolvedShell: { "/bin/zsh" }, commandWaitTab: { TabRuntimeCommandWaitTab(tab: $0, hostStore: hostStore) })
    }

    private func perform(_ service: AppXPCService, verb: String, payload: some Encodable) async throws -> XPCResponse {
        let requestData = try JSONEncoder().encode(XPCRequest(verb: verb, payload: try JSONEncoder().encode(payload)))
        let data: Data = await withCheckedContinuation { continuation in
            service.perform(requestData, connectionID: nil) { continuation.resume(returning: $0) }
        }
        return try JSONDecoder().decode(XPCResponse.self, from: data)
    }

    private func split(_ store: AppStateStore, command: String? = nil, kind: PaneContentKind? = nil) async throws -> PaneRuntime {
        let request = PaneSplitRequest(paneID: store.sessions[0].focusedPaneAnyKind.id, direction: .horizontal, command: command, kind: kind)
        let response = try await perform(service(store), verb: XPCVerb.paneSplit, payload: request)
        let reply = try JSONDecoder().decode(PaneSplitReply.self, from: try #require(response.payload))
        return try #require(store.sessions[0].tree.allPanes.first { $0.id == reply.paneID })
    }

    @Test func xpcPaneSplitMarksTheNewTab() async throws {
        let pane = try await split(AppStateStore())
        #expect(pane.tabs.map(\.openedByAgent) == [true])
    }

    @Test func xpcPaneSplitWithCommandMarksTheNewTab() async throws {
        let pane = try await split(AppStateStore(), command: "make")
        #expect(pane.tabs.map(\.openedByAgent) == [true])
    }

    @Test func xpcViewSplitMarksNothing() async throws {
        let store = AppStateStore()
        let pane = try await split(store, kind: .gitStatus)
        #expect(pane.kind != .terminal)
        #expect(store.sessions[0].tree.allPanes.flatMap(\.tabs).allSatisfy { !$0.openedByAgent })
    }

    @Test(arguments: [nil, "make"] as [String?])
    func newTabForXPCMarksTheTab(command: String?) throws {
        let store = AppStateStore()
        let pane = store.sessions[0].focusedPaneAnyKind
        guard case let .created(_, _, tabID) = store.newTabForXPC(paneID: pane.id, sourceTabID: nil, command: command, workingDirectory: nil, background: false) else {
            Issue.record("tab not created")
            return
        }
        #expect(try #require(store.tabRuntime(id: tabID)).openedByAgent)
    }

    @Test func aUserAddedTabIsNotMarked() throws {
        let store = AppStateStore()
        let tab = try #require(store.addTab(toPaneID: store.sessions[0].focusedPaneAnyKind.id))
        #expect(tab.openedByAgent == false)
        #expect(store.sessions[0].focusedPaneAnyKind.tabs.allSatisfy { !$0.openedByAgent })
    }

    @Test func aUserSplitIsNotMarked() throws {
        let store = AppStateStore()
        let pane = try #require(store.windows[0].createPane(kind: .terminal, contentFactory: noContent))
        #expect(pane.tabs.allSatisfy { !$0.openedByAgent })
    }

    @Test func aUserTabAddedToAnAgentPaneIsNotMarked() async throws {
        let store = AppStateStore()
        let pane = try await split(store)
        let tab = try #require(store.addTab(toPaneID: pane.id))
        #expect(tab.openedByAgent == false)
        #expect(pane.tabs.filter(\.openedByAgent).count == 1)
    }

    @Test func aProjectStartupTabIsNotMarked() throws {
        let project = Project(name: "P", rootPath: NSTemporaryDirectory(), layout: ProjectLayout(root: .pane(.terminal(tabs: [ProjectTab(title: "build", workingDirectory: ".", startupCommand: "make")]))))
        let tree = try ProjectTreeBuilder.build(project: project, contentFactory: noContent, isSessionSelected: true)
        let tabs = tree.allPanes.flatMap(\.tabs)
        #expect(!tabs.isEmpty)
        #expect(tabs.allSatisfy { !$0.openedByAgent })
    }

    @Test func aServerTabIsNotMarked() throws {
        let store = AppStateStore()
        let made = try #require(store.makeServerTerminal(from: store.sessions[0].focusedPaneAnyKind.id, direction: .horizontal, workingDirectory: nil))
        #expect(made.tab.openedByAgent == false)
    }

    @Test func thePhotonInstallTabIsNotMarked() throws {
        let fixture = try PhotonServeFixture()
        let tab = try #require(fixture.store.openPhotonInstallPane(command: PhotonInstall.command))
        #expect(tab.openedByAgent == false)
    }
}
