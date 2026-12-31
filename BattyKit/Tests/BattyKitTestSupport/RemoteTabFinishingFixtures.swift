// RemoteTabFinishingFixtures.swift

@testable import BattyHostTestSupport
import AppKit
@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// Shared setup: a live remote Tab on gordon in the fixture's first Pane.
@MainActor
enum RemoteFinishing {
    nonisolated static let server = RemoteServerRef(pin: "aa11", name: "gordon")

    /// This Mac's own terminal by default: the fake channel's ready key and this app's client.
    nonisolated static func info(
        observers: Int, controller: String?, creator: TerminalCreator? = .device(name: "This Mac", keyHash: RemoteTerminalBridgeFixtures.ackKeyHash), client: String? = "batty"
    ) -> TerminalInfo {
        TerminalInfo(
            id: "t1", title: "zsh", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24, controller: controller, observerCount: observers,
            creator: creator, client: client)
    }

    nonisolated static func listing(_ info: TerminalInfo) -> (GatewayCall) -> Result<GatewayReply, GatewayCallError> {
        { call in
            if case .terminals = call { return .success(.terminals([info])) }
            return .success(.done)
        }
    }

    static func openLive(_ f: RemoteCreateFixture, channel: FakeRemoteChannel, role: TerminalRole) async throws -> TabRuntime {
        let spec = RemoteTabSpec(server: server, request: .attach(terminalID: "t1", role: role), channel: channel, clock: TestClock())
        let tab = try #require(f.store.openRemoteTerminal(spec, inPaneID: f.firstPane.id))
        let bridge = try #require(tab.remoteBridge)
        bridge.handleResize(TerminalGrid(columns: 80, rows: 24))
        let open = try #require(await channel.opens.next())
        open.events(.frame(.replayEnd))
        tab.remote?.apply(bridge.snapshot)
        #expect(tab.remote?.connection == .live(role))
        return tab
    }

    nonisolated static func isTerminate(_ call: GatewayCall) -> Bool {
        if case .terminate = call { true } else { false }
    }

    nonisolated static func isList(_ call: GatewayCall) -> Bool {
        if case .terminals = call { true } else { false }
    }

    /// Answers `.terminals` with `info` and `.info` with a server offering `ifUncontrolled`.
    nonisolated static func serving(_ info: TerminalInfo) -> (GatewayCall) -> Result<GatewayReply, GatewayCallError> {
        { call in
            switch call {
            case .terminals: .success(.terminals([info]))
            case .info: .success(.info(ServerInfo(name: "gordon", serverVersion: "1", keyHash: server.pin, capabilities: [ServerCapability.streamIfUncontrolled])))
            default: .success(.done)
            }
        }
    }

    /// Closes a live controller Tab on t1, then reopens it with Reconnect
    /// Last on `channel`; returns the reopened Tab's first stream.
    static func reconnectLastController(_ f: RemoteCreateFixture, channel: FakeRemoteChannel) async throws -> FakeRemoteChannel.Open {
        let tab = try await openLive(f, channel: FakeRemoteChannel(), role: .controller)
        f.store.closeTab(id: tab.id)
        #expect(f.store.lastClosedRemoteTab?.role == .controller)
        f.store.remoteTabSpecFactory = { server, request in
            RemoteTabSpec(server: server, request: request, channel: channel, clock: TestClock())
        }
        let reopened = try #require(f.store.reconnectLastRemoteTerminal(in: f.window))
        try #require(reopened.remoteBridge).handleResize(TerminalGrid(columns: 80, rows: 24))
        return try #require(await channel.opens.next())
    }
}
