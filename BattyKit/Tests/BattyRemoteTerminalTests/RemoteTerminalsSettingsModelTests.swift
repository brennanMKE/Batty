// RemoteTerminalsSettingsModelTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BattyXPCCore
import Foundation
import GatewayProtocol
import Testing

@MainActor
struct RemoteTerminalsSettingsModelTests {
    private let testDefaults = TestDefaults()
    private var defaults: UserDefaults { testDefaults.defaults }
    private static let flagOn = FeatureFlags(sharedProjectImages: false, remoteTerminals: true)
    private static let flagOff = FeatureFlags(sharedProjectImages: false, remoteTerminals: false)

    private final class Calls {
        var connects = 0
        var disconnects = 0
    }

    nonisolated private static let connected: GatewayClient.Status = .connected(GatewayHelloAck(protocolVersion: GatewayProtocolVersion.current, gatewayVersion: "t", pid: 1, key: GatewayChannelFixtures.readyKey))

    private func isolatedDirectory(calls: FakeGatewayCalls = FakeGatewayCalls()) -> RemoteServerDirectory {
        let defaults = defaults
        let flags = Self.flagOn
        return RemoteServerDirectory(calls: calls, awaitConnected: { Self.connected },
                                     gateOn: { SettingsPreference.remoteTerminalsEnabled(flags: flags, defaults: defaults) },
                                     localHostName: "Cameron", defaults: TestDefaults().defaults)
    }

    private func model(agent: FakeHostAgent = FakeHostAgent(), flags: FeatureFlags = flagOn, calls: Calls = Calls(), directory: RemoteServerDirectory? = nil) -> RemoteTerminalsSettingsModel {
        RemoteTerminalsSettingsModel(
            agent: agent,
            statusModel: GatewayClientStatusModel(client: GatewayClient(opener: FailingGatewayOpener(), clock: TestClock())),
            flags: flags,
            defaults: defaults,
            connect: { calls.connects += 1 },
            disconnect: { calls.disconnects += 1 },
            directory: directory ?? isolatedDirectory()
        )
    }

    @Test func sectionHiddenWithFlagOff() {
        #expect(!RemoteTerminalsSettingsModel.sectionVisible(flags: FeatureFlags(sharedProjectImages: true, remoteTerminals: false)))
        #expect(!RemoteTerminalsSettingsModel.sectionVisible(flags: FeatureFlags(sharedProjectImages: false)))
    }

    @Test func sectionVisibleWithFlagOn() {
        #expect(RemoteTerminalsSettingsModel.sectionVisible(flags: Self.flagOn))
    }

