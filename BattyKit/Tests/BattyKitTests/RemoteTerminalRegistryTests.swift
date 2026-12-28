// RemoteTerminalRegistryTests.swift

import AppKit
@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import Observation
import Testing

@MainActor
final class RemoteRegistryFixture {
    static let me = "cc33"
    static let gordon = RemoteServerRef(pin: "aa11", name: "gordon")
    static let joe = RemoteServerRef(pin: "bb22", name: "joe")

    let testDefaults: TestDefaults
    let calls = FakeTargetedGatewayCalls()
    let clock = TestClock()
    let wake = NotificationCenter()
    var gate = true
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    var servers: [RemoteServerRef]
    var openTabs: [OpenRemoteTab] = []
    var waitingPins: Set<String> = []
    var access: [String] = []
    var capabilities: [String: [String]] = [:]
    /// Terminals `isAccountedFor` names.
    var accounted: Set<String> = []
    /// Asked in place of `calls`.
    var heldCalls: (any GatewayCalling)?
    /// Pushes lists where a server's `capabilities` say so.
    var data: FakeRemoteData?

    init(servers: [RemoteServerRef] = [gordon], defaults: TestDefaults = TestDefaults()) {
        self.servers = servers
        testDefaults = defaults
    }

    var defaults: UserDefaults { testDefaults.defaults }

    func registry() -> RemoteTerminalRegistry {
        RemoteTerminalRegistry(
            calls: { [unowned self] in heldCalls ?? calls },
            clock: clock,
            defaults: defaults,
            gateOpen: { [unowned self] in gate },
            servers: { [unowned self] in servers },
            openTabs: { [unowned self] in openTabs },
            waitingPins: { [unowned self] in waitingPins },
            noteAccess: { [unowned self] pin, _ in access.append(pin) },
            capabilities: { [unowned self] pin in capabilities[pin] },
            isAccountedFor: { [unowned self] _, terminal in accounted.contains(terminal.id) },
            now: { [unowned self] in now },
            uptime: { [clock] in clock.now.timeIntervalSince1970 },
            wakeCenter: wake,
            clientName: "batty",
            data: data,
            noteInfo: { [unowned self] pin, info in capabilities[pin] = info.capabilities }
        )
    }

    func device(_ permissions: [String] = ["controlOwn"], pin: String = "aa11") {
        calls.answer("device", pin: pin, with: .success(.device(DeviceInfo(deviceName: "Batty", keyHash: Self.me, permissions: permissions))))
    }

    func terminals(_ list: [TerminalInfo], pin: String = "aa11") {
        calls.answer("terminals", pin: pin, with: .success(.terminals(list)))
    }

    func terminalCalls(pin: String? = nil) -> Int {
        calls.calls.filter { $0.kind == "terminals" && (pin == nil || $0.target?.pin == pin) }.count
    }

    static func terminal(_ id: String, mine: Bool = true, client: String? = "batty", state: TerminalState = .running, labels: [String: String] = [:],
                         controller: String? = nil, parent: String? = nil) -> TerminalInfo {
        TerminalInfo(id: id, title: "zsh", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24, controller: controller, state: state,
                     creator: mine ? .device(name: "Batty", keyHash: me) : .device(name: "Joe", keyHash: "dd44"), client: client, labels: labels, parent: parent)
    }

    func statuses(_ list: [TerminalRecordStatus], pin: String = "aa11") {
        calls.answer("terminalStatuses", pin: pin, with: .success(.terminalStatuses(list)))
    }

    func statusCalls() -> [GatewayCall] {
        calls.calls.filter { $0.kind == "terminalStatuses" }
    }

    static func lost(_ id: String, endedAt: Date) -> TerminalRecordStatus {
        TerminalRecordStatus(id: id, state: .lost, record: TerminalRecord(id: id, title: "zsh", createdAt: Date(timeIntervalSince1970: 0), state: .lost, endedAt: endedAt))
    }

    func tearDown() { testDefaults.tearDown() }
}

@MainActor
struct RemoteTerminalRegistryTests {
    private typealias F = RemoteRegistryFixture

    @Test func launchRefreshesEveryPairedServerOnce() async {
        let f = F(servers: [F.gordon, F.joe])
        defer { f.tearDown() }
        let registry = f.registry()
        registry.start()
        await awaitTaskBounded(registry.launchTask)
        #expect(f.terminalCalls(pin: "aa11") == 1)
        #expect(f.terminalCalls(pin: "bb22") == 1)
        registry.stop()
    }

    @Test func savedOwnTerminalsShowCheckingBeforeReply() async {
        let f = F()
        defer { f.tearDown() }
        let first = f.registry()
        f.device()
        f.terminals([F.terminal("t1")])
        await first.refresh(pins: ["aa11"])
        #expect(first.own["aa11"]?.map(\.id) == ["t1"])

        let next = f.registry()
        #expect(next.listed().isEmpty, "not loaded before start")
        f.gate = false
        next.start()
        #expect(f.terminalCalls() == 1, "gate closed: start asks nothing")
        f.gate = true
        f.calls.answer("terminals", pin: "aa11", with: .failure(.noAddress(pin: "aa11")))
        next.start()
        let listed = next.listed()
        #expect(listed.map(\.terminal.id) == ["t1"])
        #expect(listed.first?.isStale == true)
        #expect(listed.first?.group == .startedHere)
        #expect(next.summary().active == 1)
        await awaitTaskBounded(next.launchTask)
        next.stop()
    }

    @Test func ownIDsRoundTripThroughDeviceState() async {
        let f = F()
        defer { f.tearDown() }
        f.device()
        f.terminals([F.terminal("t1"), F.terminal("t2"), F.terminal("o", mine: false)])
        let first = f.registry()
        await first.refresh(pins: ["aa11"])
        f.terminals([F.terminal("t1"), F.terminal("t2", state: .exited(code: 2)), F.terminal("o", mine: false)])
        await first.refresh(pins: ["aa11"])
        let saved = first.own
        #expect(saved["aa11"]?.map(\.id) == ["t1", "t2"])
        #expect(saved["aa11"]?.last?.endedUnseen == true)
        f.terminals([])
        f.calls.answer("terminals", pin: "aa11", with: .failure(.noAddress(pin: "aa11")))
        let second = f.registry()
        await second.refresh(pins: ["aa11"])
        #expect(second.own == saved)
    }

    @Test func savedOwnTerminalNameStripsControls() async {
        let f = F()
        defer { f.tearDown() }
        f.device()
        f.terminals([F.terminal("t1", labels: [RemoteAgentLabels.nameKey: "a\u{202E}bc"])])
        let registry = f.registry()
        await registry.refresh(pins: ["aa11"])
        #expect(registry.own["aa11"]?.first?.name == "abc")
    }

    @Test func nameStripsControlsTrimsAndFallsBackToTitle() {
        func name(_ label: String?) -> String {
            RemoteTerminalRegistry.name(of: F.terminal("t", labels: label.map { [RemoteAgentLabels.nameKey: $0] } ?? [:]))
        }
        #expect(name("a\u{202E}bc") == "abc")
        #expect(name("  build\u{1B} ") == "build")
        #expect(name("   ") == "zsh")
        #expect(name("\u{202E}") == "zsh")
        #expect(name(nil) == "zsh")
        #expect(name("a\u{200B}b") == "a\u{200B}b")
    }

    @Test func nameOrdersAgentNameThenDescriptionThenTitle() {
        var terminal = F.terminal("t", labels: [RemoteAgentLabels.nameKey: "build"])
        terminal.description = "deploy"
        #expect(RemoteTerminalRegistry.name(of: terminal) == "build")
        terminal.labels = [:]
        #expect(RemoteTerminalRegistry.name(of: terminal) == "deploy")
        terminal.description = " de\u{202E}ploy\u{7} "
        #expect(RemoteTerminalRegistry.name(of: terminal) == "deploy")
        terminal.description = "   "
        #expect(RemoteTerminalRegistry.name(of: terminal) == "zsh")
    }

    @Test func placeholderRowKeepsDescription() async {
        let f = F()
        defer { f.tearDown() }
        let first = f.registry()
        var described = F.terminal("t1")
        described.description = "deploy"
        f.device()
        f.terminals([described])
        await first.refresh(pins: ["aa11"])
        #expect(first.own["aa11"]?.first?.name == "deploy")

        let next = f.registry()
        f.calls.answer("terminals", pin: "aa11", with: .failure(.noAddress(pin: "aa11")))
        next.start()
        let listed = next.listed()
        #expect(listed.first?.isStale == true)
        #expect(listed.first.map { RemoteTerminalRegistry.name(of: $0.terminal) } == "deploy")
        await awaitTaskBounded(next.launchTask)
        next.stop()
    }

    @Test func ownKeyOtherClientIsNotStartedHere() async {
        let f = F()
        defer { f.tearDown() }
        f.device()
        f.terminals([F.terminal("t1"), F.terminal("a1", client: "agora")])
        let registry = f.registry()
        await registry.refresh(pins: ["aa11"])
        #expect(registry.own["aa11"]?.map(\.id) == ["t1"])
        let groups = Dictionary(uniqueKeysWithValues: registry.listed().map { ($0.terminal.id, $0.group) })
        #expect(groups["t1"] == .startedHere)
        #expect(groups["a1"] != .startedHere)
        #expect(groups["a1"] != nil)
    }

    @Test func ownKeyNilClientStaysStartedHere() async {
        let f = F()
        defer { f.tearDown() }
        f.device()
        f.terminals([F.terminal("t1", client: nil)])
        let registry = f.registry()
        await registry.refresh(pins: ["aa11"])
        #expect(registry.own["aa11"]?.map(\.id) == ["t1"])
        #expect(registry.listed().first?.group == .startedHere)
    }

    @Test func decodesOwnRecordWithoutLastPaneID() {
        let f = F()
        defer { f.tearDown() }
        let old = #"{"aa11":[{"id":"t1","name":"build","wasRunning":true,"endedUnseen":false}]}"#
        f.defaults.set(Data(old.utf8), forKey: SettingsPreference.remoteOwnTerminalsKey)
        let registry = f.registry()
        registry.noteLastPane(pin: "aa11", terminalID: "nope", paneID: UUID())
        #expect(registry.own["aa11"]?.map(\.id) == ["t1"])
        #expect(registry.own["aa11"]?.first?.name == "build")
        #expect(registry.lastPaneID(pin: "aa11", terminalID: "t1") == nil)
        let pane = UUID()
        registry.noteLastPane(pin: "aa11", terminalID: "t1", paneID: pane)
        #expect(registry.lastPaneID(pin: "aa11", terminalID: "t1") == pane)
    }

    @Test func noteLastPaneIgnoresTerminalsNotOwn() {
        let f = F()
        defer { f.tearDown() }
        let registry = f.registry()
        registry.noteCreated(pin: "aa11", terminalID: "t1")
        registry.eventTask?.cancel()
        let before = registry.own
        registry.noteLastPane(pin: "aa11", terminalID: "other", paneID: UUID())
        registry.noteLastPane(pin: "bb22", terminalID: "t1", paneID: UUID())
        #expect(registry.own == before)
        #expect(registry.own["bb22"] == nil)
    }

