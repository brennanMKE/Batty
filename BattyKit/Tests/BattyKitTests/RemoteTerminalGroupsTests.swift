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

    @Test func attentionPromotesOnlyWithOptIn() {
        let asking = Self.terminal(attention: .question)
        #expect(RemoteTerminalGroups.classify(asking, mine: false, openHere: false, endedUnseen: false) == .other)
        #expect(RemoteTerminalGroups.classify(asking, mine: false, openHere: false, endedUnseen: false, promotesAttention: true) == .startedHere)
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

    @Test func accentOnAttentionOrAgentNonZeroExit() {
        #expect(!RemoteTerminalGroups.usesAccent(needsYou: 0, agentFailed: false))
        #expect(RemoteTerminalGroups.usesAccent(needsYou: 1, agentFailed: false))
        #expect(RemoteTerminalGroups.usesAccent(needsYou: 0, agentFailed: true))
    }
}

/// The toolbar item's whole visibility decision, gate included (#0851).
@MainActor
struct RemoteTerminalsToolbarItemVisibilityTests {
    private static let on = FeatureFlags(sharedProjectImages: false, ptyHost: false, remoteTerminals: true)
    private static let off = FeatureFlags(sharedProjectImages: false, ptyHost: false, remoteTerminals: false)
    private static let gordon = [RemoteServerRef(pin: "aa11", name: "gordon")]

    private final class Reads { var count = 0 }

    private func decide(flags: FeatureFlags = on, optIn: Bool = true, servers: [RemoteServerRef] = gordon,
                        alwaysShow: Bool = false, isShown: Bool = false, active: Int = 0, reads: Reads = Reads())
        -> RemoteTerminalRegistry.Summary? {
        RemoteTerminalsToolbarItem.visibleSummary(flags: flags, optIn: optIn, servers: servers, alwaysShow: alwaysShow, isShown: isShown) {
            reads.count += 1
            return RemoteTerminalRegistry.Summary(active: active, needsYou: 0, usesAccent: false)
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
