// ProgramShowFrontTests.swift

import AppKit
@testable import BattyChannelCore
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// `terminal.show` brings the terminal in front of the user, with the keys, whatever was in front
/// before (#1355). The keys of a text field and of another app stay where they are.
@MainActor
struct ProgramShowFrontTests {
    private typealias F = ProgramShowFixture
    private let k = ProgramKeyboardFixture()
    private var f: ProgramShowFixture { k.f }

    private func expectFront(_ tab: TabRuntime?, _ index: Int = 0, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let tab = try #require(tab, sourceLocation: sourceLocation)
        let location = try #require(k.window.locate(tabID: tab.id), sourceLocation: sourceLocation)
        #expect(k.window.selectedSessionID == location.session.id, sourceLocation: sourceLocation)
        #expect(location.session.tree.focusedPaneID == location.pane.id && !location.pane.isHidden, sourceLocation: sourceLocation)
        #expect(location.pane.activeTabID == tab.id, sourceLocation: sourceLocation)
        let shown = try #require(try f.results(index).first { $0.tabID == tab.id }, sourceLocation: sourceLocation)
        #expect(shown.focused == true && shown.message == nil, "\(shown.message ?? "")", sourceLocation: sourceLocation)
    }

    private var focus: [UUID?] { [k.window.selectedSessionID, f.session.tree.focusedPaneID, f.pane.activeTabID, f.front.tree.focusedPaneID] }

    // MARK: - From anywhere

    nonisolated enum Before: CaseIterable { case asking, localSession, localTab, localPane, otherServer, sidebar, hiddenPane, otherApp }

    @Test(arguments: Before.allCases, [nil, "right", "down"] as [String?])
    func itComesToTheFront(from before: Before, split: String?) async throws {
        defer { k.close() }
        switch before {
        case .asking: break
        case .localSession: k.window.selectedSessionID = f.front.id
        case .localTab: f.pane.activeTabID = f.before.id
        case .localPane, .otherServer:
            let tab = before == .localPane ? k.localTab() : k.remoteTab("x", server: F.otherServer)
            let pane = try #require(f.session.tree.splitPane(id: f.pane.id, direction: .horizontal, tabs: [tab], isSessionSelected: false))
            f.session.tree.focusedPaneID = pane.id
        case .sidebar: k.holder = KeyboardHolder.none
        case .hiddenPane:
            let pane = try #require(f.session.tree.splitPane(id: f.pane.id, direction: .horizontal, tabs: [k.localTab()], isSessionSelected: false))
            f.session.tree.focusedPaneID = pane.id
            k.window.hidePane(id: f.pane.id)
            try #require(f.pane.isHidden)
        case .otherApp: (k.isActive, k.window.selectedSessionID) = (false, f.front.id)
        }
        let known = Set(f.session.tree.allPanes.flatMap(\.tabs).map(\.id))
        try await f.ask(split.map { ["placement": .string($0)] } ?? [:])
        let new = f.session.tree.allPanes.flatMap(\.tabs).first { !known.contains($0.id) }
        #expect(new?.remote?.terminalID == "theirs")
        try expectFront(new)
        #expect(try f.shown().role == "controller")
        #expect(k.activated == 0 && k.key.raised == 0, "Batty never comes forward for it")
        #expect(f.store.bellFeed.entries.isEmpty)
    }

    @Test func theKeysAreAskedForAlsoWhereTheModelHadItInFront() async throws {
        defer { k.close() }
        var asked: [UUID] = []
        k.window.focusTerminal = { asked.append($0.id) }
        // The Sidebar has them, and nothing changes in the model.
        k.holder = KeyboardHolder.none
        try f.send(["ids": F.ids("asking")])
        #expect(asked.last == f.tab.id)
        try expectFront(f.tab)
        #expect(f.lookups == 0)
    }

    @Test func oneShownAlreadyComesToTheFront() async throws {
        defer { k.close() }
        let there = k.remoteTab("theirs")
        there.remote?.apply(RemoteTerminalSnapshot(terminalID: "theirs", connection: .live(.observer)))
        f.pane.tabs.append(there)
        k.window.selectedSessionID = f.front.id
        try f.send()
        #expect(f.lookups == 0 && f.openedAnywhere == 1)
        #expect(try f.shown().state == "shown" && f.shown().role == "observer")
        try expectFront(there)
    }

    @Test func oneThatIsOnlyWatchedComesToTheFront() async throws {
        defer { k.close() }
        k.window.selectedSessionID = f.front.id
        f.serve([F.terminal(controller: "MacBook Pro")])
        try await f.ask()
        #expect(try f.shown().role == "observer")
        try expectFront(f.opened.first)
    }