    @Test func rememberedIDFailingOwnershipStopsCountingOnceServerAnswers() async {
        let f = F()
        defer { f.tearDown() }
        let registry = f.registry()
        registry.noteCreated(pin: "aa11", terminalID: "t1")
        registry.eventTask?.cancel()
        #expect(registry.own["aa11"]?.map(\.id) == ["t1"])
        f.device()
        f.terminals([F.terminal("t1", client: "agora")])
        await registry.refresh(pins: ["aa11"])
        #expect(registry.own["aa11"] == nil)
        #expect(registry.listed().first?.group != .startedHere)
    }

    @Test func rememberedIDsSurviveWhenDeviceKeyIsUnknown() async {
        let f = F()
        defer { f.tearDown() }
        let registry = f.registry()
        registry.noteCreated(pin: "aa11", terminalID: "t1")
        registry.eventTask?.cancel()
        f.calls.answer("device", pin: "aa11", with: .failure(.noAddress(pin: "aa11")))
        f.terminals([F.terminal("t1", client: "agora")])
        await registry.refresh(pins: ["aa11"])
        #expect(registry.own["aa11"]?.map(\.id) == ["t1"])
        #expect(registry.listed().first?.group == .startedHere)
    }

    @Test func serverDroppingAnIDForgetsIt() async {
        let f = F()
        defer { f.tearDown() }
        f.device()
        f.terminals([F.terminal("t1"), F.terminal("t2")])
        let registry = f.registry()
        await registry.refresh(pins: ["aa11"])
        f.terminals([F.terminal("t2")])
        await registry.refresh(pins: ["aa11"])
        #expect(registry.own["aa11"]?.map(\.id) == ["t2"])
    }

    @Test func ownTerminalEndingWithoutTabIsEndedUnseen() async {
        let f = F()
        defer { f.tearDown() }
        f.device()
        f.terminals([F.terminal("t1")])
        let registry = f.registry()
        await registry.refresh(pins: ["aa11"])
        f.terminals([F.terminal("t1", state: .exited(code: 0))])
        await registry.refresh(pins: ["aa11"])
        #expect(registry.own["aa11"]?.first?.endedUnseen == true)
        #expect(registry.listed().first?.group == .endedUnseen)
        #expect(registry.summary().active == 1)
    }

    @Test func firstLoadBaselinesEndedTerminalsAsSeen() async {
        let f = F()
        defer { f.tearDown() }
        #expect(f.defaults.object(forKey: SettingsPreference.remoteOwnTerminalsKey) == nil)
        f.device()
        f.terminals([F.terminal("t1", state: .exited(code: 0)), F.terminal("t2")])
        let registry = f.registry()
        await registry.refresh(pins: ["aa11"])
        #expect(registry.summary().active == 1)
        #expect(registry.listed().first { $0.terminal.id == "t1" }?.group == .other)
        #expect(registry.own["aa11"]?.first { $0.id == "t1" }?.endedUnseen == false)
    }

    @Test func afterBaselineAnOwnTerminalEndingIsUnseen() async {
        let f = F()
        defer { f.tearDown() }
        f.device()
        f.terminals([F.terminal("t1", state: .exited(code: 0)), F.terminal("t2")])
        let registry = f.registry()
        await registry.refresh(pins: ["aa11"])
        f.terminals([F.terminal("t1", state: .exited(code: 0)), F.terminal("t2", state: .exited(code: 1))])
        await registry.refresh(pins: ["aa11"])
        #expect(registry.listed().first { $0.terminal.id == "t2" }?.group == .endedUnseen)
        #expect(registry.listed().first { $0.terminal.id == "t1" }?.group == .other)
        #expect(registry.summary().active == 1)
    }

    @Test func firstLoadWritesTheKeyEvenWithNothingOfOurs() async {
        let f = F()
        defer { f.tearDown() }
        f.device()
        f.terminals([F.terminal("o", mine: false)])
        let registry = f.registry()
        await registry.refresh(pins: ["aa11"])
        #expect(registry.own.isEmpty)
        #expect(f.defaults.data(forKey: SettingsPreference.remoteOwnTerminalsKey) != nil)
    }

    @Test func endingWhileTabOpenIsNotUnseen() async {
        let f = F()
        defer { f.tearDown() }
        f.device()
        f.terminals([F.terminal("t1")])
        f.openTabs = [OpenRemoteTab(pin: "aa11", terminalID: "t1", tabID: UUID(), isController: true)]
        let registry = f.registry()
        await registry.refresh(pins: ["aa11"])
        f.terminals([F.terminal("t1", state: .exited(code: 0))])
        await registry.refresh(pins: ["aa11"])
        #expect(registry.own["aa11"]?.first?.endedUnseen == false)
    }

    private func endedUnseen(_ f: F) async -> RemoteTerminalRegistry {
        f.device()
        f.terminals([F.terminal("t1")])
        let registry = f.registry()
        await registry.refresh(pins: ["aa11"])
        f.terminals([F.terminal("t1", state: .exited(code: 0))])
        await registry.refresh(pins: ["aa11"])
        #expect(registry.own["aa11"]?.first?.endedUnseen == true)
        return registry
    }

    @Test func noteShownClearsEndedUnseen() async {
        let f = F()
        defer { f.tearDown() }
        let registry = await endedUnseen(f)
        registry.noteShown(pin: "aa11", terminalID: "t1")
        #expect(registry.own["aa11"]?.first?.endedUnseen == false)
        #expect(registry.summary().active == 0)
    }

    @Test func forgetClearsEndedUnseen() async {
        let f = F()
        defer { f.tearDown() }
        let registry = await endedUnseen(f)
        f.terminals([])
        await registry.forgetAllEnded()
        #expect(f.calls.calls.contains(.forget(GatewayServerTarget(pin: "aa11"), id: "t1")))
        #expect(registry.own["aa11"] == nil)
        #expect(registry.summary().active == 0)
    }

    @Test func forgetAllEndedForgetsOwnOnesAlsoOnceShown() async {
        let f = F()
        defer { f.tearDown() }
        let registry = await endedUnseen(f)
        registry.noteShown(pin: "aa11", terminalID: "t1")
        #expect(registry.listed().map(\.isForgottenWithAll) == [true])
        await registry.forgetAllEnded()
        #expect(f.calls.calls.contains(.forget(GatewayServerTarget(pin: "aa11"), id: "t1")))
        registry.stop()
    }

    /// Also one that another program made with this Mac's key, which this Mac may
    /// forget by itself, and one of ours that a Tab shows.
    @Test func forgetAllEndedLeavesOthersAndThoseWithATab() async {
        let f = F()
        defer { f.tearDown() }
        f.openTabs = [OpenRemoteTab(pin: "aa11", terminalID: "tabbed", tabID: UUID(), isController: false)]
        f.device(["controlOwn", "controlAll", "observeOthers"])
        let ended = TerminalState.exited(code: 0)
        f.terminals([F.terminal("theirs", mine: false, state: ended), RemoteNamedAgentTests.agent("program", name: nil, state: ended), F.terminal("tabbed", state: ended), F.terminal("runs")])
        let registry = f.registry()
        await registry.refresh(pins: ["aa11"])
        #expect(registry.listed().first { $0.terminal.id == "program" }.map { $0.access?.offers(.forget, on: $0.terminal) == true } == true)
        await registry.forgetAllEnded()
        #expect(registry.listed().count == 4)
        #expect(!f.calls.calls.contains { $0.kind == "forget" })
        registry.stop()
    }

    /// A title can change several times a second (#1205).
    @Test func aNewTitleKeepsItsPlaceUntilTheListCloses() async throws {
        let f = F()
        defer { f.tearDown() }
        func terminal(_ title: String) -> TerminalInfo {
            var terminal = F.terminal("t1")
            terminal.title = title
            return terminal
        }
        f.device()
        f.terminals([terminal("one")])
        let registry = f.registry()
        await registry.refresh(pins: ["aa11"])
        let open = Task { await registry.refreshWhileOpen() }
        try #require(await f.clock.waitForSleepers(2))
        f.terminals([terminal("two")])
        await registry.refresh(pins: ["aa11"])
        #expect(registry.listed().map(\.sortName) == ["one"])
        #expect(registry.listed().map(\.terminal.title) == ["two"])
        open.cancel()
        #expect(await awaitTaskBounded(open))
        await registry.refresh(pins: ["aa11"])
        #expect(registry.listed().map(\.sortName) == ["two"])
        registry.stop()
    }

    @Test func wakeRefreshesEveryServer() async {
        let f = F(servers: [F.gordon, F.joe])
        defer { f.tearDown() }
        let registry = f.registry()
        registry.start()
        await awaitTaskBounded(registry.launchTask)
        f.wake.post(name: NSWorkspace.didWakeNotification, object: nil)
        await awaitTaskBounded(registry.eventTask)
        #expect(f.terminalCalls(pin: "aa11") == 2)
        #expect(f.terminalCalls(pin: "bb22") == 2)
        registry.stop()
    }

    @Test func pollEverySixtySecondsOnlyServersWithSomethingOfOurs() async {
        let f = F(servers: [F.gordon, F.joe])
        defer { f.tearDown() }
        f.device()
        f.terminals([F.terminal("t1", controller: "Joe's Mac")])
        let registry = f.registry()
        registry.start()
        await awaitTaskBounded(registry.launchTask)
        await f.clock.waitForSleepers(1)
        let before = (f.terminalCalls(pin: "aa11"), f.terminalCalls(pin: "bb22"))
        #expect(await f.clock.advance(by: .seconds(60)) == 1)
        await f.clock.waitForSleepers(1)
        #expect(f.terminalCalls(pin: "aa11") == before.0 + 1)
        #expect(f.terminalCalls(pin: "bb22") == before.1)
        registry.stop()
        #expect(f.clock.pendingCount == 0)
    }

    @Test func noPollWithNothingOfOurs() async {
        let f = F()
        defer { f.tearDown() }
        f.device()
        f.terminals([F.terminal("o", mine: false)])
        let registry = f.registry()
        registry.start()
        await awaitTaskBounded(registry.launchTask)
        #expect(registry.pollTask == nil)
        #expect(f.clock.pendingCount == 0)
        registry.stop()
    }

    @Test func pollStartsWhenAnOwnTerminalAppears() async {
        let f = F()
        defer { f.tearDown() }
        f.device()
        f.terminals([F.terminal("o", mine: false)])
        let registry = f.registry()
        registry.start()
        await awaitTaskBounded(registry.launchTask)
        #expect(f.clock.pendingCount == 0)
        f.terminals([F.terminal("o", mine: false), F.terminal("new", controller: "Joe's Mac")])
        registry.noteCreated(pin: "aa11", terminalID: "new")
        await awaitTaskBounded(registry.eventTask)
        await f.clock.waitForSleepers(1)
        #expect(f.clock.pendingCount == 1)
        let before = f.terminalCalls(pin: "aa11")
        #expect(await f.clock.advance(by: .seconds(60)) == 1)
        await f.clock.waitForSleepers(1)
        #expect(f.terminalCalls(pin: "aa11") == before + 1)
        registry.stop()
        #expect(f.clock.pendingCount == 0)
    }

