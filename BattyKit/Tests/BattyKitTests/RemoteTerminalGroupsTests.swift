// RemoteTerminalGroupsTests.swift

@testable import BattyKit
import BelfryProtocol
import Foundation
import Testing

struct RemoteTerminalGroupsTests {
    private static func terminal(state: TerminalState = .running, attention: AttentionLevel = .none, purpose: TerminalPurpose = .interactive) -> TerminalInfo {
        TerminalInfo(id: "t", title: "zsh", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24, state: state,
                     attention: TerminalAttention(level: attention), purpose: purpose)
    }

    @Test func openTabIsGroupOne() {
        #expect(RemoteTerminalGroups.classify(Self.terminal(), mine: false, openHere: true, endedUnseen: false) == .openHere)
    }

    @Test func ownRunningWithoutTabIsGroupTwo() {
        #expect(RemoteTerminalGroups.classify(Self.terminal(), mine: true, openHere: false, endedUnseen: false) == .startedHere)
    }

    @Test func ownEndedUnseenIsGroupThree() {
        let ended = Self.terminal(state: .exited(code: 0))
        #expect(RemoteTerminalGroups.classify(ended, mine: true, openHere: false, endedUnseen: true) == .endedUnseen)
        #expect(RemoteTerminalGroups.classify(ended, mine: true, openHere: false, endedUnseen: false) == .other)
    }

    @Test func othersTerminalIsGroupFourAndNotActive() {
        let group = RemoteTerminalGroups.classify(Self.terminal(), mine: false, openHere: false, endedUnseen: false)
        #expect(group == .other)
        #expect(!group.isActive)
    }

    @Test func onlyAPromotedRunningOneCountsAsStartedHere() {
        let asking = Self.terminal(attention: .question)
        #expect(RemoteTerminalGroups.classify(asking, mine: false, openHere: false, endedUnseen: false) == .other)
        #expect(RemoteTerminalGroups.classify(asking, mine: false, openHere: false, endedUnseen: false, isPromoted: true) == .startedHere)
        #expect(RemoteTerminalGroups.classify(Self.terminal(state: .exited(code: 0), attention: .question), mine: false, openHere: false, endedUnseen: false, isPromoted: true) == .other)
    }

    @Test func visibilityNeedsGateAndActivity() {
        #expect(!RemoteTerminalsToolbarVisibility.isVisible(gateOpen: false, activeCount: 3, alwaysShow: true, forcedOpen: true))
        #expect(!RemoteTerminalsToolbarVisibility.isVisible(gateOpen: true, activeCount: 0, alwaysShow: false, forcedOpen: false))
        #expect(RemoteTerminalsToolbarVisibility.isVisible(gateOpen: true, activeCount: 1, alwaysShow: false, forcedOpen: false))
    }

    @Test func alwaysShowShowsWithNothingActive() {
        #expect(RemoteTerminalsToolbarVisibility.isVisible(gateOpen: true, activeCount: 0, alwaysShow: true, forcedOpen: false))
    }

    @Test func forcedOpenShowsWhileShown() {
        #expect(RemoteTerminalsToolbarVisibility.isVisible(gateOpen: true, activeCount: 0, alwaysShow: false, forcedOpen: true))
    }

    @Test func accessibilityValueCountsNeedsYou() {
        #expect(RemoteTerminalGroups.accessibilityValue(active: 3, needsYou: 1) == "3 active, 1 needs you")
        #expect(RemoteTerminalGroups.accessibilityValue(active: 3, needsYou: 0) == "3 active")
    }

    @Test func accessibilityValueCountsDisconnected() {
        #expect(RemoteTerminalGroups.accessibilityValue(active: 3, needsYou: 0, disconnected: 2) == "3 active, 2 disconnected")
        #expect(RemoteTerminalGroups.accessibilityValue(active: 3, needsYou: 1, disconnected: 2) == "3 active, 1 needs you, 2 disconnected")
    }

    @Test func accentOnAttentionOrAgentNonZeroExit() {
        #expect(RemoteTerminalGroups.tint(needsYou: 0, agentFailed: false, hasDropped: false) == .plain)
        #expect(RemoteTerminalGroups.tint(needsYou: 0, agentFailed: false, hasDropped: true) == .warning)
        for hasDropped in [false, true] {
            #expect(RemoteTerminalGroups.tint(needsYou: 1, agentFailed: false, hasDropped: hasDropped) == .accent)
            #expect(RemoteTerminalGroups.tint(needsYou: 0, agentFailed: true, hasDropped: hasDropped) == .accent)
        }
    }
}

/// Section and place, as "section.place".
@MainActor
private func place(_ entry: RemoteTerminalRegistry.Listed?) -> String? {
    entry.map { "\($0.section).\($0.place)" }
}

