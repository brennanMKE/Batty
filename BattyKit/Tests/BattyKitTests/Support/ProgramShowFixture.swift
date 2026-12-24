// ProgramShowFixture.swift

@testable import BattyChannelCore
@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// Requests to show another terminal, sent to a store whose server is scripted. The requesting Tab
/// is the second of three in its Pane, and another Session is in front.
@MainActor
final class ProgramShowFixture {
    static let server = ProgramChangeFixture.server
    static let otherServer = ProgramChangeFixture.otherServer
    nonisolated static let myKey = "cc33"
    static let verbs = AppStateStore.programRequestVerbs + [.terminalShow]
    nonisolated static let created = Date(timeIntervalSince1970: 1_800_000_000)

    let testDefaults = TestDefaults()
    let clock = TestClock()
    let calls = GatedGatewayCalls()
    let channel = FakeRemoteChannel()
    let tab: TabRuntime
    let before: TabRuntime
    let after: TabRuntime
    let session: SessionRuntime
    let front: SessionRuntime
    let store: AppStateStore
    private(set) var answers: [ChannelAnswer] = []
    private(set) var bytes: [Data] = []

    init(server: RemoteServerRef = server, terminalShow: Bool = false) {
        func local() -> TabRuntime { TabRuntime(workingDirectory: "/Users/me", hostBridgeFactory: .disabled) }
        var spec = RemoteTabSpec(server: server, request: .attach(terminalID: "asking", role: .controller), channel: channel, clock: clock)
        spec.acceptsProgramRequests = true
        tab = TabRuntime(hostBridgeFactory: .disabled, remote: spec)
        tab.remote?.announceNotice = { _ in }
        (before, after) = (local(), local())
        let pane = PaneRuntime(tabs: [before, tab, after])
        session = SessionRuntime(title: "Client work", tree: SplitTree(root: .leaf(pane)), titleOverride: true)
        front = SessionRuntime(title: "Other", tree: SplitTree(root: .leaf(PaneRuntime(tabs: [local()]))), titleOverride: true)
        let defaults = testDefaults.defaults
        defaults.set(true, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        defaults.set(false, forKey: SettingsPreference.systemNotificationsKey)
        store = AppStateStore(sessions: [front, session], preferences: defaults,
                              projectsFileURL: URL(fileURLWithPath: testDefaults.suiteName + "-projects/projects.json"),
                              featureFlags: FeatureFlags(sharedProjectImages: false, remoteTerminals: true, terminalShow: terminalShow))
        store.isBattyActiveProvider = { false }
        store.nameSuggester = nil
        store.remoteCalls = calls
        store.remoteServerDirectory = RemoteServerDirectory(calls: FakeGatewayCalls(), awaitConnected: { .disabled }, gateOn: { true },
                                                            localHostName: "x", defaults: defaults)
        store.windows[0].selectedSessionID = front.id
        store.remoteTabSpecFactory = { [clock] server, request in
            RemoteTabSpec(server: server, request: request, channel: FakeRemoteChannel(), clock: clock)
        }
        let window = store.windows[0]
        window.setSessionColor(id: session.id, to: SessionColor.teal.rawValue, remembering: false)
        store.setSessionThemePair(ThemePair(dark: "Nord", light: "Nord Light"), for: session)
        serve([Self.terminal()])
        tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "asking", connection: .live(.controller)))
    }

    @MainActor deinit {
        for tab in store.windows.flatMap(\.sessions).flatMap({ $0.tree.allPanes }).flatMap(\.tabs) {
            TerminalHostStore.shared.releaseTerminalView(forTabID: tab.id)
        }
        TerminalHostStore.shared.releaseTerminalView(forTabID: tab.id)
        testDefaults.tearDown()
    }

    // MARK: - The server

    /// Made by another program with this Mac's key.
    nonisolated static func terminal(
        _ id: String = "theirs", title: String = "zsh", folder: String? = "/srv/website", command: String? = "/bin/zsh -lic claude",
        created: Date = created, controller: String? = nil, state: TerminalState = .running, creator: TerminalCreator? = .device(name: "This Mac", keyHash: myKey),
        client: String? = "belfry", description: String? = "Claude: website"
    ) -> TerminalInfo {
        TerminalInfo(id: id, title: title, workingDirectory: folder, command: command, createdAt: created, columns: 80, rows: 24,
                     controller: controller, state: state, creator: creator, client: client, description: description)
    }

    func serve(_ terminals: [TerminalInfo], permissions: [String] = ["controlOwn", "observeOthers"], capabilities: [String] = [ServerCapability.streamIfUncontrolled]) {
        calls.answer("terminals", with: .success(.terminals(terminals)))
        calls.answer("device", with: .success(.device(DeviceInfo(deviceName: "This Mac", keyHash: Self.myKey, permissions: permissions))))
        calls.answer("info", with: .success(.info(ServerInfo(name: "cameron", serverVersion: "1", keyHash: Self.server.pin, capabilities: capabilities))))
    }

    /// The server is bound to an account that this Mac has no sign-in to, which only its answer says.
    func requireSignIn() {
        var info = ServerInfo(name: "cameron", serverVersion: "1", keyHash: Self.server.pin, capabilities: [ServerCapability.streamIfUncontrolled])
        info.account = AccountRequirements(issuer: "https://id.example.test", audience: "batty-show", recentSignInSeconds: 600)
        calls.answer("info", with: .success(.info(info)))
    }

    /// How often the server was asked for its terminals.
    var lookups: Int { calls.received.buffered.count { $0.kind == "terminals" } }

    // MARK: - Asking

    var offers: RemoteRequestOffers { tab.remote!.requestOffers }
    var question: RemoteRequestQuestion? { offers.offer?.question }
    var statuses: [ChannelStatus] { answers.map(\.status) }
    var pane: PaneRuntime { session.tree.allPanes[0] }
    /// The Tabs of this Session that weren't there at first.
    var opened: [TabRuntime] {
        session.tree.allPanes.flatMap(\.tabs).filter { ![before.id, tab.id, after.id].contains($0.id) }
    }
    var openedAnywhere: Int { store.windows.flatMap(\.sessions).flatMap { $0.tree.allPanes }.flatMap(\.tabs).count - 4 }

    static func request(_ args: [String: ChannelJSON] = [:]) throws -> ValidatedChannelRequest {
        let args = ["id": .string("theirs")].merging(args) { $1 }
        return try ChannelRequest.validate(try ChannelRequest(verb: ChannelVerb.terminalShow.rawValue, args: args).encoded())
    }

    /// Up to the lookup.
    @discardableResult
    func send(_ args: [String: ChannelJSON] = [:], verbs: [ChannelVerb]? = verbs, policy: RemoteProgramRequestPolicy = .ask) throws -> UUID {
        let request = try Self.request(args)
        store.receiveProgramRequest(.success(request), from: tab.id, policy: policy, requester: "claude", mac: "Test MacBook", verbs: verbs) { [weak self] data in
            guard let answer = try? ChannelAnswer.decode(data) else {
                Issue.record("unreadable answer")
                return
            }
            self?.bytes.append(data)
            self?.answers.append(answer)
        }
        return request.id
    }

    /// Everything the last lookup leads to has happened after this.
    func lookedUp() async { await offers.latestLookup?.work?.value }

    /// Up to the question, or the answer without one.
    func ask(_ args: [String: ChannelJSON] = [:]) async throws {
        try send(args)
        await lookedUp()
    }

    func allow() async throws {
        offers.allow(try #require(offers.offer).id)
        await lookedUp()
    }

    func decline() throws { offers.decline(try #require(offers.offer).id) }

    func shown(_ index: Int = 0) throws -> ChannelTerminalShown {
        try #require(answers.indices.contains(index) ? answers[index].result(as: ChannelTerminalShown.self) : nil)
    }

    func row(_ label: String) -> String? { question?.rows.first { $0.label == label }?.after }

    func moveTabToFront() {
        pane.tabs.removeAll { $0.id == tab.id }
        front.tree.allPanes[0].tabs.append(tab)
    }

    func expectNothingOpened(sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(openedAnywhere == 0, sourceLocation: sourceLocation)
        #expect(session.tree.allPanes.count == 1, sourceLocation: sourceLocation)
    }
}