    @Test func pollStartsWhenARefreshFindsARunningTerminalOfOurs() async {
        let f = F()
        defer { f.tearDown() }
        f.device()
        f.terminals([])
        let registry = f.registry()
        registry.start()
        await awaitTaskBounded(registry.launchTask)
        #expect(f.clock.pendingCount == 0)
        f.terminals([F.terminal("t1")])
        registry.noteWake()
        await awaitTaskBounded(registry.eventTask)
        await f.clock.waitForSleepers(1)
        #expect(registry.pollTask != nil)
        registry.stop()
    }

    @Test func pollStartsWhenARemoteTabOpens() async {
        let f = F()
        defer { f.tearDown() }
        f.device()
        f.terminals([F.terminal("o", mine: false)])
        let registry = f.registry()
        registry.start()
        await awaitTaskBounded(registry.launchTask)
        #expect(f.clock.pendingCount == 0)
        f.openTabs = [OpenRemoteTab(pin: "aa11", terminalID: "o", tabID: UUID(), isController: false)]
        registry.startPollIfNeeded()
        await f.clock.waitForSleepers(1)
        #expect(registry.pollTask != nil)
        registry.stop()
    }

    @Test func pollStopsWhenOwnTerminalEnds() async throws {
        let f = F()
        defer { f.tearDown() }
        f.device()
        f.terminals([F.terminal("t1", controller: "Joe's Mac")])
        let registry = f.registry()
        registry.start()
        await awaitTaskBounded(registry.launchTask)
        await f.clock.waitForSleepers(1)
        let poll = try #require(registry.pollTask)
        f.terminals([F.terminal("t1", state: .exited(code: 0))])
        #expect(await f.clock.advance(by: .seconds(60)) == 1)
        #expect(await awaitTaskBounded(poll), "the poll ends once nothing is pollable")
        #expect(registry.pollTask == nil)
        #expect(f.clock.pendingCount == 0)
        registry.stop()
    }

    @Test func whileOpenRefreshesEveryFifteenSeconds() async {
        let f = F()
        defer { f.tearDown() }
        let registry = f.registry()
        let open = Task { await registry.refreshWhileOpen() }
        await f.clock.waitForSleepers(1)
        #expect(f.terminalCalls() == 1)
        await f.clock.advance(by: .seconds(15))
        await f.clock.waitForSleepers(1)
        #expect(f.terminalCalls() == 2)
        open.cancel()
        await awaitTaskBounded(open)
    }

    @Test func whileOpenStopsWhenCancelled() async {
        let f = F()
        defer { f.tearDown() }
        let registry = f.registry()
        let open = Task { await registry.refreshWhileOpen() }
        await f.clock.waitForSleepers(1)
        open.cancel()
        await awaitTaskBounded(open)
        #expect(f.clock.pendingCount == 0)
        let calls = f.terminalCalls()
        await f.clock.advance(by: .seconds(15))
        #expect(f.terminalCalls() == calls)
    }

    @Test func createCloseForgetEndTriggerRefresh() async {
        let f = F()
        defer { f.tearDown() }
        let registry = f.registry()
        registry.noteCreated(pin: "aa11", terminalID: "new")
        await awaitTaskBounded(registry.eventTask)
        #expect(f.terminalCalls() == 1)
        registry.noteChanged(pin: "aa11")
        await awaitTaskBounded(registry.eventTask)
        #expect(f.terminalCalls() == 2)
    }

    @Test func createdIDIsRememberedBeforeTheServerAnswers() {
        let f = F()
        defer { f.tearDown() }
        let registry = f.registry()
        registry.noteCreated(pin: "aa11", terminalID: "new")
        #expect(registry.own["aa11"]?.map(\.id) == ["new"])
        #expect(f.defaults.data(forKey: SettingsPreference.remoteOwnTerminalsKey) != nil)
        registry.eventTask?.cancel()
    }

    @Test func unreachableKeepsRowsAndLastSeen() async {
        let f = F()
        defer { f.tearDown() }
        f.device()
        f.terminals([F.terminal("t1")])
        let registry = f.registry()
        await registry.refresh(pins: ["aa11"])
        let seen = registry.snapshots["aa11"]?.lastSeen
        #expect(seen != nil)
        f.calls.answer("terminals", pin: "aa11", with: .failure(.noAddress(pin: "aa11")))
        await registry.refresh(pins: ["aa11"])
        #expect(registry.snapshots["aa11"]?.status == .unreachable(lastSeen: seen))
        #expect(registry.listed().map(\.terminal.id) == ["t1"])
        #expect(registry.listed().first?.isStale == true)
    }

    @Test func signInRequiredHeader() async {
        let f = F()
        defer { f.tearDown() }
        let challenge = GatewayAuthChallenge(error: nil, description: nil, maxAge: nil)
        f.calls.answer("terminals", pin: "aa11", with: .failure(.belfry(.unauthorized(challenge))))
        let registry = f.registry()
        await registry.refresh(pins: ["aa11"])
        #expect(registry.snapshots["aa11"]?.status == .signInRequired)
    }

    @Test func gateClosedDoesNothing() async {
        let f = F()
        defer { f.tearDown() }
        f.gate = false
        let registry = f.registry()
        registry.start()
        registry.noteWake()
        registry.noteCreated(pin: "aa11", terminalID: "t1")
        registry.noteChanged(pin: "aa11")
        await registry.refresh(pins: ["aa11"])
        await registry.forgetAllEnded()
        #expect(registry.pollTask == nil)
        #expect(registry.launchTask == nil)
        #expect(registry.eventTask == nil)
        #expect(f.calls.calls.isEmpty)
        #expect(f.defaults.object(forKey: SettingsPreference.remoteOwnTerminalsKey) == nil)
        #expect(registry.listed().isEmpty)
        #expect(registry.summary().active == 0)
        #expect(f.clock.pendingCount == 0)
    }

    @Test func equalRefreshWritesNothing() async {
        let f = F()
        defer { f.tearDown() }
        f.device()
        f.terminals([F.terminal("t1")])
        let registry = f.registry()
        await registry.refresh(pins: ["aa11"])
        nonisolated final class Flag: @unchecked Sendable { var fired = false }
        let flag = Flag()
        withObservationTracking {
            _ = registry.snapshots
            _ = registry.own
        } onChange: { flag.fired = true }
        await registry.refresh(pins: ["aa11"])
        #expect(!flag.fired)
    }

    @Test func stopKeepsDeviceState() async {
        let f = F()
        defer { f.tearDown() }
        f.device()
        f.terminals([F.terminal("t1")])
        let registry = f.registry()
        registry.start()
        await awaitTaskBounded(registry.launchTask)
        registry.stop()
        #expect(registry.snapshots.isEmpty)
        #expect(registry.own["aa11"]?.map(\.id) == ["t1"])
        #expect(f.defaults.data(forKey: SettingsPreference.remoteOwnTerminalsKey) != nil)
        #expect(f.clock.pendingCount == 0)
    }

    // MARK: - Lost in a server restart

    private static let lostAt = Date(timeIntervalSince1970: 1_700_000_123)

    /// t1 and t2 running, then a list without t1, on a server offering `terminals.status`.
    private func missingT1(_ f: F, status: TerminalRecordStatus?) async -> RemoteTerminalRegistry {
        f.capabilities = ["aa11": [ServerCapability.terminalStatus]]
        f.device()
        f.terminals([F.terminal("t1"), F.terminal("t2")])
        let registry = f.registry()
        await registry.refresh(pins: ["aa11"])
        if let status { f.statuses([status]) }
        f.terminals([F.terminal("t2")])
        await registry.refresh(pins: ["aa11"])
        return registry
    }

    @Test func lostTerminalListsAsEndedWithReason() async {
        let f = F()
        defer { f.tearDown() }
        let registry = await missingT1(f, status: F.lost("t1", endedAt: Self.lostAt))
        #expect(f.statusCalls() == [.terminalStatuses(GatewayServerTarget(pin: "aa11"), ids: ["t1"])])
        let record = registry.own["aa11"]?.first { $0.id == "t1" }
        #expect(record?.lostAt == Self.lostAt)
        #expect(record?.endedUnseen == true)
        #expect(record?.wasRunning == false)
        let entry = registry.listed().first { $0.terminal.id == "t1" }
        #expect(entry?.lostAt == Self.lostAt)
        #expect(entry?.group == .endedUnseen)
        #expect(entry?.isStale == false)
        #expect(registry.summary().active == 2)
    }

    @Test func unknownIDIsDropped() async {
        let f = F()
        defer { f.tearDown() }
        let registry = await missingT1(f, status: .unknown("t1"))
        #expect(f.statusCalls().count == 1)
        #expect(registry.own["aa11"]?.map(\.id) == ["t2"])
        #expect(registry.listed().map(\.terminal.id) == ["t2"])
    }

    @Test func exitedMissingIDIsDropped() async {
        let f = F()
        defer { f.tearDown() }
        let exited = TerminalRecordStatus(id: "t1", state: .exited,
                                          record: TerminalRecord(id: "t1", title: "zsh", createdAt: Date(timeIntervalSince1970: 0), state: .exited, endedAt: Self.lostAt, exitCode: 0))
        let registry = await missingT1(f, status: exited)
        #expect(f.statusCalls().count == 1)
        #expect(registry.own["aa11"]?.map(\.id) == ["t2"])
    }

    @Test func noStatusCallWhenNothingIsMissing() async {
        let f = F()
        defer { f.tearDown() }
        f.capabilities = ["aa11": [ServerCapability.terminalStatus]]
        f.device()
        f.terminals([F.terminal("t1"), F.terminal("t2")])
        let registry = f.registry()
        await registry.refresh(pins: ["aa11"])
        await registry.refresh(pins: ["aa11"])
        #expect(f.statusCalls().isEmpty)
        #expect(registry.own["aa11"]?.map(\.id) == ["t1", "t2"])
    }

    @Test func noStatusCallWithoutCapability() async {
        let f = F()
        defer { f.tearDown() }
        f.device()
        f.terminals([F.terminal("t1"), F.terminal("t2")])
        let registry = f.registry()
        await registry.refresh(pins: ["aa11"])
        f.statuses([F.lost("t1", endedAt: Self.lostAt)])
        f.terminals([F.terminal("t2")])
        await registry.refresh(pins: ["aa11"])
        #expect(f.statusCalls().isEmpty)
        #expect(registry.own["aa11"]?.map(\.id) == ["t2"])
    }

    @Test func failedStatusCallKeepsRememberedRecord() async {
        let f = F()
        defer { f.tearDown() }
        f.calls.answer("terminalStatuses", pin: "aa11", with: .failure(.noAddress(pin: "aa11")))
        let registry = await missingT1(f, status: nil)
        #expect(f.statusCalls().count == 1)
        let record = registry.own["aa11"]?.first { $0.id == "t1" }
        #expect(record?.wasRunning == true)
        #expect(record?.lostAt == nil)
        #expect(record?.endedUnseen == false)
        #expect(registry.listed().contains { $0.lostAt != nil } == false)
    }