/// Which of the list's two sections a terminal is in, and where in it.
@MainActor
struct RemoteTerminalSectionTests {
    private typealias F = RemoteRegistryFixture
    private typealias A = RemoteNamedAgentTests

    private func listed(_ f: F, _ lists: [String: [TerminalInfo]]) async -> [String: RemoteTerminalRegistry.Listed] {
        for pin in f.servers.map(\.pin) {
            f.device(pin: pin)
            f.terminals(lists[pin] ?? [], pin: pin)
        }
        let registry = f.registry()
        await registry.refresh(pins: f.servers.map(\.pin))
        defer { registry.stop() }
        return Dictionary(uniqueKeysWithValues: registry.listed().map { ("\($0.server.pin)/\($0.terminal.id)", $0) })
    }

    private static func terminal(_ id: String, mine: Bool = true, controller: String? = nil, state: TerminalState = .running) -> TerminalInfo {
        RemoteRegistryFixture.terminal(id, mine: mine, state: state, controller: controller)
    }

    /// Each one without a Tab and with one.
    @Test func aTabHereDecidesTheSection() async {
        let ended = TerminalState.exited(code: 0)
        let list: [(TerminalInfo, String)] = [
            (Self.terminal("free"), "running"), (Self.terminal("held", controller: "Joe's Mac"), "running"),
            (Self.terminal("ended", state: ended), "ended"), (Self.terminal("odd", state: .unknown("paused")), "running"),
            (Self.terminal("theirs", mine: false), "running"), (Self.terminal("theirs-ended", mine: false, state: ended), "ended"),
            (A.agent("agent"), "running"), (A.agent("agent-ended", state: ended, created: -999_999, ended: -888_888), "ended"),
        ]
        for hasTab in [false, true] {
            let f = F()
            defer { f.tearDown() }
            if hasTab { f.openTabs = list.map { OpenRemoteTab(pin: "aa11", terminalID: $0.0.id, tabID: UUID(), isController: false) } }
            let entries = await listed(f, ["aa11": list.map(\.0)])
            #expect(entries.count == list.count)
            for (terminal, expected) in list {
                #expect(place(entries["aa11/\(terminal.id)"]) == (hasTab ? "connected." : "disconnected.") + expected, "\(terminal.id)")
            }
        }
    }

    /// Before its server answers a remembered one is listed too.
    @Test func aRememberedTerminalIsDisconnected() async {
        let f = F()
        defer { f.tearDown() }
        _ = await listed(f, ["aa11": [Self.terminal("t1")]])
        let next = f.registry()
        next.start()
        #expect(next.listed().map(place) == ["disconnected.running"])
        #expect(next.listed().map(\.isStale) == [true])
        await awaitTaskBounded(next.launchTask)
        next.stop()
    }

    @Test func everyTerminalIsInOneSectionOnEveryServer() async {
        let f = F(servers: [F.gordon, F.joe])
        defer { f.tearDown() }
        f.openTabs = [OpenRemoteTab(pin: "bb22", terminalID: "same", tabID: UUID(), isController: true)]
        let list = [Self.terminal("same"), Self.terminal("theirs", mine: false)]
        let entries = await listed(f, ["aa11": list, "bb22": list])
        #expect(entries.mapValues(\.section) == ["aa11/same": .disconnected, "aa11/theirs": .disconnected, "bb22/same": .connected, "bb22/theirs": .disconnected])
    }

    @Test func aTerminalThatAsksNeedsTheUserWhoeverStartedIt() async {
        let f = F()
        defer { f.tearDown() }
        var mine = Self.terminal("mine"), theirs = Self.terminal("theirs", mine: false)
        for level in [AttentionLevel.question, .unknown("blocked")] {
            mine.attention = TerminalAttention(level: level)
            theirs.attention = mine.attention
            let entries = await listed(f, ["aa11": [mine, theirs, A.agent("agent", attention: mine.attention)]])
            #expect(entries.count == 3 && entries.values.allSatisfy { $0.place == .needsYou })
        }
    }

    /// The toolbar item counts an own one that ended while it asked, until its output
    /// was seen. Every other ended one asks for nothing.
    @Test func anEndedTerminalNeedsTheUserOnlyWhereTheIconCountsIt() async {
        let f = F()
        defer { f.tearDown() }
        let asks = TerminalAttention(level: .question)
        var own = Self.terminal("own"), theirs = Self.terminal("theirs", mine: false, state: .exited(code: 0))
        own.attention = asks
        theirs.attention = asks
        let registry = f.registry()
        defer { registry.stop() }
        f.device()
        f.terminals([own])
        await registry.refresh(pins: ["aa11"])
        own.state = .exited(code: 0)
        f.terminals([own, theirs, A.agent("agent", state: .exited(code: 0), attention: asks)])
        await registry.refresh(pins: ["aa11"])
        func needs() -> [String] { registry.listed().filter(\.needsYou).map(\.terminal.id) }
        #expect(needs() == ["own"])
        #expect(registry.summary().needsYou == 1)
        registry.noteShown(pin: "aa11", terminalID: "own")
        #expect(needs().isEmpty)
        #expect(registry.summary().needsYou == 0)
    }
}

