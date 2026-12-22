// RemoteProjectTabIdentityTests.swift

@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// A Belfry server that keeps its terminals between opens.
nonisolated final class StatefulRemoteHost: GatewayCalling, @unchecked Sendable {
    static let mac = TerminalCreator.device(name: "Mac", keyHash: RemoteTerminalBridgeTests.ackKeyHash)
    static let otherMac = TerminalCreator.device(name: "MacBook Pro", keyHash: "ffee")

    private let lock = NSLock()
    private var terminals: [TerminalInfo] = []
    private var capabilities = [ServerCapability.terminalTags]
    private var tagError: GatewayCallError?
    private var updates = 0

    private static func keyHash(of creator: TerminalCreator) -> String {
        if case .device(_, let keyHash) = creator { keyHash } else { "" }
    }

    /// The program in it ended.
    func exit(_ id: String) { setState(.exited(code: 0), of: id) }

    func setState(_ state: TerminalState, of id: String) {
        lock.withLock { for index in terminals.indices where terminals[index].id == id { terminals[index].state = state } }
    }

    var all: [TerminalInfo] { lock.withLock { terminals } }
    var tagUpdates: Int { lock.withLock { updates } }
    func setCapabilities(_ value: [String]) { lock.withLock { capabilities = value } }
    func failTagUpdates() { lock.withLock { tagError = .belfry(.http(status: 503, message: "busy")) } }

    /// A terminal from before Tabs had ids, or from another Mac.
    func seed(_ id: String, project: UUID, slot: String?, tab: UUID? = nil, title: String? = nil, creator: TerminalCreator = mac, created: Date = .distantFuture) {
        var labels = [ProjectSlotRequest.projectLabel: project.uuidString.lowercased()]
        labels[ProjectSlotRequest.slotLabel] = slot
        lock.withLock {
            terminals.append(TerminalInfo(
                id: id, title: "zsh", createdAt: created, columns: 80, rows: 24, creator: creator, client: BelfryTerminalTags.currentClientName,
                labels: labels, tags: tab.map { [BelfryTerminalTags.tab($0)] } ?? [], description: title))
        }
    }

    func tabID(of terminalID: String) -> UUID? {
        all.first { $0.id == terminalID }.flatMap { BelfryTerminalTags.tabID(in: $0.tags) }
    }

    func call(_ call: GatewayCall) async throws(GatewayCallError) -> GatewayReply { try reply(call).get() }

    /// `device` is the Mac calling.
    func reply(_ call: GatewayCall, to device: TerminalCreator = mac) -> Result<GatewayReply, GatewayCallError> {
        lock.withLock {
            switch call {
            case .info:
                return .success(.info(ServerInfo(name: "gordon", serverVersion: "1", keyHash: "aa11", capabilities: capabilities)))
            case .device:
                return .success(.device(DeviceInfo(deviceName: "Batty", keyHash: Self.keyHash(of: device), permissions: ["controlOwn"])))
            case .terminals(_, let labels):
                return .success(.terminals(terminals.filter { t in labels.allSatisfy { t.labels[$0.key] == $0.value } }))
            case .create(_, let body):
                let taggable = capabilities.contains(ServerCapability.terminalTags)
                let info = TerminalInfo(
                    id: "t\(terminals.count)", title: "zsh", createdAt: Date(timeIntervalSince1970: Double(terminals.count)), columns: 80, rows: 24,
                    creator: device, client: body.client, labels: body.labels, tags: taggable ? body.tags : [], description: body.description)
                terminals.append(info)
                return .success(.created(info, usage: nil))
            case .updateTags(_, let id, let add, let remove):
                updates += 1
                if let tagError { return .failure(tagError) }
                guard let index = terminals.firstIndex(where: { $0.id == id }) else { return .failure(.belfry(.http(status: 404, message: "gone"))) }
                terminals[index].tags = terminals[index].tags.filter { !remove.contains($0) } + add
                return .success(.terminalTags(terminals[index].tags))
            default:
                return .success(.done)
            }
        }
    }
}