    @Test func startsFromThePreference() {
        #expect(!model().isOn)
        defaults.set(true, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        #expect(model().isOn)
    }

    @Test func toggleWritesThePreference() {
        let model = model()
        model.setEnabled(true)
        #expect(model.isOn)
        #expect(defaults.bool(forKey: SettingsPreference.remoteTerminalsEnabledKey))
        model.setEnabled(false)
        #expect(!model.isOn)
        #expect(defaults.object(forKey: SettingsPreference.remoteTerminalsEnabledKey) as? Bool == false)
    }

    @Test func turningOnRegistersAndConnects() {
        let agent = FakeHostAgent()
        let calls = Calls()
        model(agent: agent, calls: calls).setEnabled(true)
        #expect(agent.registerCount == 1)
        #expect(calls.connects == 1)
    }

    @Test func turningOffDisconnectsAndUnregisters() {
        let agent = FakeHostAgent()
        let calls = Calls()
        let model = model(agent: agent, calls: calls)
        model.setEnabled(true)
        model.setEnabled(false)
        #expect(agent.unregisterCount == 1)
        #expect(calls.disconnects == 1)
    }

    @Test func nothingRegistersOrConnectsUntilTheUserTurnsItOn() {
        let agent = FakeHostAgent()
        let calls = Calls()
        model(agent: agent, calls: calls).refresh()
        #expect(agent.registerCount == 0)
        #expect(calls.connects == 0)
    }

    @Test func flagOffNeverRegistersEvenWhenToggled() {
        defaults.set(true, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        let agent = FakeHostAgent()
        let calls = Calls()
        let model = model(agent: agent, flags: Self.flagOff, calls: calls)
        model.refresh()
        model.setEnabled(true)
        #expect(agent.registerCount == 0)
        #expect(calls.connects == 0)
    }

    @Test func appearWithOptInOnConnectsWithoutRegistering() {
        defaults.set(true, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        let agent = FakeHostAgent()
        let calls = Calls()
        model(agent: agent, calls: calls).refresh()
        #expect(agent.registerCount == 0)
        #expect(calls.connects == 1)
    }

    @Test func requiresApprovalShowsGuidance() {
        let agent = FakeHostAgent()
        agent.stateAfterRegister = .requiresApproval
        let model = model(agent: agent)
        #expect(!model.showsApprovalGuidance)
        model.setEnabled(true)
        #expect(model.showsApprovalGuidance)
    }

    // MARK: - A helper out of reach (#1254)

    private func optedIn(_ agent: FakeHostAgent, _ calls: Calls, _ gateway: FakeGatewayCalls = FakeGatewayCalls()) -> (RemoteTerminalsSettingsModel, RemoteServerDirectory) {
        defaults.set(true, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        gateway.answer("servers", with: .success(.servers([Self.gordon])))
        let directory = isolatedDirectory(calls: gateway)
        return (model(agent: agent, calls: calls, directory: directory), directory)
    }

    @Test func setUpHelperRegistersAndConnects() async {
        let agent = FakeHostAgent()
        let calls = Calls()
        let (model, directory) = optedIn(agent, calls)
        model.perform(.setUp)
        #expect(agent.registerCount == 1)
        #expect(calls.connects == 1)
        #expect(model.agentState == .enabled)
        await awaitTaskBounded(model.directoryReload)
        #expect(directory.servers.map(\.name) == ["gordon"])
    }

    @Test func tryAgainRegistersNothing() async {
        let agent = FakeHostAgent()
        let calls = Calls()
        let (model, directory) = optedIn(agent, calls)
        model.perform(.tryAgain)
        #expect(agent.registerCount == 0)
        #expect(calls.connects == 1)
        await awaitTaskBounded(model.directoryReload)
        #expect(directory.servers.map(\.name) == ["gordon"])
    }

    @Test func openingSettingsRegistersNothing() {
        let agent = FakeHostAgent()
        let (model, _) = optedIn(agent, Calls())
        model.refresh()
        #expect(agent.registerCount == 0)
        #expect(model.agentState == .notRegistered)
    }

    @Test func noButtonActsWithTheSettingOff() {
        let agent = FakeHostAgent()
        let calls = Calls()
        let model = model(agent: agent, calls: calls)
        #expect(model.helperFix == nil)
        model.perform(.setUp)
        #expect(agent.registerCount == 0)
        #expect(calls.connects == 0)
    }

    @Test func whichButtonIsOffered() {
        let fix = RemoteTerminalsSettingsModel.helperFix
        let down = GatewayClient.Status.unavailable("gone")
        #expect(fix(.notRegistered, down) == .setUp)
        #expect(fix(.requiresApproval, down) == nil)
        #expect(fix(.enabled, down) == .tryAgain)
        #expect(fix(.unknown, down) == .tryAgain)
        for status in [GatewayClient.Status.disabled, .connecting, .versionMismatch(gateway: nil, app: 1), Self.connected] {
            #expect(fix(.notRegistered, status) == nil)
        }
    }

    @Test func keyLineWording() {
        func ack(_ key: GatewayKeyStatus) -> GatewayClient.Status {
            .connected(GatewayHelloAck(protocolVersion: 1, gatewayVersion: "t", pid: 1, key: key))
        }
        let line = RemoteTerminalsSettingsModel.keyLine
        #expect(line(.disabled) == nil)
        #expect(line(.connecting) == "Connecting to the background helper…")
        #expect(line(.versionMismatch(gateway: nil, app: 1)) == "Background helper version doesn't match Batty. Quit and reopen Batty.")
        #expect(line(.unavailable("gone")) == "Background helper not available: gone")
        #expect(line(ack(.ready(GatewayKeyInfo(protection: .secureEnclave, fallbackReason: nil, pin: "p")))) == "This Mac's key: Protected by the Secure Enclave")
        #expect(line(ack(.ready(GatewayKeyInfo(protection: .software, fallbackReason: "no enclave", pin: "p")))) == "This Mac's key: Stored in a file (no enclave)")
        #expect(line(ack(.ready(GatewayKeyInfo(protection: .software, fallbackReason: nil, pin: "p")))) == "This Mac's key: Stored in a file")
        #expect(line(ack(.failed(reason: "denied"))) == "This Mac's key couldn't be read: denied. Batty left it as it is.")
    }

    @Test func approvalGuidanceNamesTheVariant() {
        #expect(RemoteTerminalsSettingsModel.approvalGuidance(appName: ServiceNames.Variant.prod.appProductName) == "Allow Batty in System Settings › General › Login Items.")
        #expect(RemoteTerminalsSettingsModel.approvalGuidance(appName: ServiceNames.Variant.beta.appProductName) == "Allow Batty Beta in System Settings › General › Login Items.")
        let prod = RemoteTerminalsSettingsModel(
            agent: FakeHostAgent(),
            statusModel: GatewayClientStatusModel(client: GatewayClient(opener: FailingGatewayOpener(), clock: TestClock())),
            flags: Self.flagOn, defaults: defaults, connect: {}, disconnect: {}, variant: .prod
        )
        #expect(prod.approvalGuidance == "Allow Batty in System Settings › General › Login Items.")
    }

    @Test func gatewayConnectedOnlyWhenTheKeyIsReady() {
        func ack(_ key: GatewayKeyStatus) -> GatewayClient.Status {
            .connected(GatewayHelloAck(protocolVersion: 1, gatewayVersion: "t", pid: 1, key: key))
        }
        let connected = RemoteTerminalsSettingsModel.isGatewayConnected
        #expect(connected(ack(.ready(GatewayKeyInfo(protection: .software, fallbackReason: nil, pin: "p")))))
        #expect(!connected(ack(.failed(reason: "denied"))))
        #expect(!connected(.connecting))
        #expect(!connected(.disabled))
        #expect(!connected(.unavailable("gone")))
        #expect(!model().isGatewayConnected)
    }

    private static let gordon = GatewayPairedServer(pin: "aa11", name: "Gordon", pairedAt: .distantPast, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil, shortName: "gordon")

    @Test func turningTheOptInOffClearsTheDirectory() {
        let directory = isolatedDirectory()
        directory.replace(with: [Self.gordon])
        model(directory: directory).setEnabled(false)
        #expect(directory.servers.isEmpty)
    }

    @Test func turningTheOptInOnReloadsTheDirectory() async {
        let gateway = FakeGatewayCalls()
        gateway.answer("servers", with: .success(.servers([Self.gordon])))
        let directory = isolatedDirectory(calls: gateway)
        let model = model(directory: directory)
        model.setEnabled(true)
        await model.directoryReload?.value
        #expect(directory.servers == [RemoteServerRef(pin: "aa11", name: "gordon")])
    }
}
