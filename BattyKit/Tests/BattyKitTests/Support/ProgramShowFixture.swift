// ProgramShowFixture.swift

@testable import BattyChannelCore
@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// Requests to show other terminals, sent to a store whose server is scripted. The requesting Tab
/// is the second of three in its Pane, and another Session is in front.
@MainActor
final class ProgramShowFixture {
    static let server = ProgramChangeFixture.server
    static let otherServer = ProgramChangeFixture.otherServer
    nonisolated static let myKey = "cc33"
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
    /// Sends `terminal.show` to the question, where no request leads any more. Goes with its code.
    let asksTheUser: Bool
    private(set) var answers: [ChannelAnswer] = []
    private(set) var bytes: [Data] = []

    init(server: RemoteServerRef = server, data: any RemoteDataSubscribing = GatewayRemoteData.shared, asksTheUser: Bool = false,
         remoteViews: Bool = false) {
        self.asksTheUser = asksTheUser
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
                              featureFlags: FeatureFlags(sharedProjectImages: false, remoteTerminals: true, remoteViews: remoteViews),
                              remoteViewData: data)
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
        client: String? = "belfry", description: String? = "Claude: website", parent: String? = nil
    ) -> TerminalInfo {
        TerminalInfo(id: id, title: title, workingDirectory: folder, command: command, createdAt: created, columns: 80, rows: 24,
                     controller: controller, state: state, creator: creator, client: client, description: description, parent: parent)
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
        let args = ["ids": ids("theirs")].merging(args) { $1 }
        return try ChannelRequest.validate(try ChannelRequest(verb: ChannelVerb.terminalShow.rawValue, args: args).encoded())
    }

    static func tabRequest(_ id: String = "theirs", background: Bool = false) throws -> ValidatedChannelRequest {
        try ChannelRequest.validate(try ChannelRequest(verb: ChannelVerb.tabNew.rawValue, args: ["ids": ids(id), "background": .bool(background)]).encoded())
    }

    /// Up to the lookup.
    @discardableResult
    func send(_ args: [String: ChannelJSON] = [:], policy: RemoteProgramRequestPolicy = .allow) throws -> UUID {
        try send(Self.request(args), policy: policy)
    }

    @discardableResult
    func send(_ request: ValidatedChannelRequest, policy: RemoteProgramRequestPolicy = .allow) throws -> UUID {
        if asksTheUser, case .terminalShow(let show) = request.action {
            store.askTheUser(show, requestID: request.id, requester: "claude", at: try #require(store.controllingLocation(ofTab: tab.id))) { [weak self] reply in
                let answer: ChannelAnswer = switch reply {
                case .outcome(.ok(let result, let message)): .init(id: request.id, status: .ok, result: result, message: message)
                case .outcome(.failed(let why)): .init(id: request.id, status: .failed, message: why)
                case .outcome(.declined): .init(id: request.id, status: .declined)
                case .busy: .init(id: request.id, status: .busy)
                case .off: .init(id: request.id, status: .off)
                }
                self?.bytes.append((try? answer.encoded()) ?? Data())
                self?.answers.append(answer)
            }
            return request.id
        }
        store.receiveProgramRequest(.success(request), from: tab.id, policy: policy, requester: "claude", mac: "Test MacBook") { [weak self] data in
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
    func lookedUp() async {
        var last: RemoteTerminalLookup?
        while let lookup = offers.latestLookup, lookup !== last {
            await lookup.work?.value
            last = lookup
        }
    }

    /// Up to the answer, or the question.
    func ask(_ args: [String: ChannelJSON] = [:]) async throws {
        try send(args)
        await lookedUp()
    }

    /// A new Tab for `tab new`, up to the answer.
    func askForTab(_ id: String = "theirs", background: Bool = false) async throws {
        try send(Self.tabRequest(id, background: background))
        await lookedUp()
    }

    func allow() async throws {
        offers.allow(try #require(offers.offer).id)
        await lookedUp()
    }

    func decline() throws { offers.decline(try #require(offers.offer).id) }

    static func ids(_ ids: String...) -> ChannelJSON { .array(ids.map { .string($0) }) }

    func forgetAnswers() { (answers, bytes) = ([], []) }

    /// What an answer says of its only terminal.
    func shown(_ index: Int = 0) throws -> ChannelTerminalsShown.Terminal {
        let result = try results(index)
        try #require(result.count == 1)
        return result[0]
    }

    func results(_ index: Int = 0) throws -> [ChannelTerminalsShown.Terminal] {
        let result = try #require(answers.indices.contains(index) ? answers[index].result(as: ChannelTerminalsShown.self) : nil)
        #expect(result.changed == result.terminals.contains { $0.state == "opened" })
        return result.terminals
    }

    /// The rows of the block at `index`, by label.
    func block(_ index: Int) -> [String: String] {
        guard let groups = question?.groups, groups.indices.contains(index) else { return [:] }
        return Dictionary(groups[index].rows.map { ($0.label, $0.after) }, uniquingKeysWith: { $0 + $1 })
    }

    func row(_ label: String) -> String? { question?.rows.first { $0.label == label }?.after }

    /// A Tab in the other Session that controls the terminal.
    @discardableResult
    func holdHere(_ id: String = "theirs", channel: FakeRemoteChannel = FakeRemoteChannel()) throws -> TabRuntime {
        let spec = RemoteTabSpec(server: Self.server, request: .attach(terminalID: id, role: .controller), channel: channel, clock: clock)
        let tab = try #require(front.tree.allPanes[0].addRemoteTab(store.stampingRemoteControl(spec), select: false))
        tab.remoteBridge?.start()
        tab.remoteBridge?.handleResize(RemoteTerminalBridgeTests.grid)
        #expect(store.remoteInputOwner(pin: Self.server.pin, terminalID: id) == .person)
        return tab
    }

    func moveTabToFront() {
        pane.tabs.removeAll { $0.id == tab.id }
        front.tree.allPanes[0].tabs.append(tab)
    }

    func expectNothingOpened(sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(openedAnywhere == 0, sourceLocation: sourceLocation)
        #expect(session.tree.allPanes.count == 1, sourceLocation: sourceLocation)
    }
}
