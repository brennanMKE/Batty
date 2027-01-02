// PromptAlertFixture.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

@MainActor
final class PromptNotifierSpy: BellNotifying {
    private(set) var onTabs: [(entry: BellFeedEntry, banner: BellBannerText)] = []
    private(set) var withoutTab: [(title: String, body: String, identifier: String)] = []
    private(set) var summaries: [(body: String, newest: BellFeedEntry, id: UUID)] = []
    private(set) var withdrawn: Set<UUID> = []
    /// What a click on each of them tells Batty, in the order they came.
    private(set) var clicks: [NotificationTapPayload] = []

    var count: Int { onTabs.count + withoutTab.count + summaries.count }

    func post(for entry: BellFeedEntry, banner: BellBannerText, playSound: Bool) {
        onTabs.append((entry, banner))
        clicks.append(NotificationTapPayload(userInfo: BellNotifier.bellUserInfo(for: entry)))
    }

    func withdraw(entryIDs: [UUID]) { withdrawn.formUnion(entryIDs) }
    func postWithoutTab(title: String, body: String, identifier: String) {
        withoutTab.append((title, body, identifier))
        clicks.append(NotificationTapPayload(userInfo: [BellNotifier.entryIdUserInfoKey: identifier]))
    }

    func postMissedSummary(_ body: String, newest: BellFeedEntry, id: UUID) {
        summaries.append((body, newest, id))
        clicks.append(NotificationTapPayload(userInfo: BellNotifier.bellUserInfo(for: newest)))
    }
}

/// A Session with two Panes side by side; the left one has one Tab.
@MainActor
struct PromptTwoPanes {
    let session: SessionRuntime
    let left: PaneRuntime
    let right: PaneRuntime
}

/// A store with the setting on and two paired servers that offer `prompts/1`,
/// with a Tab on a terminal `t0` of the first one, which makes Batty follow it.
@MainActor
final class PromptAlertFixture {
    static let time = Date(timeIntervalSince1970: 1_800_000_000)
    static let flags = FeatureFlags(sharedProjectImages: false, remoteTerminals: true, remoteViews: true, promptAlerts: true)

    let data = FakeRemoteData()
    let clock = TestClock(now: time)
    let notifier = PromptNotifierSpy()
    let base: RemoteCreateFixture
    private(set) var firstTab: TabRuntime?

    var store: AppStateStore { base.store }
    var feed: BellFeedStore { store.bellFeed }
    var session: SessionRuntime { store.sessions[0] }

    init(flags: FeatureFlags = flags, setting: Bool = true) throws {
        base = RemoteCreateFixture(flags: flags, servers: [RemoteCreateFixture.gordon, RemoteCreateFixture.joe], remoteViewData: data)
        base.defaults.set(setting, forKey: SettingsPreference.promptAlertsKey)
        store.notifier = notifier
        store.promptClock = clock
        store.remoteCalls = FakeTargetedGatewayCalls()
        store.remoteTerminalRegistry = store.makeRemoteTerminalRegistry(clock: TestClock(), wakeCenter: nil)
        for pin in ["aa11", "bb22"] {
            store.remoteServerDirectory.noteInfo(pin: pin, ServerInfo(name: pin, serverVersion: "0.5.0", keyHash: pin, capabilities: ["prompts/1"]))
        }
        store.startRemoteTerminalRegistry()
        firstTab = try openTab("t0")
    }

    func tearDown() {
        store.remoteTerminalRegistry.stop()
        store.promptBatches.forEach { $0.task?.cancel() }
        base.tearDown()
    }

    @discardableResult
    func openTab(_ terminalID: String, pin: String = "aa11", in pane: PaneRuntime? = nil, controls: Bool = true) throws -> TabRuntime {
        let role: TerminalRole = controls ? .controller : .observer
        let spec = RemoteTabSpec(server: RemoteServerRef(pin: pin, name: pin == "aa11" ? "gordon" : "joe"),
                                 request: .attach(terminalID: terminalID, role: role), channel: FakeRemoteChannel(), clock: TestClock())
        let tab = try #require(store.openRemoteTerminal(spec, inPaneID: (pane ?? base.firstPane).id))
        tab.remote?.apply(RemoteTerminalSnapshot(terminalID: terminalID, connection: .live(role)))
        return tab
    }

    /// Another Session, whose Pane takes Tabs.
    func addSession() -> SessionRuntime {
        store.windows[0].addSession(tab: TabRuntime(hostBridgeFactory: .disabled), selects: false)
    }

    /// Another Session, which isn't selected.
    func addTwoPanes() throws -> PromptTwoPanes {
        let session = addSession(), left = session.tree.allPanes[0]
        let id = try #require(store.splitPane(id: left.id, direction: .horizontal))
        return PromptTwoPanes(session: session, left: left, right: try #require(session.tree.allPanes.first { $0.id == id }))
    }

    func subscription(_ pin: String = "aa11") -> FakeRemoteSubscription? {
        Array(zip(data.subscribes, data.subscriptions)).last { $0.0.server.pin == pin && $0.0.open.service == "prompts" }?.1
    }

    /// One in a terminal of the server when `terminal` is given.
    static func prompt(_ id: String = "p-1", _ kind: PromptKind = .camera, terminal: String? = nil, program: String? = "ffmpeg",
                       origin: PromptOrigin? = nil, age: TimeInterval = 10,
                       permission: PromptPermission? = nil, confidence: PromptConfidence? = nil) -> PermissionPrompt {
        PermissionPrompt(id: id, kind: kind, permission: permission, firstSeenAt: time.addingTimeInterval(-age), origin: origin ?? (terminal == nil ? .notKnown : .thisServer),
                         source: terminal == nil ? nil : .terminal, terminalID: terminal, programName: program, confidence: confidence)
    }

    /// As the first event often is: nothing but its kind.
    static func bare(_ id: String = "p-1", terminal: String? = nil) -> PermissionPrompt { prompt(id, .privacy, terminal: terminal, program: nil) }

    func send(_ prompts: [PermissionPrompt], pin: String = "aa11", watcher: PromptWatcherState = .running, complete: Bool? = nil,
              reason: PromptWatchReason? = nil, asOf: Date = time) throws {
        let snapshot = PromptsSnapshot(prompts: prompts, asOf: asOf, watcher: watcher, complete: complete, reason: reason)
        try #require(subscription(pin)).send(.snapshot(seq: 1, json: try BelfryJSON.encoder().encode(snapshot)))
    }

    func entry(_ id: String = "p-1", pin: String = "aa11") -> BellFeedEntry? { feed.entries.first { $0.id == PromptRef(pin: pin, id: id).entryID } }

    /// The unread counts of the Tab, its Pane and its Session.
    func counts(_ tab: TabRuntime) -> [Int] {
        guard let place = store.windows[0].locate(tabID: tab.id) else { return [] }
        return [place.tab.unseenBellCount, place.pane.unseenBellCount, place.session.unseenBellCount]
    }

    /// Lets time pass for the notification that waits, and its task end.
    func wait(_ duration: Duration) async {
        let task = store.promptBatches.first?.task
        guard await clock.waitForSleepers(1) else {
            Issue.record("no notification waits")
            task?.cancel()
            return
        }
        if await clock.advance(by: duration) > 0 { await awaitTaskBounded(task) }
    }
}
