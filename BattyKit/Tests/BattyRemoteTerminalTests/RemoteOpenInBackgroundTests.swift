// RemoteOpenInBackgroundTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// Open in Background on an agent's row of the Remote Terminals list (#1311).
@MainActor
struct RemoteOpenInBackgroundTests {
    private typealias Base = RemoteTerminalBridgeFixtures

    @MainActor
    private final class Fixture {
        let base = RemoteCreateFixture()
        let channel = FakeRemoteChannel()
        let server = RemoteServerRef(pin: "aa11", name: "gordon")

        init() {
            let channel = channel
            var info = RemoteAgreedTabTests.theirs(labels: [RemoteNamedAgent.label: "AWS"])
            info.purpose = .agent
            info.parent = "t0"
            channel.reply(Base.serving([info], capabilities: Base.offered))
            base.store.remoteTabSpecFactory = { RemoteTabSpec(server: $0, request: $1, channel: channel, clock: TestClock()) }
        }

        func openInBackground() -> TabRuntime? {
            base.store.openRemoteTerminalInBackground(on: server, terminalID: "t1", in: base.window)
        }
    }

    @Test func itSelectsAndFocusesNothing() throws {
        let f = Fixture()
        defer { f.base.tearDown() }
        let (store, window, pane) = (f.base.store, f.base.window, f.base.firstPane)
        var activated: [WindowID] = []
        store.windowActivationObserver = { activated.append($0.id) }
        let before = (pane.activeTabID, window.selectedSessionID, f.base.tree.focusedPaneID)
        let tab = try #require(f.openInBackground())
        #expect(pane.tabs.map(\.id) == [before.0, tab.id])
        #expect((pane.activeTabID, window.selectedSessionID, f.base.tree.focusedPaneID) == before)
        #expect(activated.isEmpty)
        #expect(!tab.openedByAgent)
        #expect(store.bellFeed.entries.isEmpty)
        tab.remoteBridge?.close()
    }

    /// It watches, and comes back watching.
    @Test func itOffersTakeControl() async throws {
        let f = Fixture()
        defer { f.base.tearDown() }
        let bridge = try #require(f.openInBackground()?.remoteBridge)
        bridge.start()
        bridge.handleResize(Base.grid)
        let open = try #require(await f.channel.opens.next())
        await bridge.pendingAttach?.value
        #expect(open.role == .observer)
        open.events(.frame(.replayEnd))
        await bridge.pendingControlLookup?.value
        let snapshot = bridge.snapshot
        #expect(RemoteTabControl.available(connection: snapshot.connection, observedSlot: snapshot.observedSlot, control: snapshot.control,
                                           gateOpen: true, canControlOnServer: true) == .takeControl)
        let record = try #require(bridge.persistedRecord)
        #expect(record.role == .observer && record.agreed && !record.agreedToControl)
        bridge.close()
    }

    @Test func aSecondClickOpensNoSecondTab() throws {
        let f = Fixture()
        defer { f.base.tearDown() }
        let tab = try #require(f.openInBackground())
        #expect(f.openInBackground() === tab)
        #expect(f.base.firstPane.tabs.count == 2)
        tab.remoteBridge?.close()
    }

    @Test func withTheGateClosedNothingOpens() {
        let f = Fixture()
        defer { f.base.tearDown() }
        f.base.defaults.set(false, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        #expect(f.openInBackground() == nil)
        #expect(f.base.firstPane.tabs.count == 1)
    }
}
