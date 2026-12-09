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

    let calls = FakeTargetedGatewayCalls()

    private final class Recorder {
        var opened: [(RemoteServerRef, RemoteTerminalRequest)] = []
        var shown: [UUID] = []
        var closed: [UUID] = []
        var openTabs: [OpenRemoteTab] = []
    }

    private func model(servers: [RemoteServerRef] = [gordon], recorder: Recorder = Recorder(), directory: RemoteServerDirectory? = nil) -> RemoteTerminalListModel {
        RemoteTerminalListModel(
            servers: servers,
            calls: calls,
            openTabs: { recorder.openTabs },
            open: { server, request in recorder.opened.append((server, request)); return true },
            showTab: { recorder.shown.append($0) },
            closeOpenTab: { recorder.closed.append($0); return .success(()) },
            directory: directory,
            now: { Self.now }
        )
    }

    private func device(_ permissions: [String], pin: String = "aa11") {
        calls.answer("device", pin: pin, with: .success(.device(DeviceInfo(deviceName: "Batty", keyHash: Self.me, permissions: permissions))))
    }

    private func terminals(_ list: [TerminalInfo], pin: String = "aa11") {
        calls.answer("terminals", pin: pin, with: .success(.terminals(list)))
    }

    static func terminal(_ id: String, creator: TerminalCreator? = .device(name: "Batty", keyHash: me), state: TerminalState = .running,
                         created: TimeInterval = -600, lastOutput: TimeInterval? = nil, controller: String? = nil, observers: Int = 0,
                         labels: [String: String] = [:]) -> TerminalInfo {
        TerminalInfo(id: id, title: "zsh", workingDirectory: "/src", command: "make", createdAt: now.addingTimeInterval(created),
                     lastOutputAt: lastOutput.map { now.addingTimeInterval($0) }, columns: 120, rows: 40, controller: controller,
                     observerCount: observers, state: state, creator: creator, labels: labels)
    }

    private func rows(_ model: RemoteTerminalListModel, _ index: Int = 0) -> [RemoteTerminalListModel.Row] {
        if case .loaded(let rows) = model.sections[index].state { return rows }
        return []
    }

    @Test func loadsEachServersTerminalsAndDevice() async {
        terminals([Self.terminal("t1")])
        device(["controlOwn"])
        let model = model()
        await model.load()
        #expect(rows(model).map(\.terminalID) == ["t1"])
        let kinds = Set(calls.calls.map(\.kind))
        #expect(kinds == ["terminals", "device"])
    }

    @Test func oneServerFailingKeepsTheOthers() async {
        terminals([Self.terminal("t1")])
        calls.answer("terminals", pin: "bb22", with: .failure(.noAddress(pin: "x")))
        let model = model(servers: [Self.gordon, Self.joe])
        await model.load()
        #expect(rows(model, 0).count == 1)
        guard case .failed(let message) = model.sections[1].state else {
            Issue.record("joe should have failed")
            return
        }
        #expect(message == RemoteTerminalError(.noAddress(pin: "x"), operation: .list, serverName: "joe").message)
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

    @Test func rowStatusPhrases() {
        let mine = OpenRemoteTab(pin: "aa11", terminalID: "t", tabID: UUID(), isController: true)
        #expect(RemoteTerminalListModel.statusPhrase(Self.terminal("t"), openTab: mine, now: Self.now).hasPrefix("You control · "))
        #expect(RemoteTerminalListModel.statusPhrase(Self.terminal("t", controller: "Joe's Mac"), openTab: nil, now: Self.now).hasPrefix("Controlled from Joe's Mac · "))
        let none = RemoteTerminalListModel.statusPhrase(Self.terminal("t", observers: 2), openTab: nil, now: Self.now)
        #expect(none.hasPrefix("No one in control · 2 observers · started "))
        #expect(none.hasSuffix(" · 120×40"))
        #expect(RemoteTerminalListModel.statusPhrase(Self.terminal("t", state: .exited(code: 3)), openTab: nil, now: Self.now) == "Ended (exit 3)")
    }

    private func access(_ permissions: [String]) -> RemoteServerAccess {
        RemoteServerAccess(server: nil, device: DeviceInfo(deviceName: "Batty", keyHash: Self.me, permissions: permissions))
    }

    @Test func openHereRowShowsTab() {
        let actions = RemoteTerminalListModel.actions(Self.terminal("t"), access: access(["controlOwn"]), openHere: true)
        #expect(actions == [.showTab, .endRemoteTerminal])
    }

    @Test func ownRunningRowOffersControlFirst() {
        let actions = RemoteTerminalListModel.actions(Self.terminal("t"), access: access(["controlOwn"]), openHere: false)
        #expect(actions == [.control, .observe, .endRemoteTerminal])
    }

    @Test func othersTerminalOffersObserveOnly() {
        let other = Self.terminal("t", creator: .device(name: "Joe", keyHash: "dd44"))
        #expect(RemoteTerminalListModel.actions(other, access: access(["controlOwn", "observeOthers"]), openHere: false) == [.observe])
        #expect(RemoteTerminalListModel.actions(other, access: access(["controlOwn"]), openHere: false).isEmpty)
    }

    @Test func localCreatorNeedsObserveLocal() {
        let local = Self.terminal("t", creator: .local(client: "kolo"))
        #expect(RemoteTerminalListModel.actions(local, access: access(["controlOwn"]), openHere: false).isEmpty)
        #expect(RemoteTerminalListModel.actions(local, access: access(["observeLocal"]), openHere: false) == [.observe])
    }

    @Test func noDeviceInfoHidesActionsButListsRows() async {
        terminals([Self.terminal("t1")])
        let model = model()
        await model.load()
        #expect(rows(model).map(\.terminalID) == ["t1"])
        #expect(rows(model).first?.actions.isEmpty == true)
    }

    @Test func forgetOnlyForEnded() {
        #expect(!RemoteTerminalListModel.actions(Self.terminal("t"), access: access(["controlOwn"]), openHere: false).contains(.forget))
        #expect(RemoteTerminalListModel.actions(Self.terminal("t", state: .exited(code: 0)), access: access(["controlOwn"]), openHere: false) == [.observe, .forget])
    }

    private func loadedRow(_ model: RemoteTerminalListModel) async -> RemoteTerminalListModel.Row? {
        await model.load()
        return rows(model).first
    }

    @Test func endActionTitleSaysEndRemoteTerminal() async {
        terminals([Self.terminal("t1")])
        guard let row = await loadedRow(model()) else { Issue.record("no row"); return }
        #expect(row.title(for: .endRemoteTerminal) == "End Remote Terminal\u{2026}")
    }

    @Test func controlAttachesAsController() async {
        terminals([Self.terminal("t1")])
        device(["controlOwn"])
        let recorder = Recorder()
        let model = model(recorder: recorder)
        guard let row = await loadedRow(model) else { Issue.record("no row"); return }
        #expect(await model.perform(.control, row: row, server: Self.gordon))
        #expect(recorder.opened.first?.1 == .attach(terminalID: "t1", role: .controller))
    }

    @Test func observeAttachesAsObserver() async {
        terminals([Self.terminal("t1")])
        let recorder = Recorder()
        let model = model(recorder: recorder)
        guard let row = await loadedRow(model) else { Issue.record("no row"); return }
        #expect(await model.perform(.observe, row: row, server: Self.gordon))
        #expect(recorder.opened.first?.1 == .attach(terminalID: "t1", role: .observer))
    }

    @Test func endRemoteTerminalOfOpenTabUsesTheTab() async {
        terminals([Self.terminal("t1")])
        let recorder = Recorder()
        let tabID = UUID()
        recorder.openTabs = [OpenRemoteTab(pin: "aa11", terminalID: "t1", tabID: tabID, isController: true)]
        let model = model(recorder: recorder)
        guard let row = await loadedRow(model) else { Issue.record("no row"); return }
        #expect(!(await model.perform(.endRemoteTerminal, row: row, server: Self.gordon)))
        #expect(recorder.closed == [tabID])
        #expect(!calls.calls.contains { $0.kind == "terminate" })
    }

    @Test func endRemoteTerminalWithoutTabTerminatesAndReloads() async {
        terminals([Self.terminal("t1")])
        let model = model()
        guard let row = await loadedRow(model) else { Issue.record("no row"); return }
        let before = calls.calls.filter { $0.kind == "terminals" }.count
        await model.perform(.endRemoteTerminal, row: row, server: Self.gordon)
        #expect(calls.calls.contains(.terminate(GatewayServerTarget(pin: "aa11"), id: "t1")))
        #expect(calls.calls.filter { $0.kind == "terminals" }.count == before + 1)
    }

    @Test func forgetNotFoundCountsAsDone() async {
        terminals([Self.terminal("t1", state: .exited(code: 0))])
        calls.answer("forget", pin: "aa11", with: .failure(.belfry(.http(status: 404, message: "not found"))))
        let model = model()
        guard let row = await loadedRow(model) else { Issue.record("no row"); return }
        await model.perform(.forget, row: row, server: Self.gordon)
        #expect(model.sections[0].actionError == nil)
    }

    @Test func actionErrorShowsMappedMessage() async {
        terminals([Self.terminal("t1")])
        calls.answer("terminate", pin: "aa11", with: .failure(.noAddress(pin: "x")))
        let model = model()
        guard let row = await loadedRow(model) else { Issue.record("no row"); return }
        await model.perform(.endRemoteTerminal, row: row, server: Self.gordon)
        #expect(model.sections[0].actionError == RemoteTerminalError(.noAddress(pin: "x"), operation: .terminate, serverName: "gordon").message)
    }

    @Test func loadNotesAccessInTheDirectory() async {
        terminals([])
        device(["observeOthers"])
        let directory = RemoteServerDirectory(calls: calls, awaitConnected: { .disabled }, gateOn: { true }, localHostName: "x")
        let model = model(directory: directory)
        await model.load()
        #expect(directory.createDenied == ["aa11"])
    }
}