    @Test func lostTerminalIsNotAskedAgain() async {
        let f = F()
        defer { f.tearDown() }
        let registry = await missingT1(f, status: F.lost("t1", endedAt: Self.lostAt))
        #expect(f.statusCalls().count == 1)
        await registry.refresh(pins: ["aa11"])
        #expect(f.statusCalls().count == 1)
        #expect(registry.listed().first { $0.terminal.id == "t1" }?.lostAt == Self.lostAt)
    }

    @Test func lostReasonSurvivesRelaunch() async {
        let f = F()
        defer { f.tearDown() }
        _ = await missingT1(f, status: F.lost("t1", endedAt: Self.lostAt))
        let next = f.registry()
        f.calls.answer("terminals", pin: "aa11", with: .failure(.noAddress(pin: "aa11")))
        next.start()
        let before = next.listed().first { $0.terminal.id == "t1" }
        #expect(before?.lostAt == Self.lostAt)
        #expect(before?.group == .endedUnseen)
        await awaitTaskBounded(next.launchTask)
        f.terminals([F.terminal("t2")])
        await next.refresh(pins: ["aa11"])
        #expect(next.listed().first { $0.terminal.id == "t1" }?.lostAt == Self.lostAt)
        #expect(f.statusCalls().count == 1)
        next.stop()
    }

    @Test func forgetLostIsLocalAndForgetAllEndedIncludesIt() async {
        let f = F()
        defer { f.tearDown() }
        let registry = await missingT1(f, status: F.lost("t1", endedAt: Self.lostAt))
        registry.forgetLost(pin: "aa11", terminalID: "t1")
        #expect(registry.own["aa11"]?.map(\.id) == ["t2"])
        #expect(!f.calls.calls.contains { $0.kind == "forget" })

        let g = F()
        defer { g.tearDown() }
        let other = await missingT1(g, status: F.lost("t1", endedAt: Self.lostAt))
        g.terminals([F.terminal("t2", state: .exited(code: 1))])
        await other.refresh(pins: ["aa11"])
        #expect(other.listed().first { $0.terminal.id == "t2" }?.group == .endedUnseen)
        g.terminals([])
        g.statuses([.unknown("t2")])
        await other.forgetAllEnded()
        let forgets = g.calls.calls.filter { $0.kind == "forget" }
        #expect(forgets == [.forget(GatewayServerTarget(pin: "aa11"), id: "t2")])
        #expect(other.own["aa11"] == nil)
    }

    @Test func disconnectedNewestFirstAcrossServers() async {
        let f = F(servers: [F.gordon, F.joe])
        defer { f.tearDown() }
        let registry = await missingT1(f, status: F.lost("t1", endedAt: Self.lostAt))
        let newer = TerminalInfo(id: "j1", title: "zsh", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24,
                                 creator: .device(name: "Batty", keyHash: F.me), client: "batty", lastInputAt: Date(timeIntervalSince1970: 500))
        f.device(pin: "bb22")
        f.terminals([F.terminal("j2", mine: false), newer], pin: "bb22")
        await registry.refresh(pins: ["bb22"])
        let picked = registry.disconnectedNewestFirst()
        #expect(picked.map(\.terminal.id) == ["j1", "t2"])
        #expect(picked.map(\.server.pin) == ["bb22", "aa11"])
        #expect(registry.listed().contains { $0.terminal.id == "t1" && $0.lostAt != nil }, "the lost record is listed, just not disconnected")
    }
}

/// The toolbar icon's color for terminals that run without a Tab here.
@MainActor
struct RemoteTerminalDropWarningTests {
    private typealias F = RemoteRegistryFixture

    private static func tab(_ id: String, isController: Bool = true) -> OpenRemoteTab {
        OpenRemoteTab(pin: "aa11", terminalID: id, tabID: UUID(), isController: isController)
    }

    private func refreshed(_ f: F, _ list: [TerminalInfo]) async -> RemoteTerminalRegistry {
        f.device()
        f.terminals(list)
        let registry = f.registry()
        await registry.refresh(pins: ["aa11"])
        return registry
    }

    /// Lets the 30-second wait end and its answer land. The 60-second poll
    /// is the other sleeper.
    private func passThirtySeconds(_ f: F, _ registry: RemoteTerminalRegistry) async throws {
        let wait = try #require(registry.dropTasks["aa11"])
        #expect(await f.clock.waitForSleepers(2))
        await f.clock.advance(by: .seconds(30))
        #expect(await awaitTaskBounded(wait))
    }

    private func dropped(_ f: F, _ terminal: TerminalInfo = F.terminal("t1")) async throws -> RemoteTerminalRegistry {
        let registry = await refreshed(f, [terminal])
        try await passThirtySeconds(f, registry)
        return registry
    }

    @Test func aDroppedTerminalTurnsTheIconOrange() async throws {
        let f = F()
        defer { f.tearDown() }
        let registry = await refreshed(f, [F.terminal("t1")])
        #expect(registry.summary().tint == .plain)
        #expect(registry.summary().disconnected == 1)
        let before = f.terminalCalls()
        try await passThirtySeconds(f, registry)
        #expect(f.terminalCalls() == before + 1, "asked again without waiting for the poll")
        #expect(registry.summary().tint == .warning)
        #expect(registry.dropTasks.isEmpty)
        registry.stop()
    }

    /// Another program of this Mac's key, also with a Project's labels copied.
    @Test(arguments: [[:], [ProjectSlotRequest.projectLabel: "p", ProjectSlotRequest.slotLabel: "0.0"]])
    func anotherClientsTerminalNeverTurnsTheIconOrange(labels: [String: String]) async throws {
        let f = F()
        defer { f.tearDown() }
        // The own one makes the server be asked again after 30 seconds.
        let registry = await refreshed(f, [F.terminal("t1"), F.terminal("t2", client: "belfry", labels: labels)])
        #expect(registry.summary().disconnected == 1)
        try await passThirtySeconds(f, registry)
        #expect(registry.dropped == ["aa11": ["t1"]])
        f.terminals([F.terminal("t2", client: "belfry", labels: labels)])
        await registry.refresh(pins: ["aa11"])
        #expect(registry.summary().tint == .plain)
        #expect(registry.summary().disconnected == 0)
        #expect(registry.dropTasks.isEmpty)
        registry.stop()
    }

    /// Any program on the server can start one under this app's name.
    @Test(arguments: [[:], [ProjectSlotRequest.projectLabel: "p1", ProjectSlotRequest.slotLabel: "0.0"]])
    func aLocalTerminalWithThisAppsNameNeverTurnsTheIconOrange(labels: [String: String]) async throws {
        let f = F()
        defer { f.tearDown() }
        var local = F.terminal("t2", labels: labels)
        local.creator = .local(client: "batty")
        // The own one makes the server be asked again after 30 seconds.
        let registry = await refreshed(f, [F.terminal("t1"), local])
        #expect(registry.summary().disconnected == 1)
        #expect(registry.listed().first { $0.terminal.id == "t2" }?.group == .other)
        #expect(registry.own["aa11"]?.map(\.id) == ["t1"], "nor is it remembered")
        try await passThirtySeconds(f, registry)
        #expect(registry.dropped == ["aa11": ["t1"]])
        f.terminals([local])
        await registry.refresh(pins: ["aa11"])
        #expect(registry.summary().tint == .plain)
        #expect(registry.dropTasks.isEmpty)
        registry.stop()
    }

    /// Made in a terminal of this Mac, with its key and any client name.
    @Test(arguments: ["batty", nil, "belfry"], [[:], [ProjectSlotRequest.projectLabel: "p1", ProjectSlotRequest.slotLabel: "0.0"]])
    func aTerminalWithAParentNeverTurnsTheIconOrange(client: String?, labels: [String: String]) async throws {
        let f = F()
        defer { f.tearDown() }
        let child = F.terminal("t2", client: client, labels: labels, parent: "t1")
        let registry = await refreshed(f, [F.terminal("t1"), child])
        #expect(registry.summary().disconnected == 1)
        #expect(registry.listed().first { $0.terminal.id == "t2" }?.group == .other)
        #expect(registry.own["aa11"]?.map(\.id) == ["t1"])
        try await passThirtySeconds(f, registry)
        #expect(registry.dropped == ["aa11": ["t1"]])
        f.terminals([child])
        await registry.refresh(pins: ["aa11"])
        #expect(registry.summary().tint == .plain)
        #expect(registry.dropTasks.isEmpty)
        #expect(registry.placementLabels(pin: "aa11", terminalID: "t2") == [:])
        registry.stop()
    }

    @Test func launchShowsNoWarningBeforeTheServerAnswers() async throws {
        let f = F()
        defer { f.tearDown() }
        let first = try await dropped(f)
        #expect(first.summary().tint == .warning)
        first.stop()
        f.calls.answer("terminals", pin: "aa11", with: .failure(.noAddress(pin: "aa11")))
        let next = f.registry()
        next.start()
        #expect(next.summary().active == 1)
        #expect(next.summary().tint == .plain)
        await awaitTaskBounded(next.launchTask)
        #expect(next.summary().tint == .plain)
        #expect(next.dropTasks.isEmpty)
        next.stop()
    }

    @Test func aTabRestoredWithinThirtySecondsShowsNoWarning() async throws {
        let f = F()
        defer { f.tearDown() }
        let registry = await refreshed(f, [F.terminal("t1")])
        f.openTabs = [Self.tab("t1")]
        try await passThirtySeconds(f, registry)
        #expect(registry.summary().tint == .plain)
        #expect(registry.dropped.isEmpty)
        registry.stop()
    }

    @Test func aReconnectingTabShowsNoWarning() async {
        let f = F()
        defer { f.tearDown() }
        f.openTabs = [Self.tab("t1", isController: false)]
        let registry = await refreshed(f, [F.terminal("t1")])
        #expect(registry.dropTasks.isEmpty)
        await f.clock.advance(by: .seconds(30))
        await registry.refresh(pins: ["aa11"])
        #expect(registry.summary().tint == .plain)
        registry.stop()
    }

    @Test func anUnreachableServerShowsNoWarning() async throws {
        let f = F()
        defer { f.tearDown() }
        let registry = try await dropped(f)
        #expect(registry.summary().tint == .warning)
        f.calls.answer("terminals", pin: "aa11", with: .failure(.noAddress(pin: "aa11")))
        await registry.refresh(pins: ["aa11"])
        #expect(registry.summary().tint == .plain)
        #expect(registry.summary().disconnected == 1, "still spoken")
        f.terminals([F.terminal("t1")])
        await registry.refresh(pins: ["aa11"])
        #expect(registry.summary().tint == .plain, "the 30 seconds start over")
        try await passThirtySeconds(f, registry)
        #expect(registry.summary().tint == .warning)
        registry.stop()
    }

    @Test func wakingStartsTheTimeOver() async throws {
        let f = F()
        defer { f.tearDown() }
        let registry = await refreshed(f, [F.terminal("t1")])
        #expect(await f.clock.waitForSleepers(2))
        await f.clock.advance(by: .seconds(29))
        registry.noteWake()
        await awaitTaskBounded(registry.eventTask)
        await f.clock.advance(by: .seconds(1))
        await registry.refresh(pins: ["aa11"])
        #expect(registry.summary().tint == .plain)
        #expect(registry.dropTasks["aa11"] != nil)
        registry.stop()
    }