/// A Project's Tabs keep their terminals on a Belfry server when its layout
/// changes between two opens (#1023).
@MainActor
struct RemoteProjectTabIdentityTests {
    static let threeTabs: [ProjectPane] = [
        .terminal(tabs: ["A", "B", "C"].map { ProjectTab(title: $0) }), ProjectPane(kind: .systemMetrics),
    ]
    static let twoPanes: [ProjectPane] = [.terminal(tabs: [ProjectTab(title: "A")]), .terminal(tabs: [ProjectTab(title: "B")])]

    /// The Project's store and server across opens.
    @MainActor
    final class World {
        let f: RemoteProjectFixture
        let host: StatefulRemoteHost
        let channel = FakeRemoteChannel()
        /// Another Mac, or this one with its record lost: only tags are left.
        var forgetsMemory = false
        private let blankDefaults = TestDefaults()

        init(
            _ panes: [ProjectPane]?, startupCommand: String? = nil, host: StatefulRemoteHost = StatefulRemoteHost(),
            device: TerminalCreator = StatefulRemoteHost.mac, backend: LocalOnlyProjectSyncBackend? = nil
        ) throws {
            self.host = host
            f = try RemoteProjectFixture(localRootExists: true, startupCommand: startupCommand, plainSession: true, panes: panes, backend: backend)
            channel.reply { host.reply($0, to: device) }
            f.store.remoteCalls = host
            f.store.remoteTabSpecFactory = { [unowned self] server, request in
                var spec = RemoteTabSpec(server: server, request: request, channel: channel, clock: TestClock())
                if forgetsMemory { spec.tabMemory = RemoteProjectTabMemory(defaults: blankDefaults.defaults) }
                return spec
            }
        }

        var projects: ProjectStore { f.store.projectStore }
        func stored() throws -> Project { try #require(projects.project(id: f.project.id)) }

        func tearDown() {
            f.tearDown()
            blankDefaults.tearDown()
        }

        /// Opens the Project and attaches every Tab.
        func open() async throws -> (SessionRuntime, [String: String]) {
            let session = try f.open()
            try f.window(of: session).selectedSessionID = session.id
            return (session, await attach(session))
        }

        /// Attaches every Tab not yet attached; the terminal id per Tab title.
        func attach(_ session: SessionRuntime) async -> [String: String] {
            var out: [String: String] = [:]
            for tab in session.tree.allPanes.flatMap(\.tabs) {
                guard let bridge = tab.remoteBridge else { continue }
                if bridge.snapshot.terminalID == nil {
                    bridge.handleResize(RemoteTerminalBridgeTests.grid)
                    await bridge.pendingAttach?.value
                    await bridge.pendingTabTagUpdate?.value
                }
                out[tab.titleOverride ?? "?"] = bridge.snapshot.terminalID
            }
            return out
        }

        /// Update Project, as the Project Editor saves it, after `edit`.
        func update(_ session: SessionRuntime, edit: (ProjectEditorViewModel) -> Void = { _ in }) async throws {
            for tab in session.tree.allPanes.flatMap(\.tabs) {
                await awaitTerminalStatePublish { tab.remote == nil || tab.remote?.terminalID == tab.remoteBridge?.snapshot.terminalID }
            }
            let model = ProjectEditorViewModel(store: projects)
            model.projectSaved = { [f] in f.store.applyProjectSave(previous: $0, saved: $1, isDark: true) }
            model.sessionSourceSaved = { [f] in f.store.linkSession($0, to: $1, isDark: true) }
            model.requestNavigation(.newDraft(SaveSessionAsProject.draft(for: session, destination: .update(f.project.id), store: f.store)))
            edit(model)
            try #require(model.save() != nil, "\(String(describing: model.saveError)) \(model.validationIssues)")
            await f.store.remoteProjectRetagTask?.value
        }

        func reopen(closing session: SessionRuntime) async throws -> (SessionRuntime, [String: String]) {
            f.store.removeSession(id: session.id)
            let reopened = try await open()
            #expect(reopened.0.id != session.id)
            return reopened
        }
    }

