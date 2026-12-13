// RemoteTerminalListModelTests.swift

@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// Answers by call kind and server pin.
nonisolated final class FakeTargetedGatewayCalls: GatewayCalling, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [GatewayCall] = []
    private var replies: [String: Result<GatewayReply, GatewayCallError>] = [:]

    var calls: [GatewayCall] { lock.withLock { recorded } }

    func answer(_ kind: String, pin: String, with result: Result<GatewayReply, GatewayCallError>) {
        lock.withLock { replies["\(kind) \(pin)"] = result }
    }

    func call(_ call: GatewayCall) async throws(GatewayCallError) -> GatewayReply {
        let result = lock.withLock {
            recorded.append(call)
            return replies["\(call.kind) \(call.target?.pin ?? "")"] ?? .success(.done)
        }
        return try result.get()
    }
}

@MainActor
struct RemoteTerminalListModelTests {
    static let me = "cc33"
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let gordon = RemoteServerRef(pin: "aa11", name: "gordon")
    static let joe = RemoteServerRef(pin: "bb22", name: "joe")

    private final class Recorder {
        var opened: [(RemoteServerRef, RemoteTerminalRequest)] = []
        var split: [(RemoteServerRef, RemoteTerminalRequest)] = []
        var shown: [UUID] = []
        var endedTabs: [UUID] = []
        var endedListed: [String] = []
        var endResult: Result<Void, GatewayCallError>? = .success(())
        var forgotListed: [String] = []
        var offers = RemoteTabOffers.none
    }

    private func model(_ f: RemoteRegistryFixture, recorder: Recorder = Recorder()) -> RemoteTerminalListModel {
        RemoteTerminalListModel(registry: f.registry(), hooks: .init(
            open: { server, request in recorder.opened.append((server, request)); return true },
            openInSplit: { server, request in recorder.split.append((server, request)); return true },
            showTab: { recorder.shown.append($0) },
            tabOffers: { _ in recorder.offers },
            control: { _, _ in },
            disconnect: { _ in },
            endTab: { recorder.endedTabs.append($0) },
            endListed: { terminal, _, _ in
                recorder.endedListed.append(terminal.id)
                let result = recorder.endResult
                return Task { result }
            },
            forgetTab: { _ in .success(()) },
            forgetListed: { _, id in recorder.forgotListed.append(id); return .success(()) }
        ), now: { Self.now })
    }

    static func terminal(_ id: String, creator: TerminalCreator? = .device(name: "Batty", keyHash: me), client: String? = "batty", state: TerminalState = .running,
                         created: TimeInterval = -600, lastOutput: TimeInterval? = nil, controller: String? = nil, observers: Int = 0,
                         labels: [String: String] = [:]) -> TerminalInfo {
        TerminalInfo(id: id, title: "zsh", workingDirectory: "/src", command: "make", createdAt: now.addingTimeInterval(created),
                     lastOutputAt: lastOutput.map { now.addingTimeInterval($0) }, columns: 120, rows: 40, controller: controller,
                     observerCount: observers, state: state, creator: creator, client: client, labels: labels)
    }

    private func loaded(_ f: RemoteRegistryFixture, _ model: RemoteTerminalListModel, _ list: [TerminalInfo], showAll: Bool = false) async -> [RemoteTerminalListModel.Row] {
        f.device()
        f.terminals(list)
        await model.registry.refresh(pins: f.servers.map(\.pin))
        return model.sections(showAll: showAll).flatMap { $0.groups.flatMap(\.rows) }
    }

    @Test func rowsComeFromTheRegistryGrouped() async {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        let model = model(f)
        let rows = await loaded(f, model, [Self.terminal("t1"), Self.terminal("o", creator: .device(name: "Joe", keyHash: "dd44"))])
        #expect(rows.map(\.terminalID) == ["t1"])
        #expect(rows.first?.group == .running)
        #expect(model.sections(showAll: false).first?.hiddenCount == 1)
        let all = model.sections(showAll: true).flatMap { $0.groups.flatMap(\.rows) }
        #expect(all.map(\.terminalID).sorted() == ["o", "t1"])
    }