    /// The first that is shown, in the order asked.
    @Test(arguments: [["gone", "b", "asking"], ["asking", "b"], ["gone", "asking"]], ["tab", "right"])
    func ofSeveralTheFirstShownComesToTheFront(ids: [String], placement: String) async throws {
        defer { k.close() }
        k.window.selectedSessionID = f.front.id
        f.serve([F.terminal("b"), F.terminal("asking")])
        try await f.ask(["ids": .array(ids.map { .string($0) }), "placement": .string(placement)])
        let first = ids.first { $0 != "gone" }
        try expectFront(first == "b" ? f.opened.first : f.tab)
        #expect(try f.results().map(\.focused) == ids.map { $0 == first ? true : nil })
    }

    // MARK: - What keeps the keys

    nonisolated enum Kept: CaseIterable { case textField, sheet, pickerOpening, picker, composing
        var why: String {
            switch self {
            case .textField: "the user is typing in a text field of Batty"
            case .sheet: "a dialog is open in Batty"
            case .pickerOpening, .picker: "a picker or popover is open in Batty"
            case .composing: "the user is composing text with an input method"
            }
        }
    }

    @Test(arguments: Kept.allCases)
    func typingInAFieldGoesOn(_ kept: Kept) async throws {
        defer { k.close() }
        k.window.selectedSessionID = f.front.id
        switch kept {
        case .textField: k.holder = .text
        case .sheet: k.key.shownSheet = NSWindow()
        case .pickerOpening: f.store.typeAhead.begin(on: k.key)
        case .picker:
            let popover = ProgramKeyboardFixture.Window.make()
            popover.host = k.key
            k.otherKey = popover
        case .composing: k.isComposing = true
        }
        let before = focus
        try await f.ask()
        #expect(f.statuses == [.ok] && f.opened.count == 1, "it opens all the same")
        #expect(focus == before)
        #expect(try f.shown().focused == false)
        #expect(try f.shown().message == kept.why)
        // Also one that is shown already.
        try f.send(["ids": F.ids("asking")])
        #expect(try f.shown(1).focused == false && focus == before)
    }

    @Test func overTheLimitItOpensBehind() async throws {
        defer { k.close() }
        func show(_ index: Int) throws { try f.send(["ids": F.ids(index.isMultiple(of: 2) ? "other" : "asking")]) }
        let other = k.remoteTab("other")
        other.remote?.apply(RemoteTerminalSnapshot(terminalID: "other", connection: .live(.controller)))
        f.pane.tabs.append(other)
        for index in 0..<AppStateStore.programFocusLimit { try show(index) }
        #expect(try f.shown(5).focused == true && f.pane.activeTabID == f.tab.id)
        // What is in front already doesn't count.
        try show(5)
        #expect(try f.shown(6).focused == true)
        try await f.ask()
        #expect(f.answers.last?.status == .ok && f.pane.tabs.contains { $0.remote?.terminalID == "theirs" })
        #expect(try f.shown(7).focused == false && f.shown(7).message == "too many focus changes from this server; try again in a minute")
        #expect(f.pane.activeTabID == f.tab.id)
        await f.clock.advance(by: .seconds(60))
        try show(0)
        #expect(try f.shown(8).focused == true)
    }

    // MARK: - Other windows

    /// One where the user doesn't type into a field gives way, as for a local focus command.
    @Test func anotherTerminalWindowGivesWay() async throws {
        defer { k.close() }
        let other = ProgramKeyboardFixture.Window.make()
        f.store.registerNSWindow(other, for: WindowID())
        defer { f.store.unregisterNSWindow(other) }
        k.otherKey = other
        k.key.minimized = true
        try await f.ask()
        try expectFront(f.opened.first)
        #expect(k.key.raised == 1 && !k.key.minimized)
    }

    @Test func settingsOrADialogStaysInFront() async throws {
        defer { k.close() }
        k.otherKey = ProgramKeyboardFixture.Window.make()
        try await f.ask()
        #expect(k.key.raised == 0 && f.pane.activeTabID == f.opened.first?.id)
        #expect(try f.shown().focused == false && f.shown().message == "another window of Batty is in front of it")
    }

    @Test func aMinimizedWindowIsSaid() async throws {
        defer { k.close() }
        (k.isActive, k.key.minimized) = (false, true)
        try await f.ask()
        #expect(k.key.minimized && k.key.raised == 0 && f.pane.activeTabID == f.opened.first?.id)
        #expect(try f.shown().focused == false && f.shown().message == "its window is minimized")
    }

    /// The terminal that has the keys already keeps them, and what is composed there.
    @Test func composingInTheShownTerminalGoesOn() async throws {
        defer { k.close() }
        k.isComposing = true
        try f.send(["ids": F.ids("asking")])
        try expectFront(f.tab)
    }