    /// Opens, changes the live layout, updates the Project, closes and reopens.
    private func roundTrip(
        _ panes: [ProjectPane], forgetsMemory: Bool, change: (AppStateStore, WindowRuntime, SessionRuntime) throws -> Void
    ) async throws -> (before: [String: String], after: [String: String], terminals: Int) {
        let w = try World(panes)
        defer { w.tearDown() }
        let (first, _) = try await w.open()
        try change(w.f.store, w.f.window(of: first), first)
        let before = await w.attach(first)
        try await w.update(first)
        w.forgetsMemory = forgetsMemory
        let (_, after) = try await w.reopen(closing: first)
        return (before, after, w.host.all.count)
    }

    // MARK: - The four reported cases, by tag alone and with this Mac's record

    @Test(arguments: [false, true]) func removingATabKeepsEachTabsTerminal(forgetsMemory: Bool) async throws {
        let r = try await roundTrip(Self.threeTabs, forgetsMemory: forgetsMemory) { store, _, session in store.closeTab(id: session.tree.allPanes[0].tabs[0].id) }
        #expect(r.before == ["B": "t1", "C": "t2"])
        #expect(r.after == r.before)
        #expect(r.terminals == 3, "A's keeps running and no other starts")
    }

    @Test(arguments: [false, true]) func reorderingTabsKeepsEachTabsTerminal(forgetsMemory: Bool) async throws {
        let r = try await roundTrip(Self.threeTabs, forgetsMemory: forgetsMemory) { _, _, session in
            let pane = session.tree.allPanes[0]
            pane.tabs.insert(pane.tabs.remove(at: 2), at: 0)
        }
        #expect(r.before == ["A": "t0", "B": "t1", "C": "t2"])
        #expect(r.after == r.before)
        #expect(r.terminals == 3)
    }

    @Test(arguments: [false, true]) func savingACommandTTabKeepsItsTerminal(forgetsMemory: Bool) async throws {
        let r = try await roundTrip(Self.threeTabs, forgetsMemory: forgetsMemory) { store, window, session in
            try #require(store.newTabFollowingHome(in: window, paneID: session.tree.allPanes[0].id)).titleOverride = "D"
        }
        #expect(r.before == ["A": "t0", "B": "t1", "C": "t2", "D": "t3"])
        #expect(r.after == r.before)
        #expect(r.terminals == 4)
    }

    @Test(arguments: [false, true]) func splittingBeforeAPaneKeepsEachPanesTerminal(forgetsMemory: Bool) async throws {
        let r = try await roundTrip(Self.twoPanes, forgetsMemory: forgetsMemory) { store, window, session in
            window.focusPane(id: session.tree.allPanes[0].id)
            store.splitFollowingHome(in: window, direction: .horizontal)
            session.tree.allPanes.flatMap(\.tabs).first { $0.titleOverride == nil }?.titleOverride = "N"
        }
        #expect(r.before == ["A": "t0", "B": "t1", "N": "t2"])
        #expect(r.after == r.before)
        #expect(r.terminals == 3)
    }

    @Test(arguments: [false, true]) func swappingPanesKeepsEachPanesTerminal(forgetsMemory: Bool) async throws {
        let r = try await roundTrip(Self.twoPanes, forgetsMemory: forgetsMemory) { _, _, session in
            let (first, second) = (session.tree.allPanes[0], session.tree.allPanes[1])
            let tabs = first.tabs
            first.tabs = second.tabs
            second.tabs = tabs
            first.activeTabID = first.tabs[0].id
            second.activeTabID = second.tabs[0].id
        }
        #expect(r.before == ["A": "t0", "B": "t1"])
        #expect(r.after == r.before)
        #expect(r.terminals == 2)
    }

    /// The Tabs have no ids, as after an update restored them. The Save finds
    /// them again by their terminals, though the Editor has moved them.
    @Test(arguments: [false, true]) func removingATabInTheEditorKeepsEachTabsTerminal(forgetsMemory: Bool) async throws {
        let w = try World(Self.threeTabs)
        defer { w.tearDown() }
        let (first, before) = try await w.open()
        for tab in first.tree.allPanes[0].tabs { tab.projectTab = nil }
        let old = try w.stored().layout.tabIDs
        try await w.update(first) { model in
            model.selectSlot(0)
            model.removeTab(at: 0)
        }
        let saved = try w.stored().layout.tabIDs
        #expect(saved == Array(old.dropFirst()))
        #expect(first.tree.allPanes[0].tabs.map(\.projectTab?.tabID) == [nil] + saved.map(Optional.some))
        w.forgetsMemory = forgetsMemory
        let (_, after) = try await w.reopen(closing: first)
        #expect(after == before.filter { $0.key != "A" })
        #expect(w.host.all.count == 3)
    }