    @Test func aTabClosedByTheUserCounts() async throws {
        let f = F()
        defer { f.tearDown() }
        f.openTabs = [Self.tab("t1")]
        let registry = await refreshed(f, [F.terminal("t1")])
        f.openTabs = []
        registry.noteChanged(pin: "aa11")
        await awaitTaskBounded(registry.eventTask)
        #expect(registry.summary().tint == .plain)
        try await passThirtySeconds(f, registry)
        #expect(registry.summary().tint == .warning)
        registry.stop()
    }

    @Test func reconnectingClearsTheWarningAtOnce() async throws {
        let f = F()
        defer { f.tearDown() }
        let registry = try await dropped(f)
        #expect(registry.summary().tint == .warning)
        let before = f.terminalCalls()
        f.openTabs = [Self.tab("t1")]
        #expect(registry.summary().tint == .plain)
        #expect(f.terminalCalls() == before)
        registry.noteShown(pin: "aa11", terminalID: "t1")
        f.openTabs = []
        registry.noteChanged(pin: "aa11")
        await awaitTaskBounded(registry.eventTask)
        #expect(registry.summary().tint == .plain, "closing it again starts a new 30 seconds")
        registry.stop()
    }

    @Test func endingItClearsTheWarning() async throws {
        let f = F()
        defer { f.tearDown() }
        let registry = try await dropped(f)
        #expect(registry.summary().tint == .warning)
        f.terminals([])
        registry.noteChanged(pin: "aa11")
        await awaitTaskBounded(registry.eventTask)
        #expect(registry.summary().tint == .plain)
        #expect(registry.dropped.isEmpty)
        registry.stop()
    }

    private func neverCounts(_ terminal: TerminalInfo) async {
        let f = F()
        defer { f.tearDown() }
        let registry = await refreshed(f, [terminal])
        #expect(registry.dropTasks.isEmpty)
        await f.clock.advance(by: .seconds(30))
        await registry.refresh(pins: ["aa11"])
        #expect(registry.listed().count == 1)
        #expect(registry.summary().tint == .plain)
        #expect(registry.dropped.isEmpty)
        registry.stop()
    }

    @Test func anAgentsTerminalDoesNotCount() async {
        var agent = F.terminal("t1")
        agent.purpose = .agent
        await neverCounts(agent)
    }

    @Test func anotherDevicesTerminalDoesNotCount() async {
        await neverCounts(F.terminal("t1", mine: false))
    }

    @Test func aTerminalAnotherMacControlsDoesNotCount() async {
        await neverCounts(F.terminal("t1", controller: "Joe's Mac"))
    }

    @Test func needsYouKeepsTheAccent() async throws {
        let f = F()
        defer { f.tearDown() }
        var asking = F.terminal("t1")
        asking.attention = TerminalAttention(level: .question)
        let registry = try await dropped(f, asking)
        #expect(registry.dropped == ["aa11": ["t1"]])
        #expect(registry.summary().tint == .accent)
        registry.stop()
    }

    @Test func theWarningComesBackAfterNeedsYou() async throws {
        let f = F()
        defer { f.tearDown() }
        var asking = F.terminal("t1")
        asking.attention = TerminalAttention(level: .question)
        let registry = try await dropped(f, asking)
        #expect(registry.summary().tint == .accent)
        f.terminals([F.terminal("t1")])
        await registry.refresh(pins: ["aa11"])
        #expect(registry.summary().tint == .warning)
        registry.stop()
    }

    @Test func aDroppedTerminalKeepsTheIconVisible() async throws {
        let f = F()
        defer { f.tearDown() }
        let registry = try await dropped(f)
        let summary = registry.summary()
        #expect(summary.tint == .warning)
        #expect(RemoteTerminalsToolbarVisibility.isVisible(gateOpen: true, activeCount: summary.active, alwaysShow: false, forcedOpen: false))
        registry.stop()
    }

    /// The bridges' reports reach the registry.
    @Test func aCreateWithoutAnAnswerRefreshesItsServer() async throws {
        let (f, calls) = await RemoteRelaunch.fixture(listing: [])
        defer { f.tearDown() }
        let registry = f.store.remoteTerminalRegistry
        #expect(registry.pollablePins().isEmpty)
        calls.answer("terminals", pin: "aa11", with: .success(.terminals([RemoteRelaunch.own("t1")])))
        f.store.remoteControl.createStaysUnanswered(pin: "aa11")
        await awaitTerminalStatePublish { registry.eventTask != nil }
        await awaitTaskBounded(registry.eventTask)
        #expect(registry.own["aa11"]?.map(\.id) == ["t1"])
        #expect(registry.pollablePins() == ["aa11"], "remembered, so it is polled")
        #expect(registry.dropTasks["aa11"] != nil)
        registry.stop()
    }

    @Test func aTerminalMadeAfterItsTabClosedIsRemembered() async throws {
        let (f, calls) = await RemoteRelaunch.fixture(listing: [])
        defer { f.tearDown() }
        let registry = f.store.remoteTerminalRegistry
        calls.answer("terminals", pin: "aa11", with: .success(.terminals([RemoteRelaunch.own("t1")])))
        f.store.remoteControl.createEnded(tabID: UUID(), pin: "aa11", terminalID: "t1", isUnseen: true)
        await awaitTerminalStatePublish { registry.eventTask != nil }
        #expect(registry.own["aa11"]?.map(\.id) == ["t1"])
        await awaitTaskBounded(registry.eventTask)
        #expect(registry.summary().disconnected == 1)
        registry.stop()
    }

    @Test func aRefusedCreateStartsNoPoll() async throws {
        let (f, calls) = await RemoteRelaunch.fixture(listing: [])
        defer { f.tearDown() }
        let registry = f.store.remoteTerminalRegistry
        let before = calls.calls.count
        let tab = try #require(f.tab(f.store.createRemoteTerminal(in: f.window)))
        tab.remote?.apply(RemoteTerminalSnapshot(terminalID: nil, connection: .stopped(.createFailed(.belfry(.http(status: 403, message: "no"))))))
        #expect(registry.eventTask == nil)
        #expect(registry.pollTask == nil)
        #expect(registry.pollablePins().isEmpty)
        #expect(calls.calls.count == before)
        registry.stop()
    }

    @Test func anUnpairedServerIsNotAskedAgain() async throws {
        let f = F(servers: [F.gordon, F.joe])
        defer { f.tearDown() }
        let registry = await refreshed(f, [F.terminal("t1")])
        let before = f.terminalCalls()
        f.servers = [F.joe]
        try await passThirtySeconds(f, registry)
        #expect(f.terminalCalls() == before)
        #expect(registry.dropTasks.isEmpty)
        f.servers = [F.gordon, F.joe]
        await registry.refresh(pins: ["aa11"])
        #expect(registry.summary().tint == .plain, "paired again, the 30 seconds start over")
        registry.stop()
    }

    @Test func closingTheGateStopsTheWait() async throws {
        let f = F()
        defer { f.tearDown() }
        let registry = try await dropped(f, F.terminal("t1"))
        #expect(registry.dropped == ["aa11": ["t1"]])
        f.terminals([F.terminal("t1"), F.terminal("t2")])
        await registry.refresh(pins: ["aa11"])
        let wait = try #require(registry.dropTasks["aa11"])
        #expect(await f.clock.waitForSleepers(2))
        f.gate = false
        registry.stop()
        #expect(await awaitTaskBounded(wait))
        #expect(registry.dropTasks.isEmpty)
        #expect(registry.dropped.isEmpty)
        #expect(f.clock.pendingCount == 0)
        #expect(registry.summary().tint == .plain)
    }
}

/// Holds the first list, or the first call of `kind`, until the test releases it.
nonisolated final class HeldListCalls: GatewayCalling, @unchecked Sendable {
    let inner: FakeTargetedGatewayCalls
    let asked = AsyncMailbox<Bool>()
    let release = AsyncMailbox<Bool>()
    private let lock = NSLock()
    private var held = false

    /// Nil holds any server's list.
    private let pin: String?
    private let kind: String

    init(_ inner: FakeTargetedGatewayCalls, pin: String? = nil, kind: String = "terminals") {
        self.inner = inner
        self.pin = pin
        self.kind = kind
    }

    func call(_ call: GatewayCall) async throws(GatewayCallError) -> GatewayReply {
        let holds = call.kind == kind && (pin == nil || call.target?.pin == pin) && lock.withLock {
            defer { held = true }
            return !held
        }
        if holds {
            asked.put(true)
            _ = await release.next()
        }
        return try await inner.call(call)
    }
}

/// A create that got no answer while nothing here waits for its terminal (#1204).
@MainActor
struct RemoteUnansweredCreateTests {
    private typealias F = RemoteRegistryFixture

    /// The server can't be reached right after the failure either.
    private func afterFailure(_ f: F, knowsKey: Bool = true) async -> RemoteTerminalRegistry {
        if knowsKey { f.device() } else { f.calls.answer("device", pin: "aa11", with: .failure(RemoteSlotCreateTests.noAnswer)) }
        f.calls.answer("terminals", pin: "aa11", with: .failure(RemoteSlotCreateTests.noAnswer))
        let registry = f.registry()
        registry.noteCreateUnanswered(pin: "aa11")
        await awaitTaskBounded(registry.eventTask)
        #expect(f.terminalCalls() == 1)
        #expect(await f.clock.waitForSleepers(1))
        return registry
    }

    /// Lets the poll ask, and waits until it sleeps again.
    private func poll(_ f: F, sleepers: Int = 1) async {
        await f.clock.advance(by: .seconds(60))
        #expect(await f.clock.waitForSleepers(sleepers))
    }

    @Test func anUnansweredCreateIsAskedAboutUntilTheServerAnswers() async throws {
        let f = F()
        defer { f.tearDown() }
        let registry = await afterFailure(f)
        for asked in 2...4 {
            await poll(f)
            #expect(f.terminalCalls() == asked)
            #expect(registry.pollablePins() == ["aa11"])
        }
        f.terminals([F.terminal("t1")])
        await poll(f, sleepers: 2)
        #expect(registry.own["aa11"]?.map(\.id) == ["t1"])
        #expect(registry.summary().disconnected == 1)
        registry.stop()
    }

    @Test func theTerminalItFindsTurnsTheIconOrange() async throws {
        let f = F()
        defer { f.tearDown() }
        let registry = await afterFailure(f)
        f.terminals([F.terminal("t1")])
        await poll(f, sleepers: 2)
        #expect(registry.summary().tint == .plain)
        let wait = try #require(registry.dropTasks["aa11"])
        await f.clock.advance(by: .seconds(30))
        #expect(await awaitTaskBounded(wait))
        #expect(registry.summary().tint == .warning)
        registry.stop()
    }

    @Test func anUnansweredCreateThatStartedNothingEndsThePoll() async throws {
        let f = F()
        defer { f.tearDown() }
        let registry = await afterFailure(f)
        f.terminals([])
        let task = try #require(registry.pollTask)
        await f.clock.advance(by: .seconds(60))
        #expect(await awaitTaskBounded(task))
        #expect(f.terminalCalls() == 2)
        #expect(registry.pollTask == nil)
        #expect(registry.pollablePins().isEmpty)
        #expect(f.clock.pendingCount == 0)
        registry.stop()
    }

