// SettingsPaneContentTests.swift

@testable import BattyCLITestSupport
@testable import BattyHostTestSupport
import BattyCLICore
import BelfryProtocol
import Foundation
import GatewayProtocol
import SwiftUI
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport
@testable import BattyServe

/// What Settings draws, with defaults, gates and models of the test's own.
/// Texts are told apart by their number of characters.
@MainActor
struct SettingsPaneContentTests {
    private final class FeedSource: UpdateSettingsSource {
        var checksAutomatically = true
        var installsAutomatically = true
        var allowsAutomaticInstall: Bool { true }
        func observe(_ onChange: @escaping @MainActor () -> Void) {}
    }

    private let testDefaults = TestDefaults()
    private var defaults: UserDefaults { testDefaults.defaults }

    private func show(_ view: some View, height: CGFloat = 1000, _ read: (HeaderSnapshot) async throws -> Void) async rethrows {
        let snapshot = HeaderSnapshot(view.defaultAppStorage(defaults), size: CGSize(width: 620, height: height))
        defer { snapshot.probe.tearDown() }
        await snapshot.probe.settleConverged()
        try await read(snapshot)
    }

    private func form(@ViewBuilder _ content: () -> some View) -> some View {
        Form { content() }.formStyle(.grouped)
    }

    // MARK: - General

    @Test func theTopFiveSwitchIsOffUntilTheUserTurnsItOn() async throws {
        let title = "Move sessions you work in into the top 5"
        try await show(GeneralSettingsView(store: nil, updates: nil), height: 1800) { snapshot in
            #expect(try !snapshot.isOn(title))
            try await snapshot.turnOn(title)
            #expect(defaults.bool(forKey: SettingsPreference.autoPromoteSessionsKey))
        }
    }

    @Test func updatesShowOnlyInABuildWithAFeed() async throws {
        let title = "Download and install updates automatically"
        try await show(GeneralSettingsView(store: nil, updates: UpdateSettingsModel(source: FeedSource())), height: 1800) { snapshot in
            let installs = try snapshot.isOn(title)
            #expect(installs)
        }
        await show(GeneralSettingsView(store: nil, updates: nil), height: 1800) { snapshot in
            #expect(snapshot.frames(of: "Always show Servers in the toolbar").count == 1, "\(snapshot.texts)")
            #expect(snapshot.frames(of: title).isEmpty)
        }
    }

    /// The status is on the line of **Getting Started**.
    @Test func thePhotonRowOffersTheInstallOnlyWhenItIsMissing() async throws {
        let install = "Install PhotonHTTP\u{2026}", path = "/fake/bin/photon"
        let f = try ProjectBackgroundFixture()
        let store = f.appStore()
        func isStatus(_ text: String, in snapshot: HeaderSnapshot) -> Bool {
            guard let link = snapshot.frames(of: "Getting Started").first else { return false }
            return snapshot.frames(of: text).contains { abs($0.midY - link.midY) < 6 }
        }
        store.locatePhoton = { _ in nil }
        await show(GeneralSettingsView(store: store, updates: nil), height: 1800) { snapshot in
            await snapshot.probe.pump { isStatus("Not installed", in: snapshot) }
            #expect(snapshot.frames(of: install).count == 1, "\(snapshot.texts)")
        }
        store.locatePhoton = { _ in URL(fileURLWithPath: path) }
        await show(GeneralSettingsView(store: store, updates: nil), height: 1800) { snapshot in
            await snapshot.probe.pump { isStatus("Installed at \(path)", in: snapshot) }
            #expect(snapshot.frames(of: install).isEmpty && !isStatus("Not installed", in: snapshot), "\(snapshot.texts)")
        }
    }

    // MARK: - Appearance

    @Test func theBackgroundCanBeChosenAndReset() async throws {
        let f = try ProjectBackgroundFixture()
        let section = TerminalBackgroundSettingsSection(store: f.appStore(), snapshot: .constant(.off))
        await show(form { section }) { snapshot in
            #expect(snapshot.frames(of: "Choose\u{2026}").count == 1, "\(snapshot.texts)")
            #expect(snapshot.frames(of: "Manage Images\u{2026}").isEmpty, "the images have no window of their own")
            let last = snapshot.texts.max { $0.frame.minY < $1.frame.minY }
            #expect(last?.characters == "Restore Defaults".count, "\(snapshot.texts)")
        }
    }

    // MARK: - Advanced

