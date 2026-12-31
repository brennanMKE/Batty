// RemoteTerminalsProdGateTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BattyXPCCore
import Foundation
import GatewayProtocol
import Testing

/// With Prod's real flags (#0838), the Settings section is the only remote
/// surface until the user opts in and adds a server.
@MainActor
struct RemoteTerminalsProdGateTests {
    private static let prod = FeatureFlags.resolved(bundleIdentifier: ServiceNames.Variant.prod.appBundleIdentifier, environment: [:])

    nonisolated private static let connected: GatewayClient.Status = .connected(GatewayHelloAck(protocolVersion: GatewayProtocolVersion.current, gatewayVersion: "t", pid: 1, key: GatewayChannelFixtures.readyKey))

    private final class Calls {
        var connects = 0
    }

    private struct Surfaces {
        var menuVisible: Bool
        var palette: [PaletteCommand]
        var toolbar: RemoteTerminalRegistry.Summary?
        var summaryCalls: Int
        var plusMenu: [SlidingTabBarAddMenuItem]
        var shortcutGateOpen: Bool
    }

    private func surfaces(_ f: RemoteCreateFixture) -> Surfaces {
        let state = f.store.remoteMenuState()
        var summaryCalls = 0
        let toolbar = RemoteTerminalsToolbarItem.visibleSummary(
            flags: state.flags, optIn: state.optIn, servers: state.servers, alwaysShow: true, isShown: true
        ) {
            summaryCalls += 1
            return RemoteTerminalRegistry.Summary(active: 0, needsYou: 0, tint: .plain)
        }
        return Surfaces(
            menuVisible: RemoteTerminalsMenu.isVisible(flags: state.flags, optIn: state.optIn, servers: state.servers),
            palette: RemoteTerminalsMenu.paletteCommands(state: state, hasTerminalPane: true, create: { _ in }, showSheet: {}, showList: {}),
            toolbar: toolbar,
            summaryCalls: summaryCalls,
            plusMenu: PaneView.plusMenuItems(appStore: f.store, paneID: f.firstPane.id, optIn: state.optIn),
            shortcutGateOpen: f.store.isShortcutGateOpen(.remoteTerminals)
        )
    }

    private func expectHidden(_ s: Surfaces) {
        #expect(!s.menuVisible)
        #expect(s.palette.isEmpty)
        #expect(s.toolbar == nil)
        #expect(s.summaryCalls == 0)
        #expect(s.plusMenu.isEmpty)
        #expect(!s.shortcutGateOpen)
    }

    @Test func prodFlagsAreTheOnesUnderTest() {
        #expect(Self.prod.remoteTerminals)
        #expect(Self.prod.remoteViews)
    }

    @Test func remoteViewsGateClosedInProdWithoutOptInOrServer() {
        for (optIn, paired, expected) in [(false, true, false), (true, false, false), (false, false, false), (true, true, true)] {
            let f = RemoteCreateFixture(flags: Self.prod, optIn: optIn, servers: [])
            defer { f.tearDown() }
            #expect(SettingsPreference.remoteViewsEnabled(flags: Self.prod, defaults: f.defaults, hasPairedServer: paired) == expected)
        }
    }

    @Test func settingsSectionShowsInProd() {
        #expect(RemoteTerminalsSettingsModel.sectionVisible(flags: Self.prod))
    }

    @Test(arguments: [false, true])
    func noRemoteUIWithOptInOff(paired: Bool) {
        let f = RemoteCreateFixture(flags: Self.prod, optIn: false, servers: paired ? [RemoteCreateFixture.gordon] : [])
        defer { f.tearDown() }
        #expect(f.store.remoteServerDirectory.servers.isEmpty == !paired)
        expectHidden(surfaces(f))
        #expect(!SettingsPreference.remoteTerminalsEnabled(flags: Self.prod, defaults: f.defaults))
    }

    @Test func noRemoteUIWithOptInOnAndNoServer() {
        let f = RemoteCreateFixture(flags: Self.prod, optIn: true, servers: [])
        defer { f.tearDown() }
        #expect(SettingsPreference.remoteTerminalsEnabled(flags: Self.prod, defaults: f.defaults))
        expectHidden(surfaces(f))
    }