    /// A busy server may answer it before it has made the terminal.
    @Test func aListRightAfterTheFailureDoesNotEndTheWait() async throws {
        let f = F()
        defer { f.tearDown() }
        let registry = await afterFailure(f)
        f.terminals([])
        await registry.refresh(pins: ["aa11"])
        #expect(registry.pollablePins() == ["aa11"])
        await f.clock.advance(by: .seconds(29))
        await registry.refresh(pins: ["aa11"])
        #expect(registry.pollablePins() == ["aa11"])
        await f.clock.advance(by: .seconds(1))
        await registry.refresh(pins: ["aa11"])
        #expect(registry.pollablePins().isEmpty)
        registry.stop()
    }

    @Test func aLaterFailureStartsTheTimeOver() async throws {
        let f = F()
        defer { f.tearDown() }
        let registry = await afterFailure(f)
        f.terminals([])
        await f.clock.advance(by: .seconds(20))
        registry.noteCreateUnanswered(pin: "aa11")
        await awaitTaskBounded(registry.eventTask)
        await f.clock.advance(by: .seconds(20))
        await registry.refresh(pins: ["aa11"])
        #expect(registry.pollablePins() == ["aa11"])
        registry.stop()
    }

    /// However late it arrives.
    @Test func aListAskedForBeforeTheFailureDoesNotCount() async throws {
        let f = F()
        defer { f.tearDown() }
        f.device()
        f.terminals([])
        let held = HeldListCalls(f.calls)
        f.heldCalls = held
        let registry = f.registry()
        let early = Task { await registry.refresh(pins: ["aa11"]) }
        try #require(await held.asked.next() != nil)
        registry.noteCreateUnanswered(pin: "aa11")
        await awaitTaskBounded(registry.eventTask)
        await f.clock.advance(by: .seconds(40))
        held.release.put(true)
        #expect(await awaitTaskBounded(early))
        #expect(registry.pollablePins() == ["aa11"])
        registry.stop()
    }

    /// Nothing tells then which of its terminals are ours.
    @Test func aListWithoutThisMacsKeyDoesNotEndTheWait() async throws {
        let f = F()
        defer { f.tearDown() }
        let registry = await afterFailure(f, knowsKey: false)
        f.terminals([F.terminal("t1")])
        await poll(f)
        #expect(registry.own["aa11"] == nil)
        #expect(registry.pollablePins() == ["aa11"])
        f.device()
        await poll(f, sleepers: 2)
        #expect(registry.own["aa11"]?.map(\.id) == ["t1"])
        registry.stop()
    }

    @Test func unpairingForgetsAnUnansweredCreate() async throws {
        let f = F()
        defer { f.tearDown() }
        let registry = await afterFailure(f)
        let task = try #require(registry.pollTask)
        f.servers = []
        await f.clock.advance(by: .seconds(60))
        #expect(await awaitTaskBounded(task))
        #expect(f.terminalCalls() == 1)
        f.servers = [F.gordon]
        #expect(registry.pollablePins().isEmpty)
        registry.stop()
    }

    @Test func turningRemoteTerminalsOffForgetsIt() async throws {
        let f = F()
        defer { f.tearDown() }
        let registry = await afterFailure(f)
        f.gate = false
        registry.stop()
        registry.noteCreateUnanswered(pin: "aa11")
        #expect(f.clock.pendingCount == 0)
        f.gate = true
        #expect(registry.pollablePins().isEmpty)
        #expect(f.terminalCalls() == 1)
    }
}

/// The icon and the poll for a terminal that a program in one of this Mac's
/// remote terminals started (#1235).
@MainActor
struct RemoteTerminalStartedFromMineRegistryTests {
    private typealias F = RemoteRegistryFixture
    private static func child(asks: Bool = true, mine: Bool = true, state: TerminalState = .running) -> TerminalInfo {
        RemoteTerminalStartedFromMineGroupTests.child(asks: asks, mine: mine, state: state)
    }

    private func refreshed(_ f: F, _ list: [TerminalInfo]) async -> RemoteTerminalRegistry {
        f.device()
        f.terminals(list)
        let registry = f.registry()
        await registry.refresh(pins: ["aa11"])
        return registry
    }

    @Test func itGivesTheIconTheAccentColor() async {
        let f = F()
        defer { f.tearDown() }
        let registry = await refreshed(f, [Self.child()])
        #expect(registry.summary() == .init(active: 1, needsYou: 1, tint: .accent, disconnected: 0))
        registry.stop()
    }

    @Test func theAccentGoesWhenItStopsAsking() async {
        let f = F()
        defer { f.tearDown() }
        let registry = await refreshed(f, [Self.child()])
        #expect(registry.summary().tint == .accent)
        f.terminals([Self.child(asks: false)])
        await registry.refresh(pins: ["aa11"])
        #expect(registry.summary() == .init(active: 0, needsYou: 0, tint: .plain, disconnected: 0))
        registry.stop()
    }

    /// Its server is asked again and again, for more than the 30 seconds after
    /// which a terminal of this app turns the icon orange.
    @Test func itIsNeverDisconnectedAndNeverOrange() async {
        let f = F()
        defer { f.tearDown() }
        let registry = await refreshed(f, [Self.child()])
        for asks in [true, true, false, false, true, false] {
            f.terminals([Self.child(asks: asks)])
            await f.clock.advance(by: .seconds(31))
            await registry.refresh(pins: ["aa11"])
            #expect(registry.summary() == .init(active: asks ? 1 : 0, needsYou: asks ? 1 : 0, tint: asks ? .accent : .plain, disconnected: 0))
            #expect(registry.listed().map(\.isDisconnected) == [false])
            #expect(registry.disconnectedNewestFirst().isEmpty)
            #expect(registry.dropped.isEmpty)
            #expect(registry.dropTasks.isEmpty)
        }
        registry.stop()
    }

    @Test func anotherKeysTerminalWithAParentIsNotPromoted() async {
        let f = F()
        defer { f.tearDown() }
        let registry = await refreshed(f, [Self.child(mine: false)])
        #expect(registry.listed().map(\.group) == [.other])
        #expect(registry.summary() == .init(active: 0, needsYou: 0, tint: .plain))
        #expect(registry.pollablePins().isEmpty)
        registry.stop()
    }

    @Test func itIsNotRememberedAsOwn() async {
        let f = F()
        defer { f.tearDown() }
        let registry = await refreshed(f, [Self.child()])
        #expect(registry.own.isEmpty)
        f.terminals([Self.child(state: .exited(code: 1))])
        await registry.refresh(pins: ["aa11"])
        #expect(registry.own.isEmpty)
        #expect(registry.listed().map(\.group) == [.other])
        #expect(registry.summary().tint == .plain)
        registry.stop()
    }

    @Test func nothingIsPromotedBeforeTheKeyIsKnown() async {
        let f = F()
        defer { f.tearDown() }
        f.calls.answer("device", pin: "aa11", with: .failure(.noAddress(pin: "aa11")))
        f.terminals([Self.child()])
        let registry = f.registry()
        await registry.refresh(pins: ["aa11"])
        #expect(registry.listed().map(\.group) == [.other])
        #expect(registry.summary().tint == .plain)
        #expect(registry.pollablePins().isEmpty)
        f.device()
        await registry.refresh(pins: ["aa11"])
        #expect(registry.summary().tint == .accent)
        registry.stop()
    }

    /// Also while it doesn't ask: nothing else would notice a new question.
    @Test func itsServerIsPolledWithoutATabOrAnOwnTerminal() async {
        let f = F(servers: [F.gordon, F.joe])
        defer { f.tearDown() }
        let registry = await refreshed(f, [Self.child(asks: false)])
        #expect(registry.pollablePins() == ["aa11"])
        #expect(registry.summary().tint == .plain)
        #expect(await f.clock.waitForSleepers(1))
        f.terminals([Self.child()])
        await f.clock.advance(by: .seconds(60))
        #expect(await f.clock.waitForSleepers(1), "the poll has asked and waits again")
        #expect(registry.summary().tint == .accent)
        f.terminals([Self.child(asks: false)])
        await f.clock.advance(by: .seconds(60))
        #expect(await f.clock.waitForSleepers(1))
        #expect(registry.summary().tint == .plain)
        #expect(f.terminalCalls(pin: "bb22") == 0)
        registry.stop()
    }

    @Test func thePollEndsWhenItEnds() async throws {
        let f = F()
        defer { f.tearDown() }
        let registry = await refreshed(f, [Self.child()])
        let poll = try #require(registry.pollTask)
        #expect(await f.clock.waitForSleepers(1))
        f.terminals([Self.child(state: .exited(code: 0))])
        await f.clock.advance(by: .seconds(60))
        #expect(await awaitTaskBounded(poll))
        #expect(registry.pollTask == nil)
        #expect(registry.summary().tint == .plain)
        registry.stop()
    }

    @Test func itsLabelsAreNotGiven() async {
        let f = F()
        defer { f.tearDown() }
        let registry = await refreshed(f, [Self.child()])
        #expect(registry.snapshots["aa11"]?.terminals.first?.labels.count == 2)
        #expect(registry.placementLabels(pin: "aa11", terminalID: "t2") == [:])
        registry.stop()
    }
}

/// The icon, the poll and Forget All Ended for agents that a program in one of
/// this Mac's remote terminals started and named (#1311).
@MainActor
struct RemoteTerminalNamedAgentRegistryTests {
    private typealias F = RemoteRegistryFixture
    private typealias A = RemoteNamedAgentTests

    private func refreshed(_ f: F, _ list: [TerminalInfo]) async -> RemoteTerminalRegistry {
        f.device()
        f.terminals(list)
        let registry = f.registry()
        await registry.refresh(pins: ["aa11"])
        return registry
    }

    @Test func aRunningAgentKeepsTheIcon() async {
        let f = F()
        defer { f.tearDown() }
        let registry = await refreshed(f, [A.agent()])
        #expect(registry.summary() == .init(active: 1, needsYou: 0, tint: .plain, disconnected: 0))
        #expect(registry.pollablePins() == ["aa11"])
        registry.stop()
    }

    @Test func anEndedAgentDoesNot() async {
        let f = F()
        defer { f.tearDown() }
        let registry = await refreshed(f, [A.agent(state: .exited(code: 0), attention: TerminalAttention(level: .question))])
        #expect(registry.listed().map(\.needsYou) == [false])
        #expect(registry.summary() == .init(active: 0, needsYou: 0, tint: .plain, disconnected: 0))
        #expect(registry.pollablePins().isEmpty)
        registry.stop()
    }

    /// Also with a Tab here, and with a question it no longer asks.
    @Test(arguments: [true, false])
    func aFailedAgentDoesNotColorTheIcon(hasTab: Bool) async {
        let f = F()
        defer { f.tearDown() }
        if hasTab { f.openTabs = [OpenRemoteTab(pin: "aa11", terminalID: "a1", tabID: UUID(), isController: true)] }
        let registry = await refreshed(f, [A.agent()])
        f.terminals([A.agent(state: .exited(code: 129), attention: TerminalAttention(level: .question))])
        await registry.refresh(pins: ["aa11"])
        #expect(registry.summary() == .init(active: hasTab ? 1 : 0, needsYou: 0, tint: .plain, disconnected: 0))
        registry.stop()
    }