/// Which rows offer Reconnect, judged by the registry through the shared
/// `RemoteTerminalOwnership.listsAsDisconnected` rule, which is narrower than
/// the Disconnected section.
@MainActor
struct RemoteTerminalDisconnectedGroupTests {
    private typealias F = RemoteRegistryFixture

    private static func terminal(_ id: String, client: String? = "batty", state: TerminalState = .running, controller: String? = nil,
                                 controlledBy: TerminalCreator? = nil, purpose: TerminalPurpose = .interactive) -> TerminalInfo {
        TerminalInfo(id: id, title: "zsh", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24, controller: controller,
                     controlledBy: controlledBy, state: state, creator: .device(name: "Batty", keyHash: F.me), client: client, purpose: purpose)
    }

    private func listed(_ f: F, _ list: [TerminalInfo]) async -> [String: RemoteTerminalRegistry.Listed] {
        let registry = f.registry()
        f.device()
        f.terminals(list)
        await registry.refresh(pins: ["aa11"])
        return Dictionary(uniqueKeysWithValues: registry.listed().map { ($0.terminal.id, $0) })
    }

    @Test func reconnectNeedsOwnRunningUncontrolledUnopened() async {
        let f = F()
        defer { f.tearDown() }
        f.openTabs = [OpenRemoteTab(pin: "aa11", terminalID: "tabbed", tabID: UUID(), isController: true)]
        let entries = await listed(f, [
            Self.terminal("free"),
            Self.terminal("tabbed"),
            Self.terminal("stale", controller: "Batty", controlledBy: .device(name: "Batty", keyHash: F.me)),
            Self.terminal("ended", state: .exited(code: 0)),
            Self.terminal("agora", client: "agora"),
        ])
        #expect(entries["free"]?.isDisconnected == true)
        #expect(entries["tabbed"]?.isDisconnected == false)
        #expect(entries.filter { $0.value.section == .connected }.map(\.key) == ["tabbed"])
        #expect(entries["stale"]?.isDisconnected == true, "this Mac's own stale control still counts")
        #expect(entries["ended"]?.isDisconnected == false)
        #expect(entries["agora"]?.isDisconnected == false)
    }

    @Test func anAgentWithoutControllerOffersNoReconnect() async {
        let f = F()
        defer { f.tearDown() }
        let entries = await listed(f, [Self.terminal("agent", controller: nil, purpose: .agent)])
        #expect(entries["agent"]?.isDisconnected == false)
    }

    @Test func ownControlledElsewhereOffersNoReconnect() async {
        let f = F()
        defer { f.tearDown() }
        let entries = await listed(f, [Self.terminal("held", controller: "Joe's Mac", controlledBy: .device(name: "Joe", keyHash: "dd44"))])
        #expect(entries["held"]?.isDisconnected == false)
    }

    @Test func disconnectedRowsAddNoAccent() async {
        let f = F()
        defer { f.tearDown() }
        let registry = f.registry()
        f.device()
        f.terminals([Self.terminal("a"), Self.terminal("b")])
        await registry.refresh(pins: ["aa11"])
        let summary = registry.summary()
        #expect(summary.disconnected == 2)
        #expect(summary.active == 2)
        #expect(summary.tint == .plain, "one answer isn't enough for a color")
    }
}

/// The toolbar item's whole visibility decision, gate included (#0851).
@MainActor
struct RemoteTerminalsToolbarItemVisibilityTests {
    private static let on = FeatureFlags(sharedProjectImages: false, remoteTerminals: true)
    private static let off = FeatureFlags(sharedProjectImages: false, remoteTerminals: false)
    private static let gordon = [RemoteServerRef(pin: "aa11", name: "gordon")]

    private final class Reads { var count = 0 }

    private func decide(flags: FeatureFlags = on, optIn: Bool = true, servers: [RemoteServerRef] = gordon,
                        alwaysShow: Bool = false, isShown: Bool = false, active: Int = 0, reads: Reads = Reads())
        -> RemoteTerminalRegistry.Summary? {
        RemoteTerminalsToolbarItem.visibleSummary(flags: flags, optIn: optIn, servers: servers, alwaysShow: alwaysShow, isShown: isShown) {
            reads.count += 1
            return RemoteTerminalRegistry.Summary(active: active, needsYou: 0, tint: .plain)
        }
    }

