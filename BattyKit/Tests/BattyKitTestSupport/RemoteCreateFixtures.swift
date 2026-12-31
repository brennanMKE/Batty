// RemoteCreateFixtures.swift

@testable import BattyHostTestSupport
@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol

/// One-step remote creates: ⌃⌘T, the File item and its split alternates,
/// the palette, the + menu and Duplicate Tab all go through
/// `AppStateStore.createRemoteTerminal`.
@MainActor
final class RemoteCreateFixture {
    let testDefaults = TestDefaults()
    static let gordon = GatewayPairedServer(pin: "aa11", name: "Gordon's Mac mini", pairedAt: .distantPast, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil, shortName: "gordon")
    static let joe = GatewayPairedServer(pin: "bb22", name: "Joe's Mac", pairedAt: .distantPast, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil, shortName: "joe")
    let folder = NSHomeDirectory() + "/Developer/x"
    let store: AppStateStore
    private(set) var requests: [(RemoteServerRef, RemoteTerminalRequest)] = []

    init(flag: Bool = true, flags explicitFlags: FeatureFlags? = nil, optIn: Bool = true, servers: [GatewayPairedServer] = [gordon],
         remoteViewData: any RemoteDataSubscribing = GatewayRemoteData.shared) {
        let defaults = testDefaults.defaults
        defaults.set(optIn, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        defaults.set(false, forKey: SettingsPreference.systemNotificationsKey)
        let flags = explicitFlags ?? FeatureFlags(sharedProjectImages: false, remoteTerminals: flag)
        let pane = PaneRuntime(tabs: [TabRuntime(workingDirectory: folder, hostBridgeFactory: .disabled)])
        store = AppStateStore(sessions: [SessionRuntime(tree: SplitTree(root: .leaf(pane)))], preferences: defaults, featureFlags: flags, remoteViewData: remoteViewData)
        store.isBattyActiveProvider = { false }
        let directory = RemoteServerDirectory(calls: FakeGatewayCalls(), awaitConnected: { .disabled }, gateOn: { true }, localHostName: "x", defaults: TestDefaults().defaults)
        directory.replace(with: servers)
        store.remoteServerDirectory = directory
        store.remoteTabSpecFactory = { [unowned self] server, request in
            requests.append((server, request))
            return RemoteTabSpec(server: server, request: request, channel: FakeRemoteChannel(), clock: TestClock())
        }
    }

    var defaults: UserDefaults { testDefaults.defaults }
    var window: WindowRuntime { store.windows[0] }
    var tree: SplitTree { store.sessions[0].tree }
    var firstPane: PaneRuntime { tree.allPanes[0] }
    var lastFolder: String? { requests.last.flatMap { if case .create(let folder, _, _, _, _) = $0.1 { folder } else { nil } } }

    func tab(_ outcome: RemoteCreateOutcome) -> TabRuntime? {
        guard case .created(let id) = outcome else { return nil }
        return tree.allPanes.lazy.compactMap { $0.tabs.first { $0.id == id } }.first
    }

    func tearDown() { testDefaults.tearDown() }
}
