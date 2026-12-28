// ProgramChangeFixture.swift

@testable import BattyChannelCore
@testable import BattyKit
import Foundation
import GatewayProtocol
import Testing

/// Requests that change something, sent to a store past the bridge, and what was answered.
@MainActor
final class ProgramChangeFixture {
    static let server = RemoteServerRef(pin: "PIN-THIS", name: "cameron")
    static let otherServer = RemoteServerRef(pin: "PIN-OTHER", name: "gordon")
    static let folder = "/Users/me/Developer/Widget"

    let testDefaults = TestDefaults()
    let clock = TestClock()
    let reminderClock = TestClock(now: ReminderFixture.anchor)
    let notifier = SpyReminderNotifier()
    let nameCache = SessionNameCache(
        fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("batty-program-changes-\(UUID().uuidString).json"),
        debounce: .seconds(3600), homeDirectory: "/Users/me")
    private(set) var answers: [ChannelAnswer] = []
    private(set) var bytes: [Data] = []
    private var tabs: [UUID] = []
    private var lastRequestID: UUID?
    /// Every answer as it arrives, for a change that ends on a later turn.
    private let arrivals = AsyncMailbox<ChannelAnswer>()

    @MainActor deinit {
        for id in tabs { TerminalHostStore.shared.releaseTerminalView(forTabID: id) }
        testDefaults.tearDown()
    }

