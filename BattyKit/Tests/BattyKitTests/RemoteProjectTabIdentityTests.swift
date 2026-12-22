// RemoteProjectTabIdentityTests.swift

@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// A Belfry server that keeps its terminals between opens.
nonisolated final class StatefulRemoteHost: @unchecked Sendable {
    private let lock = NSLock()
    private var terminals: [TerminalInfo] = []

    var all: [TerminalInfo] { lock.withLock { terminals } }

    func reply(_ call: GatewayCall) -> Result<GatewayReply, GatewayCallError> {
        lock.withLock {
            switch call {
            case .device:
                return .success(.device(DeviceInfo(deviceName: "Batty", keyHash: RemoteTerminalBridgeTests.ackKeyHash, permissions: ["controlOwn"])))
            case .terminals(_, let labels):
                return .success(.terminals(terminals.filter { t in labels.allSatisfy { t.labels[$0.key] == $0.value } }))
            case .create(_, let body):
                let info = TerminalInfo(
                    id: "t\(terminals.count)", title: "zsh", createdAt: Date(timeIntervalSince1970: Double(terminals.count)), columns: 80, rows: 24,
                    creator: .device(name: "Mac", keyHash: RemoteTerminalBridgeTests.ackKeyHash), client: body.client, labels: body.labels, tags: body.tags)
                terminals.append(info)
                return .success(.created(info, usage: nil))
            default:
                return .success(.done)
            }
        }
    }
}

/// A Project's Tabs keep their terminals on a Belfry server when its layout
/// changes between two opens (#1023).
@MainActor
struct RemoteProjectTabIdentityTests {
    static let threeTabs: [ProjectPane] = [
        .terminal(tabs: ["A", "B", "C"].map { ProjectTab(title: $0) }), ProjectPane(kind: .systemMetrics),
    ]
    static let twoPanes: [ProjectPane] = [.terminal(tabs: [ProjectTab(title: "A")]), .terminal(tabs: [ProjectTab(title: "B")])]

    private func tabs(_ session: SessionRuntime) -> [TabRuntime] { session.tree.allPanes.flatMap(\.tabs).filter(\.isRemote) }

    /// Attaches every Tab not yet attached; the terminal id per Tab title.
    private func attach(_ session: SessionRuntime) async -> [String: String] {
        var out: [String: String] = [:]
        for tab in tabs(session) {
            guard let bridge = tab.remoteBridge else { continue }
            if bridge.snapshot.terminalID == nil {
                bridge.handleResize(RemoteTerminalBridgeTests.grid)
                await bridge.pendingAttach?.value
            }
            out[tab.titleOverride ?? "?"] = bridge.snapshot.terminalID
        }
        return out
    }

    /// Opens, changes the live layout, updates the Project, closes and reopens.
    private func roundTrip(
        _ panes: [ProjectPane], change: (AppStateStore, WindowRuntime, SessionRuntime) throws -> Void
    ) async throws -> (before: [String: String], after: [String: String], terminals: Int) {
        let f = try RemoteProjectFixture(plainSession: true, panes: panes)
        defer { f.tearDown() }
        let host = StatefulRemoteHost()
        let channel = FakeRemoteChannel()
        channel.reply { host.reply($0) }
        f.store.remoteTabSpecFactory = { RemoteTabSpec(server: $0, request: $1, channel: channel, clock: TestClock()) }
        let first = try f.open()
        let window = try f.window(of: first)
        window.selectedSessionID = first.id
        _ = await attach(first)
        try change(f.store, window, first)
        let before = await attach(first)
        let draft = SaveSessionAsProject.draft(for: first, destination: .update(f.project.id), store: f.store)
        try f.store.projectStore.upsert(draft.makeProject())
        f.store.removeSession(id: first.id)
        let second = try f.open()
        #expect(second.id != first.id)
        return (before, await attach(second), host.all.count)
    }

    @Test func removingATabKeepsEachTabsTerminal() async throws {
        let r = try await roundTrip(Self.threeTabs) { store, _, session in store.closeTab(id: session.tree.allPanes[0].tabs[0].id) }
        #expect(r.before == ["B": "t1", "C": "t2"])
        #expect(r.after == r.before)
        #expect(r.terminals == 3)
    }

    @Test func reorderingTabsKeepsEachTabsTerminal() async throws {
        let r = try await roundTrip(Self.threeTabs) { _, _, session in
            let pane = session.tree.allPanes[0]
            pane.tabs.insert(pane.tabs.remove(at: 2), at: 0)
        }
        #expect(r.before == ["A": "t0", "B": "t1", "C": "t2"])
        #expect(r.after == r.before)
        #expect(r.terminals == 3)
    }

    @Test func savingACommandTTabKeepsItsTerminal() async throws {
        let r = try await roundTrip(Self.threeTabs) { store, window, session in
            try #require(store.newTabFollowingHome(in: window, paneID: session.tree.allPanes[0].id)).titleOverride = "D"
        }
        #expect(r.before == ["A": "t0", "B": "t1", "C": "t2", "D": "t3"])
        #expect(r.after == r.before)
        #expect(r.terminals == 4)
    }

    @Test func splittingBeforeAPaneKeepsEachPanesTerminal() async throws {
        let r = try await roundTrip(Self.twoPanes) { store, window, session in
            window.focusPane(id: session.tree.allPanes[0].id)
            store.splitFollowingHome(in: window, direction: .horizontal)
            session.tree.allPanes.flatMap(\.tabs).first { $0.titleOverride == nil }?.titleOverride = "N"
        }
        #expect(r.before == ["A": "t0", "B": "t1", "N": "t2"])
        #expect(r.after == r.before)
        #expect(r.terminals == 3)
    }
}
