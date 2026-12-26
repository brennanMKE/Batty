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

    @Test func agentPurposeGoesToAgents() {
        let agent = Self.terminal(purpose: .agent)
        #expect(RemoteTerminalGroups.popoverGroup(agent, group: .startedHere, showAll: false) == .agents)
        #expect(RemoteTerminalGroups.popoverGroup(Self.terminal(), group: .startedHere, showAll: false) == .running)
        #expect(RemoteTerminalGroups.popoverGroup(Self.terminal(state: .exited(code: 1)), group: .endedUnseen, showAll: false) == .ended)
    }

    @Test func needsYouBeatsAgents() {
        let agent = Self.terminal(attention: .approval, purpose: .agent)
        #expect(RemoteTerminalGroups.popoverGroup(agent, group: .startedHere, showAll: false) == .needsYou)
    }

    @Test func showAllAddsOthers() {
        #expect(RemoteTerminalGroups.popoverGroup(Self.terminal(), group: .other, showAll: false) == nil)
        #expect(RemoteTerminalGroups.popoverGroup(Self.terminal(), group: .other, showAll: true) == .others)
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

    @Test func needsYouBeatsDisconnected() {
        let asking = Self.terminal(attention: .question)
        #expect(RemoteTerminalGroups.popoverGroup(asking, group: .startedHere, showAll: false, disconnected: true) == .needsYou)
        #expect(RemoteTerminalGroups.popoverGroup(Self.terminal(), group: .startedHere, showAll: false, disconnected: true) == .disconnected)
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

/// The Disconnected group, judged by the registry through the shared
/// `RemoteTerminalOwnership.listsAsDisconnected` rule.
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

    private func group(_ entry: RemoteTerminalRegistry.Listed?, showAll: Bool = false) -> RemoteTerminalPopoverGroup? {
        guard let entry else { return nil }
        return RemoteTerminalGroups.popoverGroup(entry.terminal, group: entry.group, showAll: showAll, disconnected: entry.isDisconnected)
    }

    @Test func disconnectedGroupNeedsOwnRunningUncontrolledUnopened() async {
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
        #expect(group(entries["free"]) == .disconnected)
        #expect(entries["tabbed"]?.isDisconnected == false)
        #expect(group(entries["tabbed"]) == .running)
        #expect(entries["stale"]?.isDisconnected == true, "this Mac's own stale control still counts")
        #expect(group(entries["stale"]) == .disconnected)
        #expect(entries["ended"]?.isDisconnected == false)
        #expect(entries["agora"]?.isDisconnected == false)
        #expect(group(entries["agora"]) == nil)
        #expect(group(entries["agora"], showAll: true) == .others)
    }

    @Test func agentWithoutControllerStaysUnderAgents() async {
        let f = F()
        defer { f.tearDown() }
        let entries = await listed(f, [Self.terminal("agent", controller: nil, purpose: .agent)])
        #expect(entries["agent"]?.isDisconnected == false)
        #expect(group(entries["agent"]) == .agents)
    }

    @Test func ownControlledElsewhereStaysRunning() async {
        let f = F()
        defer { f.tearDown() }
        let entries = await listed(f, [Self.terminal("held", controller: "Joe's Mac", controlledBy: .device(name: "Joe", keyHash: "dd44"))])
        #expect(entries["held"]?.isDisconnected == false)
        #expect(group(entries["held"]) == .running)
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

    /// Its group in the list, without and with Show All.
    private func groups(_ info: TerminalInfo) async throws -> [RemoteTerminalPopoverGroup?] {
        let f = F()
        defer { f.tearDown() }
        let registry = f.registry()
        f.device()
        f.terminals([info])
        await registry.refresh(pins: ["aa11"])
        defer { registry.stop() }
        let entry = try #require(registry.listed().first)
        return [false, true].map {
            RemoteTerminalGroups.popoverGroup(entry.terminal, group: entry.group, showAll: $0, disconnected: entry.isDisconnected)
        }
    }

    @Test(arguments: ["belfry", "batty", nil])
    func aTerminalWithAParentThatAsksIsUnderNeedsYou(client: String?) async throws {
        #expect(try await groups(Self.child(client: client)) == [.needsYou, .needsYou])
    }

    @Test func withoutAParentItStaysAmongTheOthers() async throws {
        #expect(try await groups(Self.child(parent: nil)) == [nil, .others])
    }

    @Test func oneThatDoesNotAskStaysAmongTheOthers() async throws {
        #expect(try await groups(Self.child(asks: false)) == [nil, .others])
    }

    @Test func anEndedOneIsNotPromoted() async throws {
        #expect(try await groups(Self.child(state: .exited(code: 1))) == [nil, .others])
    }

    @Test func oneOfAnUnknownKindIsNotPromoted() async throws {
        #expect(try await groups(Self.child(kind: .unknown("canvas"))) == [nil, .others])
        #expect(try await groups(Self.child(state: .unknown("paused"))) == [nil, .others])
    }
}

/// Agents that a program in one of this Mac's remote terminals started and named (#1311).
@MainActor
struct RemoteTerminalNamedAgentGroupTests {
    private typealias F = RemoteRegistryFixture
    private typealias A = RemoteNamedAgentTests

    /// Pin/id → its group without Show All, on servers of this Mac's.
    private func groups(_ lists: [String: [TerminalInfo]], openTabs: [OpenRemoteTab] = [], showAll: Bool = false) async -> [String: RemoteTerminalPopoverGroup] {
        let f = F(servers: [F.gordon, F.joe])
        defer { f.tearDown() }
        f.openTabs = openTabs
        for pin in ["aa11", "bb22"] {
            f.device(pin: pin)
            f.terminals(lists[pin] ?? [], pin: pin)
        }
        let registry = f.registry()
        await registry.refresh(pins: ["aa11", "bb22"])
        defer { registry.stop() }
        return Dictionary(uniqueKeysWithValues: registry.listed().compactMap { entry in
            RemoteTerminalGroups.popoverGroup(entry.terminal, group: entry.group, showAll: showAll, disconnected: entry.isDisconnected,
                                              endedAgent: entry.isListedEndedAgent).map { ("\(entry.server.pin)/\(entry.terminal.id)", $0) }
        })
    }

    @Test func aRunningAgentIsUnderAgentsWithoutShowAll() async {
        var unknown = A.agent("odd", name: "Odd")
        unknown.kind = .unknown("canvas")
        #expect(await groups(["aa11": [A.agent(), A.agent("plain", name: nil), A.agent("joe", mine: false), unknown]]) == ["aa11/a1": .agents])
    }

    @Test func anAgentThatAsksIsUnderNeedsYou() async {
        #expect(await groups(["aa11": [A.agent(attention: TerminalAttention(level: .approval))]]) == ["aa11/a1": .needsYou])
    }

    @Test func agentsComeBeforeDisconnected() {
        #expect(RemoteTerminalPopoverGroup.allCases == [.needsYou, .agents, .disconnected, .running, .ended, .others])
        #expect(RemoteTerminalPopoverGroup.allCases.sorted() == RemoteTerminalPopoverGroup.allCases)
    }

    /// Counted from its last output, else its start; what it last asked is over.
    @Test func anEndedAgentIsUnderAgentsForADay() async {
        let ended = TerminalState.exited(code: 1)
        let day: TimeInterval = 24 * 60 * 60
        let list = [
            A.agent("fresh", name: "A", state: ended, created: -9 * day, lastOutput: 60 - day, attention: TerminalAttention(level: .question)),
            A.agent("old", name: "B", state: ended, created: -9 * day, lastOutput: -day),
            A.agent("silent", name: "C", state: ended, created: 60 - day, lastOutput: nil),
            A.agent("silent-old", name: "D", state: ended, created: -day, lastOutput: nil),
        ]
        #expect(await groups(["aa11": list]) == ["aa11/fresh": .agents, "aa11/silent": .agents])
        #expect(await groups(["aa11": list], showAll: true)
            == ["aa11/fresh": .agents, "aa11/silent": .agents, "aa11/old": .others, "aa11/silent-old": .others])
    }

    /// With a Belfry that says when it ended, whatever it printed since.
    @Test func theDayCountsFromTheEnd() async {
        let ended = TerminalState.exited(code: 0)
        let day: TimeInterval = 24 * 60 * 60
        let list = [
            A.agent("fresh", name: "A", state: ended, created: -9 * day, lastOutput: -8 * day, ended: 60 - day),
            A.agent("old", name: "B", state: ended, created: -9 * day, lastOutput: -10, ended: -day),
        ]
        #expect(await groups(["aa11": list]) == ["aa11/fresh": .agents])
    }

    @Test func aSilentAgentThatJustEndedStays() async {
        let silent = A.agent(state: .exited(code: 0), created: -999_999, lastOutput: nil, ended: -10)
        #expect(await groups(["aa11": [silent]]) == ["aa11/a1": .agents])
    }

    @Test func withoutAnEndTheLastOutputCounts() async {
        let day: TimeInterval = 24 * 60 * 60
        let printed = A.agent("a1", state: .exited(code: 0), created: -9 * day, lastOutput: 60 - day)
        let old = A.agent("a2", name: "B", state: .exited(code: 0), created: -9 * day, lastOutput: -day)
        #expect(await groups(["aa11": [printed, old]]) == ["aa11/a1": .agents])
    }

    @Test func aRunningOneWithAnEndIsStillRunning() async {
        let day: TimeInterval = 24 * 60 * 60
        let agent = A.agent(attention: TerminalAttention(level: .question), ended: -9 * day)
        #expect(await groups(["aa11": [agent]]) == ["aa11/a1": .needsYou])
    }

    @Test func anEndedAgentWithATabHereStays() async {
        let old = A.agent("old", state: .exited(code: 0), created: -999_999, lastOutput: -888_888)
        let tab = OpenRemoteTab(pin: "aa11", terminalID: "old", tabID: UUID(), isController: false)
        #expect(await groups(["aa11": [old, A.agent()]], openTabs: [tab]) == ["aa11/old": .agents, "aa11/a1": .agents])
    }

    @Test(arguments: [TerminalState.running, .exited(code: 0)])
    func aNewerOneOfTheSameNameHidesTheEndedOne(newer: TerminalState) async {
        let ended = A.agent("old", state: .exited(code: 0), created: -7200, lastOutput: -10)
        #expect(await groups(["aa11": [ended, A.agent("new", state: newer, created: -60, lastOutput: -30)]]) == ["aa11/new": .agents])
        #expect(await groups(["aa11": [ended, A.agent("new", name: "aws", state: newer)]]).count == 2, "names keep their case")
    }

    @Test func theSameNameOnAnotherServerDoesNot() async {
        let ended = A.agent("old", state: .exited(code: 0), created: -7200)
        #expect(await groups(["aa11": [ended], "bb22": [A.agent("new", created: -60)]]) == ["aa11/old": .agents, "bb22/new": .agents])
    }
}