    @Test func rowsSortRunningBeforeExitedNewestFirst() {
        let sorted = RemoteTerminalListModel.sorted([
            Self.terminal("old", created: -900),
            Self.terminal("ended", state: .exited(code: 0), created: -10),
            Self.terminal("new", created: -900, lastOutput: -5),
        ])
        #expect(sorted.map(\.id) == ["new", "old", "ended"])
    }

    @Test func rowNamePrefersTheNameLabel() {
        let row = RemoteTerminalListModel.row(Self.terminal("t", labels: ["batty.name": "build"]), server: Self.gordon,
                                              access: RemoteServerAccess(server: nil, device: nil), open: [], now: Self.now)
        #expect(row.name == "build")
        #expect(row.detail == "/src · make")
    }

    @Test func rowNameStripsControlsFromTheNameLabel() {
        let access = RemoteServerAccess(server: nil, device: nil)
        let row = RemoteTerminalListModel.row(Self.terminal("t", labels: ["batty.name": "a\u{202E}bc"]), server: Self.gordon,
                                              access: access, open: [], now: Self.now)
        #expect(row.name == "abc")
        let blank = RemoteTerminalListModel.row(Self.terminal("t", labels: ["batty.name": "   "]), server: Self.gordon,
                                                access: access, open: [], now: Self.now)
        #expect(blank.name == "zsh")
    }

    @Test func rowStatusPhrases() {
        let mine = OpenRemoteTab(pin: "aa11", terminalID: "t", tabID: UUID(), isController: true)
        #expect(RemoteTerminalListModel.statusPhrase(Self.terminal("t"), openTab: mine, now: Self.now).hasPrefix("You control · "))
        #expect(RemoteTerminalListModel.statusPhrase(Self.terminal("t", controller: "Joe's Mac"), openTab: nil, now: Self.now).hasPrefix("Controlled from Joe's Mac · Not open here · "))
        let none = RemoteTerminalListModel.statusPhrase(Self.terminal("t", observers: 2), openTab: nil, now: Self.now)
        #expect(none.hasPrefix("No one in control · Not open here · 2 observers · started "))
        #expect(none.hasSuffix(" · 120×40"))
        #expect(RemoteTerminalListModel.statusPhrase(Self.terminal("t", state: .exited(code: 3)), openTab: nil, now: Self.now) == "Ended (exit 3)")
    }

    @Test func staleRowSaysChecking() {
        let row = RemoteTerminalListModel.row(Self.terminal("t"), server: Self.gordon, access: access(["controlOwn"]), open: [], isStale: true, now: Self.now)
        #expect(row.status == "checking\u{2026}")
        #expect(row.isStale)
    }

    private func access(_ permissions: [String]) -> RemoteServerAccess {
        RemoteServerAccess(server: nil, device: DeviceInfo(deviceName: "Batty", keyHash: Self.me, permissions: permissions), clientName: "batty")
    }

    @Test func openHereRowMenuUsesTabOffers() {
        let offers = RemoteTabOffers(control: .observeOnly, disconnect: true, end: true)
        let actions = RemoteTerminalListModel.actions(Self.terminal("t"), access: access(["controlOwn"]), tabOffers: offers)
        #expect(actions == [.showTab, .observeOnly, .disconnect, .endRemoteTerminal])
        #expect(RemoteTerminalListModel.actions(Self.terminal("t"), access: access(["controlOwn"]), tabOffers: RemoteTabOffers.none) == [.showTab])
    }

    @Test func notOpenOwnRowOffersControlObserveSplitEnd() {
        let actions = RemoteTerminalListModel.actions(Self.terminal("t"), access: access(["controlOwn"]), tabOffers: nil)
        #expect(actions == [.control, .observe, .openInSplit, .endRemoteTerminal])
    }

    @Test func ownKeyOtherClientRowOffersObserveNotControl() {
        let agora = Self.terminal("t", client: "agora")
        let actions = RemoteTerminalListModel.actions(agora, access: access(["controlOwn"]), tabOffers: nil)
        #expect(!actions.contains(.control))
        #expect(actions.contains(.observe))
        #expect(actions.contains(.openInSplit))
    }