    /// Its server is asked for more than the 30 seconds after which a terminal
    /// of this app turns the icon orange.
    @Test func anAgentIsNeverOwnDroppedOrRemembered() async {
        let f = F()
        defer { f.tearDown() }
        let registry = await refreshed(f, [A.agent()])
        for _ in 0..<3 {
            await f.clock.advance(by: .seconds(31))
            await registry.refresh(pins: ["aa11"])
        }
        f.terminals([A.agent(state: .exited(code: 1))])
        await registry.refresh(pins: ["aa11"])
        #expect(registry.own.isEmpty)
        #expect(registry.dropped.isEmpty)
        #expect(registry.dropTasks.isEmpty)
        #expect(registry.disconnectedNewestFirst().isEmpty)
        registry.stop()
    }

    @Test func forgetAllEndedLeavesAgents() async {
        let f = F()
        defer { f.tearDown() }
        let registry = await refreshed(f, [F.terminal("t1"), A.agent()])
        f.terminals([F.terminal("t1", state: .exited(code: 0)), A.agent(state: .exited(code: 0))])
        await registry.refresh(pins: ["aa11"])
        await registry.forgetAllEnded()
        #expect(f.calls.calls.filter { $0.kind == "forget" } == [.forget(GatewayServerTarget(pin: "aa11"), id: "t1")])
        registry.stop()
    }
}

/// What tells the Tabs that their server is back (#1281).
@MainActor
struct RemoteServerAnswerTests {
    private typealias F = RemoteRegistryFixture

    private nonisolated static let lost = GatewayCallError.transport(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost, message: "refused")
    nonisolated static let account = AccountRequirements(issuer: "https://id.example.test", audience: "belfry-test", recentSignInSeconds: 600)
    private nonisolated static let signIn = GatewayCallError.signInRequired(GatewaySignInNeeded(account: account, serverName: "gordon", recent: false, appUnavailable: false))

    private final class Answers {
        var pins: [String] = []
    }

    private func registry(_ f: F) -> (RemoteTerminalRegistry, Answers) {
        let registry = f.registry()
        let answers = Answers()
        registry.onAnswered = { answers.pins.append($0) }
        return (registry, answers)
    }

    @Test func aListIsAnAnswer() async {
        let f = F()
        defer { f.tearDown() }
        let (registry, answers) = registry(f)
        f.device()
        f.terminals([])
        await registry.refresh(pins: ["aa11"])
        #expect(answers.pins == ["aa11"])
        registry.stop()
    }

    @Test func aRefusalFromTheServerIsAnAnswer() async {
        let f = F()
        defer { f.tearDown() }
        let (registry, answers) = registry(f)
        f.calls.answer("terminals", pin: "aa11", with: .failure(.belfry(.http(status: 403, message: "not permitted"))))
        await registry.refresh(pins: ["aa11"])
        #expect(answers.pins == ["aa11"])
        registry.stop()
    }

    @Test(arguments: [lost, .gatewayUnavailable(reason: "closed"), .noAddress(pin: "aa11"), signIn])
    func aLostConnectionIsNoAnswer(_ error: GatewayCallError) async {
        let f = F()
        defer { f.tearDown() }
        let (registry, answers) = registry(f)
        f.calls.answer("terminals", pin: "aa11", with: .failure(error))
        await registry.refresh(pins: ["aa11"])
        #expect(answers.pins.isEmpty)
        #expect(!f.calls.calls.contains { $0.kind == "info" })
        registry.stop()
    }

    @Test func aSilentServerDoesNotHoldUpAnothersAnswer() async throws {
        let f = F(servers: [F.gordon, F.joe])
        defer { f.tearDown() }
        let held = HeldListCalls(f.calls, pin: "aa11")
        f.heldCalls = held
        f.terminals([])
        f.terminals([], pin: "bb22")
        let registry = f.registry()
        let answered = AsyncMailbox<String>()
        registry.onAnswered = { answered.put($0) }
        let refresh = Task { await registry.refresh(pins: ["aa11", "bb22"]) }
        #expect(await held.asked.next() == true)
        #expect(await answered.next() == "bb22")
        #expect(registry.snapshots.isEmpty, "the other server's list is still out")
        held.release.put(true)
        #expect(await answered.next() == "aa11")
        await awaitTaskBounded(refresh)
        registry.stop()
    }

    /// Without a sign-in the list request never leaves this Mac.
    @Test(arguments: [true, false])
    func aMissingSignInAsksForInfoOnlyWhileATabWaits(isBack: Bool) async {
        let f = F(servers: [F.gordon, F.joe])
        defer { f.tearDown() }
        let (registry, answers) = registry(f)
        for pin in ["aa11", "bb22"] {
            f.calls.answer("terminals", pin: pin, with: .failure(Self.signIn))
            let info = ServerInfo(name: "gordon", serverVersion: "1", keyHash: pin, capabilities: [])
            f.calls.answer("info", pin: pin, with: isBack ? .success(.info(info)) : .failure(Self.lost))
        }
        f.waitingPins = ["aa11"]
        await registry.refresh(pins: ["aa11", "bb22"])
        #expect(answers.pins == (isBack ? ["aa11"] : []))
        #expect(f.calls.calls.filter { $0.kind == "info" }.map { $0.target?.pin } == ["aa11"])
        #expect(registry.snapshots["aa11"]?.status == .signInRequired)
        registry.stop()
    }

    /// Such as a Project's Tab before its first terminal.
    @Test func aParkedTabWithoutATerminalIsPolled() async throws {
        let f = F(servers: [F.gordon, F.joe])
        defer { f.tearDown() }
        let (registry, answers) = registry(f)
        f.calls.answer("terminals", pin: "aa11", with: .failure(Self.lost))
        registry.startPollIfNeeded()
        #expect(registry.pollTask == nil)
        f.waitingPins = ["aa11"]
        registry.startPollIfNeeded()
        #expect(registry.pollablePins() == ["aa11"])
        try #require(await f.clock.waitForSleepers(1))
        #expect(await f.clock.advance(by: .seconds(60)) == 1)
        try #require(await f.clock.waitForSleepers(1))
        #expect(answers.pins.isEmpty)
        f.terminals([])
        #expect(await f.clock.advance(by: .seconds(60)) == 1)
        try #require(await f.clock.waitForSleepers(1))
        #expect(answers.pins == ["aa11"])
        #expect(f.terminalCalls(pin: "bb22") == 0)
        // The Tab is back: the poll ends by itself.
        f.waitingPins = []
        let poll = registry.pollTask
        #expect(await f.clock.advance(by: .seconds(60)) == 1)
        await awaitTaskBounded(poll)
        #expect(registry.pollTask == nil)
        registry.stop()
    }
}

/// A list counts whenever it comes, also one that nobody asked for (#1317).
@MainActor
struct RemoteTerminalUnaskedListTests {
    private typealias F = RemoteRegistryFixture
    private static let lostAt = Date(timeIntervalSince1970: 1_700_000_123)

    /// t1 and t2 run and were listed, on a server that says what became of a terminal.
    private func listed(_ f: F, _ list: [TerminalInfo] = [F.terminal("t1"), F.terminal("t2")]) async -> RemoteTerminalRegistry {
        f.capabilities = ["aa11": [ServerCapability.terminalStatus]]
        f.device()
        f.terminals(list)
        let registry = f.registry()
        await registry.refresh(pins: ["aa11"])
        return registry
    }

    /// Time passes, but no wait of the registry's ends: it asks nothing by itself.
    private func pass(_ f: F, _ seconds: TimeInterval) { f.clock.setWallClock(f.clock.now.addingTimeInterval(seconds)) }

    private func ids(_ registry: RemoteTerminalRegistry) -> [String] { registry.listed().map(\.terminal.id).sorted() }

    private func saved(_ f: F) throws -> [RemoteTerminalRegistry.OwnRemoteTerminal] {
        let data = try #require(f.defaults.data(forKey: SettingsPreference.remoteOwnTerminalsKey))
        return try JSONDecoder().decode([String: [RemoteTerminalRegistry.OwnRemoteTerminal]].self, from: data)["aa11"] ?? []
    }

    private static func printed(_ id: String, at time: TimeInterval, title: String = "zsh") -> TerminalInfo {
        var terminal = F.terminal(id)
        terminal.lastOutputAt = Date(timeIntervalSince1970: time)
        terminal.title = title
        return terminal
    }

    // MARK: - Terminals of ours that it leaves out

    @Test func aListCountsBeforeTheMissingOnesAreKnown() async throws {
        let f = F()
        defer { f.tearDown() }
        let registry = await listed(f)
        let held = HeldListCalls(f.calls, kind: "terminalStatuses")
        f.heldCalls = held
        f.statuses([F.lost("t1", endedAt: Self.lostAt)])
        f.terminals([F.terminal("t2"), F.terminal("t3")])
        let refresh = Task { await registry.refresh(pins: ["aa11"]) }
        try #require(await held.asked.next() != nil)
        #expect(ids(registry) == ["t1", "t2", "t3"], "the new one is there, and t1 isn't gone")
        #expect(registry.summary() == .init(active: 3, needsYou: 0, tint: .plain, disconnected: 3))
        held.release.put(true)
        #expect(await awaitTaskBounded(refresh))
        #expect(registry.listed().first { $0.terminal.id == "t1" }?.lostAt == Self.lostAt)
        registry.stop()
    }

    @Test(arguments: [TerminalLifecycle.lost, .unknown, .running])
    func aMissingOneIsKeptUntilTheServerSays(_ state: TerminalLifecycle) async throws {
        let f = F()
        defer { f.tearDown() }
        let registry = await listed(f)
        let held = HeldListCalls(f.calls, kind: "terminalStatuses")
        f.heldCalls = held
        f.statuses([state == .lost ? F.lost("t1", endedAt: Self.lostAt) : TerminalRecordStatus(id: "t1", state: state)])
        registry.take([F.terminal("t2")], pin: "aa11")
        let question = try #require(registry.missingTasks["aa11"])
        try #require(await held.asked.next() != nil)
        for _ in 0..<2 {
            let entry = registry.listed().first { $0.terminal.id == "t1" }
            #expect(entry?.isStale == false && entry?.isDisconnected == true && entry?.lostAt == nil)
            #expect(registry.own["aa11"]?.map(\.id).sorted() == ["t1", "t2"])
            registry.take([F.terminal("t2")], pin: "aa11")
        }
        held.release.put(true)
        #expect(await awaitTaskBounded(question))
        #expect(registry.missingTasks.isEmpty)
        #expect(registry.own["aa11"]?.map(\.id).sorted() == (state == .unknown ? ["t2"] : ["t1", "t2"]))
        #expect(registry.listed().first { $0.terminal.id == "t1" }?.lostAt == (state == .lost ? Self.lostAt : nil))
        #expect(ids(registry) == (state == .unknown ? ["t2"] : ["t1", "t2"]), "one that runs is missing only in an older list")
        #expect(registry.snapshots["aa11"]?.held.map(\.terminal.id) == (state == .running ? ["t1"] : []))
        registry.stop()
    }