    @Test(arguments: [0, 1, 2])
    func toolbarItemHiddenWithGateClosedEvenWithAlwaysShowAndOpen(_ closedBy: Int) {
        let reads = Reads()
        let summary = decide(flags: closedBy == 0 ? Self.off : Self.on, optIn: closedBy != 1, servers: closedBy == 2 ? [] : Self.gordon,
                             alwaysShow: true, isShown: true, active: 3, reads: reads)
        #expect(summary == nil)
        #expect(reads.count == 0, "a closed gate never reads the registry")
    }

    @Test func toolbarItemShowsWithGateOpenAndSomethingActive() {
        #expect(decide(active: 1)?.active == 1)
        #expect(decide(active: 0) == nil)
        #expect(decide(alwaysShow: true, active: 0) != nil)
        #expect(decide(isShown: true, active: 0) != nil)
    }
}

/// A terminal that a program in one of this Mac's remote terminals started (#1235).
@MainActor
struct RemoteTerminalStartedFromMineGroupTests {
    private typealias F = RemoteRegistryFixture

    static func child(_ id: String = "t2", asks: Bool = true, mine: Bool = true, state: TerminalState = .running, kind: TerminalKind = .terminal,
                      parent: String? = "t1", client: String? = "belfry") -> TerminalInfo {
        var info = RemoteRegistryFixture.terminal(
            id, mine: mine, client: client, state: state,
            labels: [ProjectSlotRequest.projectLabel: "p1", ProjectSlotRequest.slotLabel: "0.0"], parent: parent)
        info.attention = TerminalAttention(level: asks ? .question : .none)
        info.kind = kind
        return info
    }

    /// Whether the toolbar item counts it, and its place in the list.
    private func listed(_ info: TerminalInfo) async throws -> [String] {
        let f = F()
        defer { f.tearDown() }
        let registry = f.registry()
        f.device()
        f.terminals([info])
        await registry.refresh(pins: ["aa11"])
        defer { registry.stop() }
        let entry = try #require(registry.listed().first)
        return [entry.group.isActive ? "counts" : "doesn't count", place(entry) ?? ""]
    }

    @Test(arguments: ["belfry", "batty", nil])
    func aTerminalWithAParentThatAsksIsFirstAndCounts(client: String?) async throws {
        #expect(try await listed(Self.child(client: client)) == ["counts", "disconnected.needsYou"])
    }

    @Test func withoutAParentItIsListedButDoesNotCount() async throws {
        #expect(try await listed(Self.child(parent: nil)) == ["doesn't count", "disconnected.needsYou"])
    }

    @Test func oneThatDoesNotAskIsNotPromoted() async throws {
        #expect(try await listed(Self.child(asks: false)) == ["doesn't count", "disconnected.running"])
    }

    @Test func anEndedOneIsNotPromoted() async throws {
        #expect(try await listed(Self.child(state: .exited(code: 1))) == ["doesn't count", "disconnected.ended"])
    }

    @Test func oneOfAnUnknownKindIsNotPromoted() async throws {
        #expect(try await listed(Self.child(kind: .unknown("canvas"))).first == "doesn't count")
        #expect(try await listed(Self.child(state: .unknown("paused"))).first == "doesn't count")
    }
}

/// Agents that a program in one of this Mac's remote terminals started and named (#1311).
@MainActor
struct RemoteTerminalNamedAgentGroupTests {
    private typealias F = RemoteRegistryFixture
    private typealias A = RemoteNamedAgentTests

    private func listed(_ list: [TerminalInfo]) async -> [RemoteTerminalRegistry.Listed] {
        let f = F()
        defer { f.tearDown() }
        f.device()
        f.terminals(list)
        let registry = f.registry()
        await registry.refresh(pins: ["aa11"])
        defer { registry.stop() }
        return registry.listed()
    }

    @Test func aRunningAgentCounts() async {
        var unknown = A.agent("odd", name: "Odd")
        unknown.kind = .unknown("canvas")
        let all = await listed([A.agent(), A.agent("plain", name: nil), A.agent("joe", mine: false), unknown])
        #expect(all.count == 4)
        #expect(all.filter(\.group.isActive).map(\.terminal.id) == ["a1"])
    }

    /// However long ago, and also when a new one has its name.
    @Test func anEndedAgentStaysListedAndAsksForNothing() async {
        let ended = A.agent("old", state: .exited(code: 1), created: -999_999, lastOutput: -888_888, attention: TerminalAttention(level: .question), ended: -888_888)
        let all = await listed([ended, A.agent("new", attention: TerminalAttention(level: .approval))])
        #expect(Dictionary(uniqueKeysWithValues: all.map { ($0.terminal.id, place($0)) }) == ["old": "disconnected.ended", "new": "disconnected.needsYou"])
    }
}
