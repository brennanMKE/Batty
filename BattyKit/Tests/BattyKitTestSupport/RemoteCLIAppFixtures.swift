// RemoteCLIAppFixtures.swift

@testable import BattyHostTestSupport
@testable import BattyKit
import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol

/// The app side of `batty remote` (#0834), against a scripted gateway.
@MainActor
final class RemoteCLIFixture {
    static let gordon = GatewayPairedServer(pin: "aa11aa11aa11", name: "Gordon's Mac mini", pairedAt: .distantPast, lastConnectedAt: nil,
                                            addresses: [GatewayServerAddress(kind: .manual, host: "gordon.example.net", port: 7443)],
                                            lastWorkingAddress: nil, shortName: "gordon")
    static let joe = GatewayPairedServer(pin: "bb22bb22bb22", name: "Joe's Mac", pairedAt: .distantPast, lastConnectedAt: nil,
                                         addresses: [], lastWorkingAddress: nil, shortName: "joe")
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let me = "cc33"
    static let usage = TerminalUsage(active: 3, activeLimit: 32, agentActive: 2, agentLimit: 16, createsRemaining: 1, refillSeconds: 9,
                                     server: ServerUsage(active: 7, limit: 128))

    let testDefaults = TestDefaults()
    let calls = FakeTargetedGatewayCalls()
    let store: AppStateStore
    private(set) var specs: [(RemoteServerRef, RemoteTerminalRequest)] = []

    init(flag: Bool = true, optIn: Bool = true, agentControl: Bool = false, projectRuns: Bool = false, servers: [GatewayPairedServer] = [gordon, joe]) {
        let defaults = testDefaults.defaults
        defaults.set(optIn, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        defaults.set(agentControl, forKey: SettingsPreference.remoteAgentControlKey)
        defaults.set(false, forKey: SettingsPreference.systemNotificationsKey)
        let flags = FeatureFlags(sharedProjectImages: false, remoteTerminals: flag, projectRuns: projectRuns)
        let pane = PaneRuntime(tabs: [TabRuntime(workingDirectory: NSHomeDirectory(), hostBridgeFactory: .disabled)])
        store = AppStateStore(sessions: [SessionRuntime(tree: SplitTree(root: .leaf(pane)))], preferences: defaults, featureFlags: flags)
        store.isBattyActiveProvider = { false }
        let directory = RemoteServerDirectory(calls: FakeGatewayCalls(), awaitConnected: { .disabled }, gateOn: { true }, localHostName: "x", defaults: TestDefaults().defaults)
        directory.replace(with: servers)
        store.remoteServerDirectory = directory
        store.remoteCalls = calls
        store.remoteTabSpecFactory = { [unowned self] server, request in
            specs.append((server, request))
            return RemoteTabSpec(server: server, request: request, channel: FakeRemoteChannel(), clock: TestClock())
        }
    }

    var pane: PaneRuntime { store.sessions[0].tree.allPanes[0] }

    static func terminal(_ id: String, state: TerminalState = .running, creator: TerminalCreator? = .device(name: "Batty", keyHash: me),
                         client: String? = "batty", controlledBy: TerminalCreator? = nil, purpose: TerminalPurpose = .agent,
                         controller: String? = nil, tags: [String] = [], lastInputAt: Date? = nil, lastOutputAt: Date? = now) -> TerminalInfo {
        TerminalInfo(id: id, title: "zsh", workingDirectory: "/src", command: "make", createdAt: now, lastOutputAt: lastOutputAt, columns: 120, rows: 40,
                     controller: controller, controlledBy: controlledBy, state: state, creator: creator, client: client, tags: tags,
                     purpose: purpose, lastInputAt: lastInputAt)
    }

    func list(_ terminals: [TerminalInfo], on server: GatewayPairedServer = gordon) {
        calls.answer("terminals", pin: server.pin, with: .success(.terminals(terminals)))
    }

    func device(on server: GatewayPairedServer = gordon) {
        calls.answer("device", pin: server.pin, with: .success(.device(DeviceInfo(deviceName: "Batty", keyHash: Self.me, permissions: ["controlOwn"], usage: Self.usage))))
    }

    func tearDown() { testDefaults.tearDown() }
}