    @Test func everyMCPToolAtStartIsOffUntilTheUserTurnsItOn() async throws {
        let title = "Load every MCP tool at start"
        try await show(form { MCPAllToolsRow() }) { snapshot in
            #expect(try !snapshot.isOn(title))
            try await snapshot.turnOn(title)
            #expect(MCPToolGroupsPreference.loadAll(defaults: defaults))
        }
    }

    /// One agent is on this Mac, the others aren't.
    @Test func theAgentsAreListedWithTheirState() async throws {
        let fixture = try AgentInstallFixture()
        defer { fixture.cleanUp() }
        let identity = try fixture.identity(), installer = fixture.installer()
        let model = AgentIntegrationModel(identity: { identity }, installer: { installer })
        try await show(form { AgentHostRows(model: model) }) { snapshot in
            await snapshot.probe.pump { !model.statuses.isEmpty }
            await snapshot.probe.settleConverged()
            let agent = try #require(snapshot.frames(of: AgentHostStatus.displayName(.crossTool)).last, "\(snapshot.texts)")
            let status = snapshot.frames(of: "Not installed")
            #expect(status.count == 1 && status.allSatisfy { abs($0.midY - agent.midY) < 20 }, "\(status) \(agent)")
            #expect(snapshot.frames(of: "Not found").count == AgentHostStatus.order.count - 1)
            #expect(snapshot.frames(of: "Install Selected\u{2026}").count == 1)
        }
    }

    // MARK: - Remote Terminals

    @Test func remoteTerminalsAreHiddenByTheirFlag() async throws {
        let marker = "Remote Terminals (Preview)"
        for isOn in [true, false] {
            let flags = FeatureFlags(sharedProjectImages: !isOn, remoteTerminals: isOn)
            await show(RemoteTerminalsSettingsGate(flags: flags) { _ in Text(marker) }) { snapshot in
                #expect(snapshot.frames(of: marker).count == (isOn ? 1 : 0))
            }
        }
        await show(RemoteTerminalsSettingsGate(flags: nil) { _ in Text(marker) }) { snapshot in
            #expect(snapshot.frames(of: marker).isEmpty)
        }
    }