    @Test func ownKeyOtherClientOpensInSplitAsObserver() async throws {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        let recorder = Recorder()
        let model = model(f, recorder: recorder)
        let row = try #require(await loaded(f, model, [Self.terminal("t1", client: "agora")], showAll: true).first)
        #expect(await model.perform(.openInSplit, row: row, server: Self.gordon))
        #expect(recorder.split.first?.1 == .attach(terminalID: "t1", role: .observer))
    }

    @Test func endedRowPrimaryIsShowOutput() {
        let ended = RemoteTerminalListModel.row(Self.terminal("t", state: .exited(code: 0)), server: Self.gordon, access: access(["controlOwn"]), open: [], now: Self.now)
        #expect(ended.actions == [.observe, .forget])
        #expect(ended.title(for: .observe) == "Show Output")
    }

    @Test func othersTerminalOffersObserveOnly() {
        let other = Self.terminal("t", creator: .device(name: "Joe", keyHash: "dd44"))
        #expect(RemoteTerminalListModel.actions(other, access: access(["controlOwn", "observeOthers"]), tabOffers: nil) == [.observe, .openInSplit])
        #expect(RemoteTerminalListModel.actions(other, access: access(["controlOwn"]), tabOffers: nil).isEmpty)
    }

    @Test func localCreatorNeedsObserveLocal() {
        let local = Self.terminal("t", creator: .local(client: "kolo"))
        #expect(RemoteTerminalListModel.actions(local, access: access(["controlOwn"]), tabOffers: nil).isEmpty)
        #expect(RemoteTerminalListModel.actions(local, access: access(["observeLocal"]), tabOffers: nil) == [.observe, .openInSplit])
    }

    @Test func noDeviceInfoHidesActionsButListsRows() async {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        let model = model(f)
        f.terminals([Self.terminal("t1")])
        await model.registry.refresh(pins: ["aa11"])
        let rows = model.sections(showAll: true).flatMap { $0.groups.flatMap(\.rows) }
        #expect(rows.map(\.terminalID) == ["t1"])
        #expect(rows.first?.actions.isEmpty == true)
    }

    @Test func endActionTitleAsksOnlyWhenOthersAreAttached() {
        let alone = RemoteTerminalListModel.row(Self.terminal("t"), server: Self.gordon, access: access(["controlOwn"]), open: [], now: Self.now)
        #expect(alone.title(for: .endRemoteTerminal) == "End Remote Terminal")
        let watched = RemoteTerminalListModel.row(Self.terminal("t", observers: 1), server: Self.gordon, access: access(["controlOwn"]), open: [], now: Self.now)
        #expect(watched.title(for: .endRemoteTerminal) == "End Remote Terminal\u{2026}")
    }

    @Test func controlAttachesAsControllerAndCloses() async throws {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        let recorder = Recorder()
        let model = model(f, recorder: recorder)
        let row = try #require(await loaded(f, model, [Self.terminal("t1")]).first)
        #expect(await model.perform(.control, row: row, server: Self.gordon))
        #expect(recorder.opened.first?.1 == .attach(terminalID: "t1", role: .controller))
    }

    @Test func observeAttachesAsObserver() async throws {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        let recorder = Recorder()
        let model = model(f, recorder: recorder)
        let row = try #require(await loaded(f, model, [Self.terminal("t1")]).first)
        #expect(await model.perform(.observe, row: row, server: Self.gordon))
        #expect(recorder.opened.first?.1 == .attach(terminalID: "t1", role: .observer))
    }

    @Test func openInSplitAttachesInASplit() async throws {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        let recorder = Recorder()
        let model = model(f, recorder: recorder)
        let row = try #require(await loaded(f, model, [Self.terminal("t1")]).first)
        #expect(await model.perform(.openInSplit, row: row, server: Self.gordon))
        #expect(recorder.split.first?.1 == .attach(terminalID: "t1", role: .controller))
    }