    /// Its row and the icon stay as they are until the server says.
    @Test func withoutAnAnswerItKeepsItsRow() async throws {
        let f = F()
        defer { f.tearDown() }
        let registry = await listed(f)
        pass(f, 30)
        await registry.refresh(pins: ["aa11"])
        #expect(registry.dropped == ["aa11": ["t1", "t2"]])
        let before = registry.summary()
        f.calls.answer("terminalStatuses", pin: "aa11", with: .failure(.noAddress(pin: "aa11")))
        f.terminals([F.terminal("t2")])
        for _ in 0..<2 {
            await registry.refresh(pins: ["aa11"])
            #expect(ids(registry) == ["t1", "t2"] && registry.summary() == before)
        }
        #expect(f.statusCalls().count == 2)
        f.statuses([.unknown("t1")])
        await registry.refresh(pins: ["aa11"])
        #expect(ids(registry) == ["t2"] && registry.own["aa11"]?.map(\.id) == ["t2"])
        #expect(registry.dropped == ["aa11": ["t2"]])
        registry.stop()
    }

    /// The list closes while the server is asked about a missing terminal.
    @Test func anAgentIsWatchedThoughTheListClosed() async throws {
        let f = F()
        defer { f.tearDown() }
        let registry = await listed(f, [F.terminal("t1", state: .exited(code: 0))])
        #expect(registry.pollTask == nil)
        let held = HeldListCalls(f.calls, kind: "terminalStatuses")
        f.heldCalls = held
        f.statuses([.unknown("t1")])
        f.terminals([F.terminal("a1", client: "dumont", parent: "t9")])
        let open = Task { await registry.refreshWhileOpen() }
        try #require(await held.asked.next() != nil)
        open.cancel()
        held.release.put(true)
        #expect(await awaitTaskBounded(open))
        #expect(registry.pollablePins() == ["aa11"] && registry.pollTask != nil)
        registry.stop()
    }

    /// Its answer is about a list that isn't the newest any more.
    @Test func oneThatIsListedAgainIsNotLost() async throws {
        let f = F()
        defer { f.tearDown() }
        let registry = await listed(f)
        let held = HeldListCalls(f.calls, kind: "terminalStatuses")
        f.heldCalls = held
        f.statuses([F.lost("t1", endedAt: Self.lostAt)])
        registry.take([F.terminal("t2")], pin: "aa11")
        let question = try #require(registry.missingTasks["aa11"])
        try #require(await held.asked.next() != nil)
        registry.take([F.terminal("t1"), F.terminal("t2")], pin: "aa11")
        held.release.put(true)
        #expect(await awaitTaskBounded(question))
        #expect(registry.own["aa11"]?.allSatisfy { $0.wasRunning && $0.lostAt == nil } == true)
        #expect(ids(registry) == ["t1", "t2"] && registry.listed().allSatisfy { $0.lostAt == nil })
        registry.stop()
    }

    @Test func aRememberedOneStaysUntilTheServerSays() async throws {
        let f = F()
        defer { f.tearDown() }
        let first = await listed(f)
        first.stop()
        let held = HeldListCalls(f.calls, kind: "terminalStatuses")
        f.heldCalls = held
        f.statuses([F.lost("t1", endedAt: Self.lostAt)])
        let next = f.registry()
        next.take([F.terminal("t2")], pin: "aa11")
        let question = try #require(next.missingTasks["aa11"])
        try #require(await held.asked.next() != nil)
        #expect(next.listed().first { $0.terminal.id == "t1" }?.isStale == true, "as before the server's first answer")
        #expect(next.listed().first { $0.terminal.id == "t2" }?.isStale == false)
        held.release.put(true)
        #expect(await awaitTaskBounded(question))
        #expect(next.listed().first { $0.terminal.id == "t1" }?.lostAt == Self.lostAt)
        next.stop()
    }

    @Test func theSameMissingOneIsAskedOnceAMinute() async throws {
        let f = F()
        defer { f.tearDown() }
        let registry = await listed(f, [F.terminal("t1"), F.terminal("t2"), F.terminal("t3")])
        f.calls.answer("terminalStatuses", pin: "aa11", with: .failure(.noAddress(pin: "aa11")))
        func take(_ list: [TerminalInfo]) async {
            registry.take(list, pin: "aa11")
            await awaitTaskBounded(registry.missingTasks["aa11"])
        }
        for _ in 0..<5 { await take([F.terminal("t2"), F.terminal("t3")]) }
        #expect(f.statusCalls().count == 1)
        await take([F.terminal("t3")])
        #expect(f.statusCalls().last == .terminalStatuses(GatewayServerTarget(pin: "aa11"), ids: ["t2", "t1"])
            || f.statusCalls().last == .terminalStatuses(GatewayServerTarget(pin: "aa11"), ids: ["t1", "t2"]), "another one is missing")
        #expect(f.statusCalls().count == 2)
        pass(f, 59)
        await take([F.terminal("t3")])
        #expect(f.statusCalls().count == 2)
        pass(f, 1)
        await take([F.terminal("t3")])
        #expect(f.statusCalls().count == 3)
        #expect(registry.own["aa11"]?.map(\.id).sorted() == ["t1", "t2", "t3"], "never gone without an answer")
        registry.stop()
    }

    // MARK: - The toolbar icon

    @Test func theIconDoesNotFlickerWhileTheServerIsAsked() async throws {
        let f = F()
        defer { f.tearDown() }
        f.accounted = ["t2"]
        let registry = await listed(f)
        pass(f, 30)
        registry.take([F.terminal("t1"), F.terminal("t2")], pin: "aa11")
        #expect(registry.dropped == ["aa11": ["t1"]])
        let before = registry.summary()
        #expect(before.tint == .warning)
        let held = HeldListCalls(f.calls, kind: "terminalStatuses")
        f.heldCalls = held
        f.statuses([F.lost("t1", endedAt: Self.lostAt), F.lost("t2", endedAt: Self.lostAt)])
        f.accounted = []
        registry.take([], pin: "aa11")
        let question = try #require(registry.missingTasks["aa11"])
        try #require(await held.asked.next() != nil)
        #expect(registry.summary() == before)
        #expect(registry.dropped == ["aa11": ["t1"]], "t2 doesn't begin to count")
        held.release.put(true)
        #expect(await awaitTaskBounded(question))
        #expect(registry.summary().tint == .plain && registry.dropped.isEmpty)
        registry.stop()
    }

    // MARK: - Paces

    @Test func outputAloneIsSavedOnceAMinute() async throws {
        let f = F()
        defer { f.tearDown() }
        let registry = await listed(f, [Self.printed("t1", at: 1)])
        #expect(try saved(f).first?.lastOutputAt == Date(timeIntervalSince1970: 1))
        for second in 2...6 { registry.take([Self.printed("t1", at: Double(second), title: "zsh \(second)")], pin: "aa11") }
        #expect(registry.own["aa11"]?.first?.name == "zsh 6")
        #expect(try saved(f).first?.lastOutputAt == Date(timeIntervalSince1970: 1))
        #expect(try saved(f).first?.name == "zsh")
        pass(f, 60)
        // The same list again: what waited is saved.
        registry.take([Self.printed("t1", at: 6, title: "zsh 6")], pin: "aa11")
        #expect(try saved(f) == registry.own["aa11"])
        registry.take([Self.printed("t1", at: 7)], pin: "aa11")
        #expect(try saved(f) != registry.own["aa11"])
        registry.stop()
        #expect(try saved(f).first?.lastOutputAt == Date(timeIntervalSince1970: 7))
    }

    @Test func anEndOrANameIsSavedAtOnce() async throws {
        let f = F()
        defer { f.tearDown() }
        let registry = await listed(f, [Self.printed("t1", at: 1)])
        var named = Self.printed("t1", at: 2)
        named.description = "deploy"
        registry.take([named], pin: "aa11")
        #expect(try saved(f).first?.name == "deploy")
        named.state = .exited(code: 3)
        registry.take([named], pin: "aa11")
        #expect(try saved(f).first?.exitCode == 3)
        registry.stop()
    }

    @Test func waitingTabsTryOnceAMinuteHoweverManyLists() async {
        let f = F()
        defer { f.tearDown() }
        f.terminals([])
        let registry = f.registry()
        var answered = 0, refreshed = 0, listed = 0
        registry.onAnswered = { _ in answered += 1 }
        registry.onRefreshed = { _ in refreshed += 1 }
        registry.onListed = { _ in listed += 1 }
        for _ in 0..<10 { registry.take([], pin: "aa11") }
        #expect((answered, refreshed, listed) == (1, 1, 9))
        pass(f, 60)
        for _ in 0..<10 { registry.take([], pin: "aa11") }
        #expect((answered, refreshed, listed) == (2, 2, 18))
        await registry.refresh(pins: ["aa11"])
        registry.take([], pin: "aa11")
        #expect((answered, refreshed, listed) == (3, 3, 19), "a refresh always counts")
        f.calls.answer("terminals", pin: "aa11", with: .failure(.noAddress(pin: "aa11")))
        await registry.refresh(pins: ["aa11"])
        registry.take([], pin: "aa11")
        #expect((answered, refreshed, listed) == (4, 5, 19), "so does the first list of a server that was away")
        registry.stop()
    }

    @Test func rowsKeepTheirPlacesForFifteenSeconds() async {
        let f = F()
        defer { f.tearDown() }
        let registry = await listed(f, [Self.printed("t1", at: 2), Self.printed("t2", at: 1)])
        func order() -> [String] { registry.listed().map(\.terminal.id) }
        #expect(order() == ["t1", "t2"])
        registry.take([Self.printed("t1", at: 2), Self.printed("t2", at: 9), Self.printed("t3", at: 5)], pin: "aa11")
        #expect(order() == ["t3", "t1", "t2"])
        pass(f, 15)
        registry.take([Self.printed("t1", at: 2), Self.printed("t2", at: 9), Self.printed("t3", at: 5)], pin: "aa11")
        #expect(order() == ["t2", "t3", "t1"])
        registry.stop()
    }

    // MARK: - When it doesn't count

    @Test func aListForNobodyDoesNothing() async {
        let f = F()
        defer { f.tearDown() }
        let registry = f.registry()
        registry.take([F.terminal("t1")], pin: "bb22")
        f.gate = false
        registry.take([F.terminal("t1")], pin: "aa11")
        #expect(registry.snapshots.isEmpty && registry.own.isEmpty && registry.pollTask == nil && f.calls.calls.isEmpty)
    }

    @Test func closingTheGateEndsTheQuestion() async throws {
        let f = F()
        defer { f.tearDown() }
        let registry = await listed(f)
        let held = HeldListCalls(f.calls, kind: "terminalStatuses")
        f.heldCalls = held
        f.statuses([.unknown("t1")])
        registry.take([F.terminal("t2")], pin: "aa11")
        let question = try #require(registry.missingTasks["aa11"])
        try #require(await held.asked.next() != nil)
        f.gate = false
        registry.stop()
        held.release.put(true)
        #expect(await awaitTaskBounded(question))
        #expect(registry.missingTasks.isEmpty)
        #expect(registry.own["aa11"]?.map(\.id).sorted() == ["t1", "t2"])
        #expect(f.clock.pendingCount == 0)
    }
}