    /// The servers and the search for them follow the switch, off at first.
    @Test func serversAreHiddenWithTheOptInOff() async throws {
        let title = "Open terminals on other Macs"
        let onlyWhenOn = ["Paired Servers", "Add Server\u{2026}", "Found Nearby", "Find Nearby"]
        let agent = FakeHostAgent()
        let (section, _) = remoteSection(calls: FakeGatewayCalls(), agent: agent)
        try await show(form { section }) { snapshot in
            #expect(try !snapshot.isOn(title))
            for text in onlyWhenOn { #expect(snapshot.frames(of: text).isEmpty, "\(text): \(snapshot.texts)") }
            #expect(agent.registerCount == 0)
            try await snapshot.turnOn(title)
            for text in onlyWhenOn { await snapshot.probe.pump { !snapshot.frames(of: text).isEmpty } }
        }
    }

    @Test func onlyAServerThatPassesRequestsOnHasTheirSetting() async throws {
        let title = "Requests from programs"
        defaults.set(true, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        for capabilities in [["open/1", ServerCapability.clientRequests], ["open/1"]] {
            let calls = FakeGatewayCalls()
            var server = RemoteServerDirectoryFixtures.joe
            server.details = GatewayServerDetails(serverVersion: "0.4.5", platform: nil, capabilities: capabilities, learnedAt: Date(timeIntervalSince1970: 0))
            calls.answer("servers", with: .success(.servers([server])))
            let (section, servers) = remoteSection(calls: calls)
            await servers.reload()
            try await show(form { section }) { snapshot in
                await snapshot.probe.pump { !snapshot.frames(of: "Links from programs").isEmpty }
                /// What the picker beside the title shows.
                @MainActor func value() -> Int? {
                    guard let label = snapshot.frames(of: title).first else { return nil }
                    return snapshot.texts.first { $0.frame.minX > label.maxX && abs($0.frame.midY - label.midY) < 6 }?.characters
                }
                guard capabilities.contains(ServerCapability.clientRequests) else {
                    #expect(snapshot.frames(of: title).isEmpty, "\(snapshot.texts)")
                    return
                }
                #expect(value() == "Allow".count, "\(snapshot.texts)")
                servers.setProgramPolicy(.never, pin: server.pin)
                await snapshot.probe.pump { value() == "Never".count }
            }
        }
    }

    /// Off at first; what is missing on a server shows only while it is on.
    @Test func thePromptSwitchNeedsItsFlagAndSaysWhatAServerLacks() async throws {
        let title = "Show permission prompts of servers in the Bell Feed"
        let line = "joe: turned off in Belfry there."
        defaults.set(true, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        let calls = FakeGatewayCalls()
        calls.answer("servers", with: .success(.servers([RemoteServerDirectoryFixtures.joe])))
        var told: [Bool] = [], reads = 0
        let settings = PromptAlertSettings(
            watchers: {
                reads += 1
                return [RemoteServerDirectoryFixtures.joe.pin: .off]
            },
            changed: { told.append(defaults.bool(forKey: SettingsPreference.promptAlertsKey)) })
        for promptAlerts in [settings, nil] {
            defaults.removeObject(forKey: SettingsPreference.promptAlertsKey)
            let (section, servers) = remoteSection(calls: calls, promptAlerts: promptAlerts)
            await servers.reload()
            try await show(form { section }, height: 1600) { snapshot in
                await snapshot.probe.pump { !snapshot.frames(of: "Always show Remote Terminals in the toolbar").isEmpty }
                guard promptAlerts != nil else {
                    #expect(snapshot.frames(of: title).isEmpty, "\(snapshot.texts)")
                    return
                }
                #expect(try !snapshot.isOn(title))
                #expect(snapshot.frames(of: line).isEmpty && reads == 0 && told.isEmpty)
                try await snapshot.turnOn(title)
                await snapshot.probe.pump { !snapshot.frames(of: line).isEmpty }
                #expect(told == [true], "the value is stored before the app hears of it")
            }
        }
    }

    private func remoteSection(calls: FakeGatewayCalls, agent: FakeHostAgent = FakeHostAgent(),
                               promptAlerts: PromptAlertSettings? = nil) -> (RemoteTerminalsSettingsSection, RemoteServersModel) {
        let flags = FeatureFlags(sharedProjectImages: false, remoteTerminals: true)
        let directory = RemoteServerDirectory(calls: calls, awaitConnected: { .disabled }, gateOn: { true }, localHostName: "Cameron", defaults: defaults)
        let model = RemoteTerminalsSettingsModel(
            agent: agent, statusModel: GatewayClientStatusModel(client: GatewayClient(opener: FailingGatewayOpener(), clock: TestClock())),
            flags: flags, defaults: defaults, connect: {}, disconnect: {}, directory: directory)
        let discovery = RemoteDiscoveryModel(
            hub: FakeDiscoveryHub(), tailnet: RemoteTailnetDiscovery(runner: ScriptedTailscaleRunner(TailscaleCommandResult(exitCode: 0, stdout: "")), locate: { nil }, calls: calls),
            defaults: defaults, flags: flags, variant: .beta)
        let servers = RemoteServersModel(calls: calls, variant: .beta, localHostName: "Cameron", directory: directory, defaults: defaults, tailscaleInstalled: { false })
        return (RemoteTerminalsSettingsSection(model: model, servers: servers, pairing: RemoteServerPairingModel(calls: calls, clock: TestClock()), discovery: discovery,
                                               promptAlerts: promptAlerts), servers)
    }

    // MARK: - Shortcuts

    /// Every line at the left edge, from the top: a section, then its actions.
    @Test func shortcutsAreListedInTheirSectionsWithoutTheClosedGate() async throws {
        let directory = RemoteServerDirectory(calls: FakeGatewayCalls(), awaitConnected: { .disabled }, gateOn: { true }, localHostName: "Cameron", defaults: defaults)
        directory.replace(with: [RemoteServerDirectoryFixtures.joe])
        let view = ShortcutsSettingsView(
            store: ShortcutsStore(userDefaults: defaults), flags: FeatureFlags(sharedProjectImages: false, remoteTerminals: true), directory: directory)
        for isOpen in [false, true] {
            defaults.set(isOpen, forKey: SettingsPreference.remoteTerminalsEnabledKey)
            let expected = ShortcutSection.allCases.flatMap { section in
                [section.displayName] + ShortcutAction.visible(section.actions, isOpen: { _ in isOpen }).map(\.displayName)
            }
            #expect(expected.contains(ShortcutAction.newRemoteTerminal.displayName) == isOpen)
            await show(view, height: 3000) { snapshot in
                let lines = snapshot.texts.filter { $0.frame.minX < 40 }.sorted { $0.frame.minY < $1.frame.minY }
                #expect(lines.map(\.characters) == expected.map(\.count), "\(lines)")
            }
        }
    }
}