    /// The user comes back to that window, not to the terminal.
    @Test func behindAnotherAppTheFrontWindowCounts() async throws {
        defer { k.close() }
        k.isActive = false
        k.frontWindow = ProgramKeyboardFixture.Window.make()
        try await f.ask()
        #expect(k.key.raised == 0 && f.pane.activeTabID == f.opened.first?.id)
        #expect(try f.shown().focused == false && f.shown().message == "another window of Batty is in front of it")
        k.frontWindow = k.key
        try f.send(["ids": F.ids("asking")])
        try expectFront(f.tab, 1)
    }

    // MARK: - The other verbs

    /// One that `pane split` made and nobody has controlled yet, asked for later by its id.
    @Test func aPaneOfTheAskingTerminalComesToTheFrontWhenItIsAskedFor() async throws {
        defer { k.close() }
        k.window.selectedSessionID = f.front.id
        f.serve([ProgramSplitTests.pane()])
        try f.send(["placement": .string("right")], isBrief: true)
        await f.lookedUp()
        try expectFront(f.opened.first)
    }

    /// They take no key from another computer: `pane split`, which sends `terminal.show` too, `tab new` and `new`.
    @Test func theOtherVerbsKeepTheirRule() async throws {
        defer { k.close() }
        f.pane.activeTabID = f.before.id
        let before = focus
        f.serve([ProgramSplitTests.pane(), ProgramSplitTests.pane("second"), ProgramSplitTests.pane("third")])
        try await f.ask(["placement": .string("right")])
        try await f.askForTab("second")
        try f.send(F.request(for: .sessionNew, ["ids": F.ids("third")]))
        await f.lookedUp()
        #expect(f.statuses == [.ok, .ok, .ok])
        #expect(focus == before)
        #expect(try (0..<3).map { try f.shown($0).focused } == [nil, nil, false])
    }

    /// The terminal of a `pane split` that a Tab here controls already opens only to watch.
    @Test func aSplitThatOnlyWatchesTakesNoFocus() async throws {
        defer { k.close() }
        try f.holdHere()
        let before = focus
        f.serve([ProgramSplitTests.pane()])
        try await f.ask(["placement": .string("right")])
        #expect(try f.shown().role == "observer" && f.shown().focused == nil)
        #expect(focus == before)
    }

    // MARK: - In time

    @Test(arguments: [false, true])
    func bothLookupsTogetherHaveTwoAndAHalfSeconds(beforeOpening: Bool) async throws {
        defer { k.close() }
        let gate = f.calls.gate("terminals")
        try f.send()
        if beforeOpening {
            let first = f.offers.latestLookup
            await f.clock.advance(by: .seconds(2))
            gate.put(.success(.terminals([F.terminal()])))
            await first?.work?.value
        }
        let timer = f.offers.latestLookup?.timer
        #expect(await f.clock.waitForSleepers(1))
        #expect(await f.clock.advance(by: beforeOpening ? .milliseconds(499) : .milliseconds(2_499)) == 0)
        #expect(f.answers.isEmpty)
        try #require(await f.clock.advance(by: .milliseconds(1)) == 1)
        await timer?.value
        #expect(f.statuses == [.failed])
        #expect(f.answers.first?.message == "it couldn't reach cameron in time, so nothing was opened; try again")
        // The answer that comes late opens nothing.
        let before = focus
        gate.put(.success(.terminals([F.terminal()])))
        await f.lookedUp()
        #expect(f.statuses == [.failed] && f.openedAnywhere == 0 && focus == before)
    }

    /// `pane split` waits as long as before; a program that waits only seconds doesn't.
    @Test(arguments: [false, true])
    func aSplitIsBoundByWhatTheProgramWaits(isBrief: Bool) async throws {
        defer { k.close() }
        _ = f.calls.gate("terminals")
        let request = try F.request(["placement": .string("right")])
        f.store.receiveProgramRequest(.success(request), from: f.tab.id, isBrief: isBrief, policy: .allow) { _ in }
        let timer = f.offers.latestLookup?.timer
        #expect(await f.clock.waitForSleepers(1))
        #expect(await f.clock.advance(by: AppStateStore.programShowLimit) == (isBrief ? 1 : 0))
        f.offers.withdraw()
        await timer?.value
    }

    @Test func eachFailureHasItsWords() async throws {
        defer { k.close() }
        func why(_ change: () -> Void) async throws -> String? {
            change()
            f.forgetAnswers()
            try await f.ask()
            #expect(f.statuses == [.failed])
            return f.answers.first?.message
        }
        #expect(try await why { f.serve([]) } == ChannelTerminalShow.notListedMessage)
        #expect(try await why { f.serve([F.terminal(state: .exited(code: 0))]) } == "that terminal has ended")
        #expect(try await why { f.calls.answer("terminals", with: .failure(.belfry(.http(status: 500, message: "no")))) } == "cameron refused to say which terminals it has")
        #expect(try await why { f.calls.answer("terminals", with: .failure(.gatewayUnavailable(reason: "closed"))) }
            == "it couldn't reach cameron in time, so nothing was opened; try again")
        #expect(f.openedAnywhere == 0)
    }
}