    // MARK: - Terminals with only a position label

    @Test func positionOnlyTerminalAttachesAndIsTaggedWhenTheLayoutIsUnchanged() async throws {
        let w = try World(Self.threeTabs)
        defer { w.tearDown() }
        for (index, id) in ["a", "b", "c"].enumerated() { w.host.seed(id, project: w.f.project.id, slot: "0.\(index)", title: id.uppercased()) }
        let (session, attached) = try await w.open()
        #expect(attached == ["A": "a", "B": "b", "C": "c"])
        let ids = try w.stored().layout.tabIDs
        #expect(["a", "b", "c"].map { w.host.tabID(of: $0) } == ids.map(Optional.some))
        let updates = w.host.tagUpdates
        _ = try await w.reopen(closing: session)
        #expect(updates == 3 && w.host.tagUpdates == 3, "a terminal already tagged isn't tagged again")
    }

    @Test func positionOnlyTerminalIsNotAttachedAfterASave() async throws {
        let w = try World(Self.threeTabs)
        defer { w.tearDown() }
        w.host.seed("a", project: w.f.project.id, slot: "0.0", created: .distantPast)
        let (session, attached) = try await w.open()
        #expect(attached == ["A": "t1", "B": "t2", "C": "t3"])
        #expect(session.tree.allPanes[0].tabs.allSatisfy { $0.remoteBridge?.snapshot.slotResolution == .createdBesideEarlier(own: true) })
        #expect(w.host.tabID(of: "a") == nil)
    }

    @Test func positionCountsOnlyAfterTheSaveAndWithTheTabsOwnTitle() {
        let saved = Date(timeIntervalSince1970: 1_800_000_000)
        let later = saved.addingTimeInterval(61)
        let a = UUID(), b = UUID()
        func tabs(_ first: String?, _ second: String?, modifiedAt: Date? = saved) -> SavedProjectTabs {
            SavedProjectTabs(places: [.init(id: a, slot: "0.0", title: first), .init(id: b, slot: "0.1", title: second)], modifiedAt: modifiedAt)
        }
        let named = tabs("A", "B")
        #expect(named.owner(slot: "0.1", createdAt: later, description: "B") == b)
        #expect(named.owner(slot: "0.1", createdAt: saved.addingTimeInterval(60), description: "B") == nil, "the clocks may differ")
        #expect(named.owner(slot: "0.1", createdAt: nil, description: "B") == nil)
        #expect(tabs("A", "B", modifiedAt: nil).owner(slot: "0.1", createdAt: later, description: "B") == nil)
        #expect(named.owner(slot: nil, createdAt: later, description: "B") == nil)
        #expect(named.owner(slot: "0.1", createdAt: later, description: "A") == nil, "it was A's when it started")
        #expect(named.owner(slot: "0.1", createdAt: later, description: nil) == nil)
        #expect(tabs("A", nil).owner(slot: "0.1", createdAt: later, description: nil) == nil, "nothing says it is")
        #expect(tabs("B", "B").owner(slot: "0.1", createdAt: later, description: "B") == nil, "either may be meant")
    }

    @Test func thisMacsRecordWinsOnlyForItsOwnTerminals() {
        let a = UUID(), b = UUID()
        let tabs = SavedProjectTabs(places: [.init(id: a, slot: "0.0", title: "A"), .init(id: b, slot: "0.1", title: "B")], modifiedAt: .distantPast)
        func info(_ tab: UUID?) -> TerminalInfo {
            TerminalInfo(id: "t", title: "zsh", createdAt: .distantFuture, columns: 80, rows: 24, labels: [ProjectSlotRequest.slotLabel: "0.0"],
                         tags: tab.map { [BelfryTerminalTags.tab($0)] } ?? [], description: "A")
        }
        #expect(tabs.owner(of: info(b), isOwn: true, remembered: a) == a, "the tag couldn't be written")
        #expect(tabs.owner(of: info(b), isOwn: false, remembered: a) == b, "its Mac tagged it again")
        #expect(tabs.owner(of: info(nil), isOwn: false, remembered: b) == b)
        #expect(tabs.owner(of: info(UUID()), isOwn: false, remembered: nil) == nil, "a known id never falls back to the position")
        #expect(tabs.owner(of: info(UUID()), isOwn: true, remembered: nil) == nil)
    }