    func remoteTab(_ server: RemoteServerRef = server, title: String? = nil, channel: FakeRemoteChannel = FakeRemoteChannel()) -> TabRuntime {
        let spec = RemoteTabSpec(server: server, request: .attach(terminalID: "t1", role: .controller), channel: channel, clock: clock)
        let tab = TabRuntime(titleOverride: title, hostBridgeFactory: .disabled, remote: spec)
        tab.remote?.announceNotice = { _ in }
        tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .live(.controller)))
        tabs.append(tab.id)
        return tab
    }

    /// A Tab that takes requests from its stream. Nothing is applied to it, so its connection is
    /// what `channel`'s events make it.
    func requestingTab(_ server: RemoteServerRef = server, channel: any RemoteGatewayChannel, accepts: Bool = true) -> TabRuntime {
        var spec = RemoteTabSpec(server: server, request: .attach(terminalID: "t1", role: .controller), channel: channel, clock: clock)
        spec.acceptsProgramRequests = accepts
        let tab = TabRuntime(hostBridgeFactory: .disabled, remote: spec)
        tab.remote?.announceNotice = { _ in }
        tabs.append(tab.id)
        return tab
    }

    /// A Tab restored at a relaunch, on another program's terminal the user allowed it.
    func restoredTab(_ server: RemoteServerRef, channel: any RemoteGatewayChannel, controls: RemoteControlRegistry) -> TabRuntime {
        var spec = RemoteTabSpec(server: server, request: .restore(terminalID: "t1", savedRole: .controller), channel: channel, clock: clock)
        spec.controls = controls
        spec.isAgreed = true
        let tab = TabRuntime(hostBridgeFactory: .disabled, remote: spec)
        tab.remote?.announceNotice = { _ in }
        tabs.append(tab.id)
        return tab
    }

    func localTab(folder: String = folder) -> TabRuntime {
        TabRuntime(workingDirectory: folder, hostBridgeFactory: .disabled)
    }

    func session(_ tabs: [TabRuntime], title: String = "Client work", pinned: Bool = true) -> SessionRuntime {
        SessionRuntime(title: title, tree: SplitTree(root: .leaf(PaneRuntime(tabs: tabs))), titleOverride: pinned)
    }

    func store(_ sessions: [SessionRuntime], zone: TimeZone = ReminderFixture.zone, notifies: Bool = false) -> AppStateStore {
        let defaults = testDefaults.defaults
        defaults.set(notifies, forKey: SettingsPreference.systemNotificationsKey)
        let store = AppStateStore(
            sessions: sessions, nameCache: nameCache, notifier: notifier, preferences: defaults,
            projectsFileURL: URL(fileURLWithPath: testDefaults.suiteName + "-projects/projects.json"),
            reminderClock: reminderClock, reminderCalendar: { ReminderFixture.calendar(in: zone) })
        store.isBattyActiveProvider = { false }
        store.nameSuggester = nil
        return store
    }

    /// Gives `session` a look with no default value in it.
    func dress(_ session: SessionRuntime, in store: AppStateStore) {
        let window = store.windows[0]
        window.setSessionColor(id: session.id, to: SessionColor.teal.rawValue, remembering: false)
        window.setSessionSymbol(id: session.id, to: ProjectSymbol.hammer.systemName, remembering: false)
        store.setSessionThemePair(ThemePair(dark: "Nord", light: "Nord Light"), for: session)
    }

    func send(_ verb: ChannelVerb, _ args: [String: ChannelJSON], from tab: TabRuntime, to store: AppStateStore,
              requester: String? = "claude") throws {
        try receive(ChannelRequest(verb: verb.rawValue, args: args).encoded(), from: tab, to: store, requester: requester)
    }

    /// The bytes of a request, as they arrive on `tab`'s stream.
    func receive(_ body: Data, from tab: TabRuntime, to store: AppStateStore, requester: String? = "claude") throws {
        let request = try ChannelRequest.validate(body)
        lastRequestID = request.id
        store.receiveProgramRequest(.success(request), from: tab.id, policy: .allow, requester: requester, mac: "Test MacBook") { [weak self] data in
            guard let answer = try? ChannelAnswer.decode(data) else {
                Issue.record("unreadable answer")
                return
            }
            self?.bytes.append(data)
            self?.answers.append(answer)
            self?.arrivals.put(answer)
        }
    }

    /// The server gives up on the request sent last: nobody can be answered any more.
    func giveUp(on tab: TabRuntime, in store: AppStateStore) throws {
        store.cancelProgramRequest(id: try #require(lastRequestID), from: tab.id, reason: .timedOut)
    }

    /// `project.create` with a name renames the Session after Allow, for tests that need a
    /// question. Every other verb is as in the app.
    static func renaming(_ store: AppStateStore) -> ProgramChangePreparer {
        { [weak store] action, location in
            guard let store else { return .unsupported }
            guard case .projectCreate(let draft) = action, let name = draft.name else { return store.prepareProgramChange(action, at: location) }
            let session = location.session
            return .change(PreparedProgramChange(
                question: RemoteRequestQuestion(sessionID: session.id, title: "A program on cameron wants to change this Session",
                                                rows: [.init(label: "Name", before: session.title, after: name)], action: .allow),
                perform: { [weak store] finish in
                    store?.renameSession(id: session.id, to: name)
                    finish(.ok(nil, message: "Renamed."))
                }))
        }
    }

    /// The arguments of a `project.create` that `renaming` asks about.
    static func asking(_ name: String = "Help Desk") -> [String: ChannelJSON] { ["from-session": .bool(true), "name": .string(name)] }

    func offers(_ tab: TabRuntime) throws -> RemoteRequestOffers { try #require(tab.remote).requestOffers }

    func question(_ tab: TabRuntime) throws -> RemoteRequestQuestion? { try offers(tab).offer?.question }

    /// Allows the open question, which must be there.
    func allow(_ tab: TabRuntime) throws {
        let offers = try offers(tab)
        offers.allow(try #require(offers.offer).id)
    }

    /// Runs `work` and gives the first answer after it.
    func answer(after work: () throws -> Void) async throws -> ChannelAnswer {
        while !arrivals.buffered.isEmpty { _ = await arrivals.next() }
        try work()
        return try #require(await arrivals.next())
    }

    /// Sends one request that must be answered at once, without a question.
    func answer(_ verb: ChannelVerb, _ args: [String: ChannelJSON], from tab: TabRuntime, to store: AppStateStore) throws -> ChannelAnswer {
        let count = answers.count
        try send(verb, args, from: tab, to: store)
        #expect(try offers(tab).offer == nil)
        try #require(answers.count == count + 1)
        return answers[count]
    }
}