    @Test func endWithTabCallsRequestEndRemoteTerminal() async throws {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        let recorder = Recorder()
        recorder.offers = RemoteTabOffers(end: true)
        let tabID = UUID()
        f.openTabs = [OpenRemoteTab(pin: "aa11", terminalID: "t1", tabID: tabID, isController: true)]
        let model = model(f, recorder: recorder)
        let row = try #require(await loaded(f, model, [Self.terminal("t1")]).first)
        #expect(!(await model.perform(.endRemoteTerminal, row: row, server: Self.gordon)))
        #expect(recorder.endedTabs == [tabID])
        #expect(recorder.endedListed.isEmpty)
        #expect(!f.calls.calls.contains { $0.kind == "terminate" })
    }

    @Test func endWithoutTabGoesThroughTheListedRule() async throws {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        let recorder = Recorder()
        let model = model(f, recorder: recorder)
        let row = try #require(await loaded(f, model, [Self.terminal("t1")]).first)
        await model.perform(.endRemoteTerminal, row: row, server: Self.gordon)
        #expect(recorder.endedListed == ["t1"])
        #expect(!f.calls.calls.contains { $0.kind == "terminate" }, "never terminates directly")
    }

    @Test func endFailureShowsMappedMessage() async throws {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        let recorder = Recorder()
        recorder.endResult = .failure(.noAddress(pin: "x"))
        let model = model(f, recorder: recorder)
        let row = try #require(await loaded(f, model, [Self.terminal("t1")]).first)
        await model.perform(.endRemoteTerminal, row: row, server: Self.gordon)
        #expect(model.actionErrors["aa11"] == RemoteTerminalError(.noAddress(pin: "x"), operation: .terminate, serverName: "gordon").message)
    }

    @Test func forgetWithoutTabForgetsAndClearsUnseen() async throws {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        let recorder = Recorder()
        let model = model(f, recorder: recorder)
        _ = await loaded(f, model, [Self.terminal("t1")])
        let row = try #require(await loaded(f, model, [Self.terminal("t1", state: .exited(code: 0))]).first)
        #expect(model.registry.own["aa11"]?.first?.endedUnseen == true)
        await model.perform(.forget, row: row, server: Self.gordon)
        #expect(recorder.forgotListed == ["t1"])
        #expect(model.registry.own["aa11"]?.first?.endedUnseen == false)
        await awaitTaskBounded(model.registry.eventTask)
    }

    private func lostRow(_ f: RemoteRegistryFixture, _ model: RemoteTerminalListModel) async -> RemoteTerminalListModel.Row? {
        f.capabilities = ["aa11": [ServerCapability.terminalStatus]]
        _ = await loaded(f, model, [Self.terminal("t1"), Self.terminal("t2")])
        f.statuses([RemoteRegistryFixture.lost("t1", endedAt: Self.now)])
        return await loaded(f, model, [Self.terminal("t2")]).first { $0.terminalID == "t1" }
    }

    @Test func lostRowSaysServerRestartedAndOffersOnlyForget() async throws {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        let model = model(f)
        let row = try #require(await lostRow(f, model))
        #expect(row.status == RemoteTerminalListModel.lostPhrase(serverName: "gordon"))
        #expect(row.status == "Stopped when gordon restarted")
        #expect(row.actions == [.forget])
        #expect(row.group == .ended)
        #expect(row.isLost)
    }

    @Test func forgettingLostRowDoesNotCallServer() async throws {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        let recorder = Recorder()
        let model = model(f, recorder: recorder)
        let row = try #require(await lostRow(f, model))
        await model.perform(.forget, row: row, server: Self.gordon)
        #expect(recorder.forgotListed.isEmpty)
        #expect(model.registry.own["aa11"]?.map(\.id) == ["t2"])
        #expect(!f.calls.calls.contains { $0.kind == "forget" })
        await awaitTaskBounded(model.registry.eventTask)
    }

    @Test func refreshNotesAccessInTheDirectory() async {
        let f = RemoteRegistryFixture()
        defer { f.tearDown() }
        f.device(["observeOthers"])
        let registry = f.registry()
        await registry.refresh(pins: ["aa11"])
        #expect(f.access == ["aa11"])
    }
}