    @Test func remoteUIWithOptInOnAndOneServer() {
        let f = RemoteCreateFixture(flags: Self.prod, optIn: true, servers: [RemoteCreateFixture.gordon])
        defer { f.tearDown() }
        let s = surfaces(f)
        #expect(s.menuVisible)
        let titles = s.palette.map(\.title)
        #expect(titles.contains("New Remote Terminal"))
        #expect(titles.contains("Show Remote Terminals"))
        #expect(s.toolbar != nil)
        #expect(s.plusMenu.map(\.title) == ["New Tab", "New Remote Terminal"])
        #expect(s.shortcutGateOpen)
    }

    @Test func agentsShowNothingWhileTheGateIsClosed() async {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        f.device()
        f.terminals([RemoteNamedAgentFixtures.agent(attention: .init(level: .question))])
        let registry = f.registry()
        await registry.refresh(pins: ["aa11"])
        #expect(registry.summary().needsYou == 1)
        let asked = f.calls.calls.count
        f.gate = false
        registry.stop()
        await registry.refresh(pins: ["aa11"])
        registry.start()
        #expect(registry.listed().isEmpty)
        #expect(registry.summary() == .init(active: 0, needsYou: 0, tint: .plain))
        #expect(f.calls.calls.count == asked)
        #expect(registry.pollTask == nil)
    }

    /// `GatewayRemoteData.subscribe` is the gate for pushed lists; the registry's own comes before it.
    @Test func withTheGateClosedNoFeedIsOpened() async {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        let data = FakeRemoteData()
        f.data = data
        f.capabilities = ["aa11": [RemoteTerminalListFeed.capability]]
        f.openTabs = [OpenRemoteTab(pin: "aa11", terminalID: "t1", tabID: UUID(), isController: true)]
        f.gate = false
        let registry = f.registry()
        registry.start()
        registry.noteWake()
        await registry.refreshWhileOpen()
        #expect(registry.feeds.isEmpty && data.subscribes.isEmpty && f.calls.calls.isEmpty)
        // Remote views off alone: asked as before.
        f.gate = true
        data.gateOpen = false
        f.device()
        f.terminals([RemoteRegistryFixture.terminal("t1")])
        await registry.refresh(pins: ["aa11"])
        #expect(registry.feeds.isEmpty && f.terminalCalls() == 1 && registry.pollTask != nil)
        registry.stop()
    }

    @Test func prodSettingsModelRegistersNothingUntilTurnedOn() {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        let defaults = testDefaults.defaults
        let agent = FakeHostAgent()
        let calls = Calls()
        let flags = Self.prod
        let directory = RemoteServerDirectory(calls: FakeGatewayCalls(), awaitConnected: { Self.connected },
                                              gateOn: { SettingsPreference.remoteTerminalsEnabled(flags: flags, defaults: defaults) },
                                              localHostName: "Cameron", defaults: TestDefaults().defaults)
        let model = RemoteTerminalsSettingsModel(
            agent: agent,
            statusModel: GatewayClientStatusModel(client: GatewayClient(opener: FailingGatewayOpener(), clock: TestClock())),
            flags: flags,
            defaults: defaults,
            connect: { calls.connects += 1 },
            disconnect: {},
            directory: directory
        )
        model.refresh()
        #expect(agent.registerCount == 0)
        #expect(calls.connects == 0)
        model.setEnabled(true)
        #expect(agent.registerCount == 1)
    }

    @Test func prodDirectoryReloadWithOptInUnsetCallsNothing() async {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        let defaults = testDefaults.defaults
        let gateway = FakeGatewayCalls()
        gateway.answer("servers", with: .success(.servers([RemoteCreateFixture.gordon])))
        let flags = Self.prod
        let directory = RemoteServerDirectory(calls: gateway, awaitConnected: { Self.connected },
                                              gateOn: { SettingsPreference.remoteTerminalsEnabled(flags: flags, defaults: defaults) },
                                              localHostName: "Cameron", defaults: TestDefaults().defaults)
        await directory.reload()
        #expect(gateway.calls.isEmpty)
        #expect(directory.servers.isEmpty)
        defaults.set(true, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        await directory.reload()
        #expect(directory.servers.map(\.pin) == ["aa11"])
    }
}