    /// An older version: open A, B and C, move C first and save without
    /// having shown C, then show it. Its terminal is newer than the save but
    /// has C's old position, which B holds now.
    @Test func tabFirstShownAfterAReorderIsNotTakenForTheTabInItsOldPlace() async throws {
        let w = try World(["C", "A", "B"].map { ProjectTab(title: $0, startupCommand: "make") }.asOnePane)
        defer { w.tearDown() }
        w.host.seed("c", project: w.f.project.id, slot: "0.2", title: "C")
        let (session, attached) = try await w.open()
        #expect(!attached.values.contains("c"))
        #expect(session.tree.allPanes[0].tabs.allSatisfy { $0.remoteBridge?.snapshot.slotResolution == .createdBesideEarlier(own: true) })
        #expect(w.host.tabID(of: "c") == nil)
    }

    @Test(arguments: [true, false]) func earlierTerminalHoldsTheStartupCommandAndShowsInTheStatusLine(own: Bool) async throws {
        let w = try World(nil, startupCommand: "make")
        defer { w.tearDown() }
        w.host.seed("old", project: w.f.project.id, slot: "0.0", creator: own ? StatefulRemoteHost.mac : StatefulRemoteHost.otherMac, created: .distantPast)
        let session = try w.f.open()
        w.f.store.armStartupCommands(of: w.f.project, in: session)
        _ = await w.attach(session)
        let tab = try #require(session.tree.allPanes.first?.tabs.first)
        let remote = try #require(tab.remote)
        let terminalID = tab.remoteBridge?.snapshot.terminalID
        let open = try #require(await w.channel.opens.next { $0.terminalID == terminalID })
        open.events(.frame(.replayEnd))
        await awaitTerminalStatePublish { remote.connection == .live(.controller) }
        #expect(remote.slotResolution == .createdBesideEarlier(own: own))
        #expect(!tab.terminalDelegate.hasPendingStartupCommandForTesting)
        #expect(remote.statusLine == (own
            ? "On gordon · you control · an earlier terminal is under Disconnected"
            : "On gordon · you control · an earlier terminal is still running"))
    }

    @Test func terminalTaggedForAnotherTabNeverMatchesByPosition() async throws {
        let w = try World(Self.threeTabs)
        defer { w.tearDown() }
        let ids = try w.stored().layout.tabIDs
        w.host.seed("x", project: w.f.project.id, slot: "0.0", tab: ids[1], title: "A")
        let (session, attached) = try await w.open()
        #expect(attached == ["A": "t1", "B": "x", "C": "t2"])
        let resolutions = session.tree.allPanes[0].tabs.map(\.remoteBridge?.snapshot.slotResolution)
        #expect(resolutions == [.created, .reconnected, .created], "it is B's, so nothing earlier may be A's")
    }

    /// Its Tab may have been removed, never saved, or given a new id by
    /// another Mac; the first two can't be told from the last.
    @Test(arguments: ["0.0", nil]) func terminalOfATabNotInTheLayoutIsNeitherAttachedNorIgnored(slot: String?) async throws {
        let w = try World(Self.threeTabs)
        defer { w.tearDown() }
        w.host.seed("x", project: w.f.project.id, slot: slot, tab: UUID(), title: "A")
        let (session, attached) = try await w.open()
        #expect(attached == ["A": "t1", "B": "t2", "C": "t3"])
        #expect(session.tree.allPanes[0].tabs.allSatisfy { $0.remoteBridge?.snapshot.slotResolution == .createdBesideEarlier(own: true) })
        w.host.exit("x")
        for id in ["t1", "t2", "t3"] { w.host.exit(id) }
        let (again, _) = try await w.reopen(closing: session)
        #expect(again.tree.allPanes[0].tabs.allSatisfy { $0.remoteBridge?.snapshot.slotResolution == .created }, "nothing runs any more")
    }

    /// A state from a newer server may still be running.
    @Test func terminalInAnUnknownStateHoldsItsTabsCommand() async throws {
        let w = try World(Self.threeTabs)
        defer { w.tearDown() }
        let (first, _) = try await w.open()
        w.host.setState(.unknown("paused"), of: "t0")
        let (second, attached) = try await w.reopen(closing: first)
        #expect(attached == ["A": "t3", "B": "t1", "C": "t2"])
        #expect(second.tree.allPanes[0].tabs[0].remoteBridge?.snapshot.slotResolution == .createdBesideEarlier(own: false))
    }

    /// The earlier terminal is open in a Tab here, so it isn't under
    /// Disconnected.
    @Test func earlierTerminalShownHereIsNotCalledDisconnected() async throws {
        let w = try World(Self.threeTabs)
        defer { w.tearDown() }
        let session = try w.f.open()
        let window = try w.f.window(of: session)
        window.selectedSessionID = session.id
        let pane = session.tree.allPanes[0]
        let extra = try #require(w.f.store.newTabFollowingHome(in: window, paneID: pane.id))
        extra.remoteBridge?.handleResize(RemoteTerminalBridgeTests.grid)
        await extra.remoteBridge?.pendingAttach?.value
        _ = await w.attach(session)
        #expect(pane.tabs[0].remoteBridge?.snapshot.slotResolution == .createdBesideEarlier(own: false))
    }

    // MARK: - Tags that can't be written

    @Test func failedTagWriteStillFindsTheTerminalOnThisMac() async throws {
        let w = try World(Self.threeTabs)
        defer { w.tearDown() }
        for (index, id) in ["a", "b", "c"].enumerated() { w.host.seed(id, project: w.f.project.id, slot: "0.\(index)", title: id.uppercased()) }
        w.host.failTagUpdates()
        let (first, before) = try await w.open()
        #expect(w.host.tagUpdates == 3)
        let pane = first.tree.allPanes[0]
        pane.tabs.insert(pane.tabs.remove(at: 2), at: 0)
        try await w.update(first)
        #expect(["a", "b", "c"].allSatisfy { w.host.tabID(of: $0) == nil })
        let (_, after) = try await w.reopen(closing: first)
        #expect(after == before)
        // The record outlives a relaunch.
        let relaunched = RemoteProjectTabMemory(defaults: w.f.defaults)
        #expect(relaunched.tabID(pin: "aa11", terminalID: "c") == (try w.stored().layout.tabIDs[0]))
    }

    @Test func serverWithoutTagsStillFindsTheTerminalOnThisMac() async throws {
        let w = try World(Self.threeTabs)
        defer { w.tearDown() }
        w.host.setCapabilities([])
        let (first, before) = try await w.open()
        w.f.store.closeTab(id: first.tree.allPanes[0].tabs[0].id)
        try await w.update(first)
        let (_, after) = try await w.reopen(closing: first)
        #expect(after == before.filter { $0.key != "A" })
        #expect(w.host.tagUpdates == 0)
    }

    @Test func memoryKeepsTheNewestAndIsPerServer() {
        let defaults = TestDefaults()
        defer { defaults.tearDown() }
        let memory = RemoteProjectTabMemory(defaults: defaults.defaults)
        let first = UUID(), other = UUID()
        memory.remember(first, pin: "p", terminalID: "t0")
        memory.remember(other, pin: "q", terminalID: "t0")
        for index in 1..<RemoteProjectTabMemory.limitPerServer { memory.remember(UUID(), pin: "p", terminalID: "t\(index)") }
        #expect(memory.tabID(pin: "p", terminalID: "t0") == first)
        memory.remember(UUID(), pin: "p", terminalID: "last")
        #expect(memory.tabID(pin: "p", terminalID: "t0") == nil)
        #expect(memory.tabID(pin: "p", terminalID: "t1") != nil)
        #expect(memory.tabID(pin: "q", terminalID: "t0") == other)
    }

    // MARK: - After an update, a relaunch, and from another Mac

    /// A Tab without an id looks like saved Tab A, whose own terminal is
    /// known and still runs: it isn't A.
    @Test func aTabThatOnlyLooksLikeASavedOneGetsANewID() async throws {
        let w = try World(Self.threeTabs)
        defer { w.tearDown() }
        let (session, _) = try await w.open()
        let ids = try w.stored().layout.tabIDs
        let window = try w.f.window(of: session), pane = session.tree.allPanes[0]
        w.f.store.closeTab(id: pane.tabs[0].id)
        let other = try #require(w.f.store.newTabFollowingHome(in: window, paneID: pane.id))
        other.titleOverride = "A"
        _ = await w.attach(session)
        for tab in pane.tabs { tab.projectTab = nil }
        // This Mac's record of the new Tab's terminal names no saved Tab.
        try await w.update(session)
        let saved = try w.stored().layout.panes[0].tabs
        #expect(saved.first { $0.title == "B" }?.stableID == ids[1] && saved.first { $0.title == "C" }?.stableID == ids[2])
        let new = try #require(saved.first { $0.title == "A" }?.stableID)
        #expect(!ids.contains(new))
        let (_, after) = try await w.reopen(closing: session)
        #expect(after == ["A": "t3", "B": "t1", "C": "t2"])
    }

    @Test func updateTagsOpenTabsRestoredWithoutIds() async throws {
        let w = try World(Self.threeTabs)
        defer { w.tearDown() }
        // Terminals an older version started before the last save: a guess by
        // position, but this Session shows which Tab each belongs to.
        for (index, id) in ["a", "b", "c"].enumerated() { w.host.seed(id, project: w.f.project.id, slot: "0.\(index)", created: .distantPast) }
        let session = try w.f.open()
        let pane = session.tree.allPanes[0]
        for (index, id) in ["a", "b", "c"].enumerated() {
            let old = pane.tabs[index]
            let tab = try #require(w.f.store.openRemoteTerminal(on: RemoteServerRef(pin: "aa11", name: "gordon"), id: id, inPaneID: pane.id, at: index))
            tab.titleOverride = old.titleOverride
            w.f.store.closeTab(id: old.id)
        }
        #expect(pane.tabs.allSatisfy { $0.projectTab == nil })
        pane.tabs.reverse()
        try await w.update(session)
        let ids = try w.stored().layout.tabIDs
        #expect(["c", "b", "a"].map { w.host.tabID(of: $0) } == ids.map(Optional.some))
        w.forgetsMemory = true
        let (_, after) = try await w.reopen(closing: session)
        #expect(after == ["A": "a", "B": "b", "C": "c"])
        #expect(w.host.all.count == 3)
    }

    @Test func aSaveDuringACreateRecordsTheTabOnceItsTerminalIsKnown() async throws {
        let w = try World(Self.threeTabs)
        defer { w.tearDown() }
        let session = try w.f.open()
        let tab = session.tree.allPanes[0].tabs[0]
        tab.projectTab = nil
        let draft = SaveSessionAsProject.draft(for: session, destination: .update(w.f.project.id), store: w.f.store)
        try w.projects.upsert(draft.makeProject())
        w.f.store.linkSession(try #require(draft.sessionSource), to: try w.stored(), isDark: true)
        let id = try w.stored().layout.tabIDs[0]
        #expect(tab.projectTab?.tabID == id)
        w.host.seed("late", project: w.f.project.id, slot: "0.0", tab: UUID())
        tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "late", connection: .connecting))
        #expect(w.f.store.remoteProjectTabMemory.tabID(pin: "aa11", terminalID: "late") == id)
        await w.f.store.remoteProjectRetagTask?.value
        #expect(w.host.tabID(of: "late") == id)
    }

    @Test func tabIDSurvivesTheLayoutSnapshot() async throws {
        let w = try World(Self.threeTabs)
        defer { w.tearDown() }
        let (session, _) = try await w.open()
        let refs = session.tree.allPanes[0].tabs.map(\.projectTab)
        #expect(refs.allSatisfy { $0 != nil })
        let captured = HostLayoutSnapshot.capture(windows: [try w.f.window(of: session)]) { _ in nil }
        let snapshot = try #require(HostLayoutSnapshot.decode(try captured.encoded()))
        let stored = try #require(snapshot.restorable.flatMap(\.sessions).first { $0.id == session.id })
        func restore(_ stored: HostLayoutSnapshot.Session) -> SessionRuntime? {
            HostLayoutRestorer.makeSession(
                stored, remote: .init(terminalsOpen: true) { tab, record, _ in
                    TabRuntime(id: tab.id, remote: RemoteTabSpec(
                        server: RemoteServerRef(pin: record.pin, name: "gordon"), request: .restore(terminalID: record.terminalID, savedRole: record.role),
                        channel: FakeRemoteChannel(), clock: TestClock()))
                }) { tab, _ in TabRuntime(id: tab.id, hostBridgeFactory: .disabled) }
        }
        let restored = try #require(restore(stored))
        #expect(restored.tree.allPanes[0].tabs.map(\.projectTab) == refs)
        restored.unlinkProject()
        #expect(restored.tree.allPanes[0].tabs.allSatisfy { $0.projectTab == nil })
        // A snapshot from before Tabs had ids restores without them.
        let old = String(decoding: try captured.encoded(), as: UTF8.self)
            .replacing(/"projectTab":\{[^}]*\},?/, with: "")
        #expect(!old.contains("projectTab"))
        let decoded = try #require(HostLayoutSnapshot.decode(Data(old.utf8)))
        let plain = try #require(decoded.restorable.flatMap(\.sessions).first { $0.id == session.id }.flatMap(restore))
        #expect(plain.tree.allPanes[0].tabs.map(\.id) == session.tree.allPanes[0].tabs.map(\.id))
        #expect(plain.tree.allPanes[0].tabs.allSatisfy { $0.projectTab == nil })
    }

    @Test func anotherMacsTaggedTerminalIsObservedAfterAReorder() async throws {
        let w = try World(Self.threeTabs)
        defer { w.tearDown() }
        let ids = try w.stored().layout.tabIDs
        // Started there when the Tabs sat in the opposite order.
        for (index, id) in ["c", "b", "a"].enumerated() {
            w.host.seed(id, project: w.f.project.id, slot: "0.\(index)", tab: ids[2 - index], creator: StatefulRemoteHost.otherMac, created: .distantPast)
        }
        let (session, attached) = try await w.open()
        #expect(attached == ["A": "a", "B": "b", "C": "c"])
        for (tab, id) in zip(session.tree.allPanes[0].tabs, ids) {
            let snapshot = try #require(tab.remoteBridge?.snapshot)
            #expect(snapshot.role == .observer && snapshot.slotResolution == .observing)
            #expect(snapshot.observedSlot?.tabID == id)
        }
        #expect(w.host.tagUpdates == 0, "only the Mac that started a terminal tags it")
    }

    @Test func tabTagIsHiddenFromPeople() {
        let tag = BelfryTerminalTags.tab(UUID())
        #expect(TerminalTags.isValid(tag) && tag.utf8.count == 46)
        let info = TerminalInfo(id: "t", title: "zsh", createdAt: .distantPast, columns: 80, rows: 24, tags: [tag, "project.web"])
        #expect(!RemoteTerminalListModel.identityLines(info).joined().contains("batty-tab."))
        #expect(RemoteTerminalListModel.identityLines(info).joined().contains("project.web"))
        let payload = AppStateStore.remoteTerminalPayload(
            info, server: RemoteServerRef(pin: "p", name: "gordon"), controlledHere: false, openTabID: nil, myKeyHash: nil, myClient: "batty")
        #expect(payload.tags == ["project.web"])
    }
}

private extension [ProjectTab] {
    var asOnePane: [ProjectPane] { [.terminal(tabs: self), ProjectPane(kind: .systemMetrics)] }
}

private extension AppStateStore {
    func openRemoteTerminal(on server: RemoteServerRef, id: String, inPaneID paneID: UUID, at index: Int) -> TabRuntime? {
        openRemoteTerminal(remoteTabSpecFactory(server, .attach(terminalID: id, role: .controller)), inPaneID: paneID, at: index)
    }
}
