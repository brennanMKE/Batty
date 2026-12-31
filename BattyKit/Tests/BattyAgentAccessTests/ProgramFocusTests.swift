// ProgramFocusTests.swift

import AppKit
@testable import BattyChannelCore
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// `pane focus`, `tab focus`, `session focus`, `pane hide` and `pane show` in a remote terminal. What
/// the user types never moves from one computer to another because a program asked for it.
@MainActor
struct ProgramFocusTests {
    private typealias F = ProgramShowFixture

    private final class PopoverWindow: NSWindow {
        weak var host: NSWindow?
        override var parent: NSWindow? {
            get { host }
            set { host = newValue }
        }
    }

    /// A window that was never on screen shows no sheet.
    private final class KeyWindow: OffscreenTestWindow {
        var shownSheet: NSWindow?
        override var attachedSheet: NSWindow? { shownSheet }
    }

    /// The user types in the asking Tab, in the key Window of the active app.
    private final class Setup {
        let f = F()
        let key: KeyWindow
        /// A second terminal of the asking server, in a Pane of its own.
        let other: TabRuntime
        let otherPane: PaneRuntime
        var isActive = true
        /// Nil: what the model says has the focus.
        var holder: KeyboardHolder?
        /// False: another Window or app window is key, or `popover`, which hangs from this one.
        var isKey = true
        var popover: NSWindow?
        var activated = 0
        var window: WindowRuntime { f.store.windows[0] }

        init() throws {
            key = KeyWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
            key.isReleasedWhenClosed = false
            other = TabRuntime(hostBridgeFactory: .disabled, remote: Self.spec(f, "other"))
            otherPane = try #require(f.session.tree.splitPane(id: f.pane.id, direction: .horizontal, tabs: [other], isSessionSelected: false))
            f.store.registerNSWindow(key, for: window.id)
            f.store.typeAhead = PickerTypeAhead()
            f.pane.activeTabID = f.tab.id
            f.session.tree.focusedPaneID = f.pane.id
            window.selectedSessionID = f.session.id
            f.store.windowActivationObserver = { [weak self] _ in self?.activated += 1 }
            f.store.isBattyActiveProvider = { [weak self] in self?.isActive ?? false }
            f.store.keyWindowProvider = { [weak self] in self?.isKey == true ? self?.key : self?.popover ?? NSWindow() }
            f.store.keyboardHolder = { [weak self] _ in
                guard let self else { return .none }
                if let holder { return holder }
                let pane = window.selectedSession!.focusedPaneAnyKind
                return pane.kind == .terminal ? .terminal(tabID: pane.activeTabID) : .none
            }
        }

        static func spec(_ f: F, _ id: String, server: RemoteServerRef = F.server, openedFor: String? = nil) -> RemoteTabSpec {
            var spec = RemoteTabSpec(server: server, request: .attach(terminalID: id, role: .controller), channel: FakeRemoteChannel(), clock: f.clock)
            spec.openedFor = openedFor
            return spec
        }

        func add(_ tabs: [TabRuntime]) throws -> PaneRuntime {
            let focused = f.session.tree.focusedPaneID
            let pane = try #require(f.session.tree.splitPane(id: otherPane.id, direction: .vertical, tabs: tabs, isSessionSelected: false))
            f.session.tree.focusedPaneID = focused
            return pane
        }

        func addLocal() throws -> PaneRuntime { try add([TabRuntime(workingDirectory: "/Users/me", hostBridgeFactory: .disabled)]) }

        func addView(_ source: PaneSource, openedFor: String? = nil) throws -> PaneRuntime {
            let made = f.session.tree.splitPane(
                id: otherPane.id, direction: .horizontal, kind: .systemMetrics,
                contentFactory: { _ in RemoteViewUnavailablePaneContent(kind: .systemMetrics, server: F.server) }, source: source,
                movesFocus: false, isSessionSelected: false)
            let pane = try #require(made)
            pane.openedFor = openedFor
            return pane
        }

        @discardableResult
        func ask(_ verb: ChannelVerb, _ id: String? = nil, policy: RemoteProgramRequestPolicy = .allow) throws -> ChannelAnswer {
            var args: [String: ChannelJSON] = [:]
            if let id { args[verb == .paneHide ? "pane" : "id"] = verb == .sessionFocus ? .string(id) : F.ids(id) }
            try f.send(ChannelRequest.validate(ChannelRequest(verb: verb.rawValue, args: args).encoded()), policy: policy)
            return try #require(f.answers.last)
        }

        /// What the user's keys go to, by the model.
        var focus: [UUID?] { [window.selectedSessionID, f.session.tree.focusedPaneID, f.pane.activeTabID, otherPane.activeTabID, f.front.tree.focusedPaneID] }

        func close() { f.store.unregisterNSWindow(key) }
    }

    private static let elsewhere = "the user isn't typing in a terminal on cameron in this Window, so the focus stays where it is"

    // MARK: - Focus

    @Test func focusMovesInsideTheServer() throws {
        let s = try Setup()
        defer { s.close() }
        // By the id of `list`, and by the terminal's, which `pane split` prints.
        for id in [s.otherPane.id.uuidString, "other"] {
            s.f.session.tree.focusedPaneID = s.f.pane.id
            let answer = try s.ask(.paneFocus, id)
            #expect(answer.status == .ok, "\(answer.message ?? "")")
            #expect(answer.result(as: ChannelPaneEdit.self) == .init(sessionID: s.f.session.id, paneID: s.otherPane.id, tabID: s.other.id, changed: true))
            #expect(s.f.session.tree.focusedPaneID == s.otherPane.id)
        }
        // Without an id, the asking terminal's own.
        #expect(try s.ask(.tabFocus).status == .ok)
        #expect(s.f.session.tree.focusedPaneID == s.f.pane.id && s.f.pane.activeTabID == s.f.tab.id)
        #expect(try s.ask(.paneFocus).result(as: ChannelPaneEdit.self)?.changed == false)
        #expect(s.activated == 0, "Batty never comes forward for it")
        #expect(s.f.store.bellFeed.entries.isEmpty)
    }

    @Test func aTabIsSelectedInItsPane() throws {
        let s = try Setup()
        defer { s.close() }
        let second = TabRuntime(hostBridgeFactory: .disabled, remote: Setup.spec(s.f, "second"))
        s.otherPane.tabs.append(second)
        for id in ["second", second.id.uuidString] {
            s.f.session.tree.focusedPaneID = s.f.pane.id
            s.otherPane.activeTabID = s.other.id
            #expect(try s.ask(.tabFocus, id).status == .ok)
            #expect(s.f.session.tree.focusedPaneID == s.otherPane.id && s.otherPane.activeTabID == second.id)
        }
    }

    /// From another Session of the Window whose terminal is on the same server.
    @Test func sessionFocusSelectsTheAskingSession() throws {
        let s = try Setup()
        defer { s.close() }
        let there = try #require(s.f.front.tree.allPanes[0].addRemoteTab(Setup.spec(s.f, "third")))
        s.window.selectedSessionID = s.f.front.id
        #expect(s.f.front.tree.allPanes[0].activeTabID == there.id)
        #expect(try s.ask(.sessionFocus, s.f.session.id.uuidString).status == .ok)
        #expect(s.window.selectedSessionID == s.f.session.id && s.activated == 0)
        let foreign = try s.ask(.sessionFocus, s.f.front.id.uuidString)
        #expect(foreign.status == .invalid && foreign.field == "id")
    }

    nonisolated enum Elsewhere: CaseIterable {
        case localPane, localTab, otherServer, otherSession, textField, anotherTerminalHasTheKeys, pickerOpening, picker, sheet
    }

    /// A password typed anywhere else never goes to the server. In another app the keys that this
    /// Window gets on coming back count.
    @Test(arguments: Elsewhere.allCases, [true, false])
    func whatIsTypedElsewhereIsNeverTaken(_ place: Elsewhere, isActive: Bool) throws {
        // Only an active app has a popover with the keys.
        guard isActive || place != .picker else { return }
        let s = try Setup()
        defer { s.close() }
        switch place {
        case .localPane: s.f.session.tree.focusedPaneID = try s.addLocal().id
        case .localTab: s.f.pane.activeTabID = s.f.before.id
        case .otherServer:
            s.f.session.tree.focusedPaneID = try s.add([TabRuntime(hostBridgeFactory: .disabled, remote: Setup.spec(s.f, "x", server: F.otherServer))]).id
        case .otherSession: s.window.selectedSessionID = s.f.front.id
        case .textField: s.holder = .text
        case .anotherTerminalHasTheKeys: s.holder = .terminal(tabID: s.f.before.id)
        case .pickerOpening: s.f.store.typeAhead.begin(on: s.key)
        case .picker:
            let popover = PopoverWindow()
            popover.host = s.key
            (s.isKey, s.popover) = (false, popover)
        case .sheet: s.key.shownSheet = NSWindow()
        }
        s.isActive = isActive
        let before = s.focus
        for (verb, id) in [(ChannelVerb.paneFocus, s.otherPane.id.uuidString as String?), (.tabFocus, "other"), (.tabFocus, nil)] {
            let answer = try s.ask(verb, id)
            #expect(answer.status == .failed && answer.message == Self.elsewhere, "\(verb) \(answer)")
        }
        #expect(try s.ask(.sessionFocus).status == .failed)
        #expect(s.focus == before && s.activated == 0)
    }

    /// The keys come back to a terminal of the same server, so it is as harmless as while the user types
    /// there. Batty stays where it is, and what rang there isn't taken for seen.
    @Test(arguments: [true, false])
    func theFocusMovesWhileTheUserIsElsewhere(inBatty: Bool) throws {
        let s = try Setup()
        defer { s.close() }
        (s.isActive, s.isKey) = (inBatty, false)
        s.f.store.bellFeed.record(BellFeedEntry(
            timestamp: Date(), windowID: s.window.id.value, sessionID: s.f.session.id, paneID: s.otherPane.id, tabID: s.other.id, surfaceID: UUID(), message: nil, seen: false))
        for id in ["other", "asking"] { #expect(try s.ask(.paneFocus, id).status == .ok) }
        #expect(try s.ask(.tabFocus, "other").status == .ok && s.f.session.tree.focusedPaneID == s.otherPane.id)
        #expect(s.activated == 0 && s.f.store.bellFeed.entries.count == 1)
        (s.isActive, s.isKey) = (true, true)
        #expect(try s.ask(.paneFocus, "asking").status == .ok && s.ask(.paneFocus, "other").status == .ok)
        #expect(s.f.store.bellFeed.entries.isEmpty, "the user sees it now")
    }

    /// The other way round: a command typed for the server must not run on this Mac or on another server.
    @Test func whatIsTypedForTheServerStaysThere() throws {
        let s = try Setup()
        defer { s.close() }
        let local = try s.addLocal()
        let elsewhere = try s.add([TabRuntime(hostBridgeFactory: .disabled, remote: Setup.spec(s.f, "x", server: F.otherServer))])
        let view = try s.addView(.thisMac)
        let before = s.focus
        for pane in [local, elsewhere, view] {
            let answer = try s.ask(.paneFocus, pane.id.uuidString)
            #expect(answer.status == .failed && answer.message == "what is in front there isn't on cameron, and the user's typing would go to it")
        }
        #expect(s.focus == before)
    }

    @Test func aViewOfTheServerTakesTheFocusAndGivesItBack() throws {
        let s = try Setup()
        defer { s.close() }
        let view = try s.addView(.server(F.server))
        let answer = try s.ask(.paneFocus, view.id.uuidString)
        #expect(answer.status == .ok && answer.result(as: ChannelPaneEdit.self)?.tabID == nil)
        #expect(s.f.session.tree.focusedPaneID == view.id)
        s.holder = .text
        #expect(try s.ask(.paneFocus).status == .failed, "the user types in the view's field")
        s.holder = nil
        #expect(try s.ask(.paneFocus).status == .ok)
        #expect(s.f.session.tree.focusedPaneID == s.f.pane.id)
    }

    @Test func anotherSessionsPaneIsInvalid() throws {
        let s = try Setup()
        defer { s.close() }
        let there = s.f.front.tree.allPanes[0]
        let before = s.focus
        for id in [there.id.uuidString, UUID().uuidString, "nobody"] {
            for verb in [ChannelVerb.paneFocus, .tabFocus, .paneHide, .paneShow] {
                let answer = try s.ask(verb, id)
                #expect(answer.status == .invalid && answer.field == (verb == .paneHide ? "pane" : "id"), "\(verb) \(id)")
                #expect(answer.message == nil)
            }
        }
        #expect(s.focus == before && !there.isHidden)
    }

    @Test func aTabOfAnotherServerIsInvalid() throws {
        let s = try Setup()
        defer { s.close() }
        let foreign = TabRuntime(hostBridgeFactory: .disabled, remote: Setup.spec(s.f, "x", server: F.otherServer))
        _ = try s.add([foreign])
        for id in ["x", foreign.id.uuidString, s.f.before.id.uuidString] {
            let answer = try s.ask(.tabFocus, id)
            #expect(answer.status == .invalid && answer.field == "id")
        }
    }

    @Test func aSeventhFocusInAMinuteIsRefused() async throws {
        let s = try Setup()
        defer { s.close() }
        func move(_ index: Int) throws -> ChannelAnswer { try s.ask(.paneFocus, index.isMultiple(of: 2) ? "other" : "asking") }
        for index in 0..<6 { #expect(try move(index).status == .ok) }
        #expect(try s.ask(.paneFocus, "asking").result(as: ChannelPaneEdit.self)?.changed == false, "what changes nothing doesn't count")
        let refused = try move(6)
        #expect(refused.status == .failed && refused.message == "too many focus changes from this server; try again in 60 s")
        #expect(s.f.session.tree.focusedPaneID == s.f.pane.id)
        // Hiding is no focus change.
        #expect(try s.ask(.paneHide, "other").status == .ok && s.ask(.paneShow, s.otherPane.id.uuidString).status == .ok)
        await s.f.clock.advance(by: .seconds(60))
        #expect(try move(6).status == .ok)
    }

    // MARK: - Hide and show

    @Test func showBringsAHiddenPaneBack() throws {
        let s = try Setup()
        defer { s.close() }
        let id = s.otherPane.id.uuidString
        #expect(try s.ask(.paneHide, id).result(as: ChannelPaneEdit.self) == .init(sessionID: s.f.session.id, paneID: s.otherPane.id, tabID: nil, changed: true))
        #expect(s.otherPane.isHidden)
        #expect(try s.ask(.paneHide, id).result(as: ChannelPaneEdit.self)?.changed == false)
        let before = s.focus
        #expect(try s.ask(.paneShow, id).result(as: ChannelPaneEdit.self)?.changed == true)
        #expect(!s.otherPane.isHidden && s.focus == before)
        #expect(try s.ask(.paneShow, id).result(as: ChannelPaneEdit.self)?.changed == false)
    }

    @Test func hideRefusesTheLastVisiblePane() throws {
        let s = try Setup()
        defer { s.close() }
        s.window.hidePane(id: s.otherPane.id)
        let answer = try s.ask(.paneHide)
        #expect(answer.status == .failed && answer.message == "it is the Session's only visible Pane")
        #expect(!s.f.pane.isHidden)
    }

    /// Hiding the Pane where the user types gives the focus to another one.
    @Test func hidingNeverMovesTheTypingToAnotherComputer() throws {
        let s = try Setup()
        defer { s.close() }
        let local = try s.addLocal()
        s.f.session.tree.focusedPaneID = local.id
        let answer = try s.ask(.paneHide, local.id.uuidString)
        #expect(answer.status == .failed && answer.message == "the user's typing would go to another computer")
        #expect(!local.isHidden && s.f.session.tree.focusedPaneID == local.id)
        // To another terminal of the same server it may.
        s.f.session.tree.focusedPaneID = s.f.pane.id
        s.f.session.tree.focusedPaneID = s.otherPane.id
        #expect(try s.ask(.paneHide, "other").status == .ok)
        #expect(s.otherPane.isHidden && s.f.session.tree.focusedPaneID == s.f.pane.id)
    }

    /// A name typed in the Sidebar, or a filter in a view, doesn't go on in the server's terminal.
    @Test func hidingTakesNothingFromATextField() throws {
        let s = try Setup()
        defer { s.close() }
        s.holder = .text
        #expect(try s.ask(.paneHide).status == .failed)
        #expect(!s.f.pane.isHidden)
        #expect(try s.ask(.paneHide, "other").status == .ok, "without the focus it moves nothing")
    }

    // MARK: - Guards of all of them

    private static let asked: [(ChannelVerb, String?)] = [(.paneFocus, "other"), (.tabFocus, "other"), (.sessionFocus, nil), (.paneHide, "other"), (.paneShow, "other")]

    @Test func neverStopsAllOfThem() throws {
        let s = try Setup()
        defer { s.close() }
        let before = s.focus
        for (verb, id) in Self.asked { #expect(try s.ask(verb, id, policy: .never).status == .off) }
        #expect(s.focus == before && !s.otherPane.isHidden)
    }

    @Test func anObservingMacDoesNothing() throws {
        let s = try Setup()
        defer { s.close() }
        s.f.tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "asking", connection: .live(.observer)))
        let before = s.focus
        for (verb, id) in Self.asked {
            let args: [String: ChannelJSON] = id.map { [verb == .paneHide ? "pane" : "id": F.ids($0)] } ?? [:]
            try s.f.send(ChannelRequest.validate(ChannelRequest(verb: verb.rawValue, args: args).encoded()))
        }
        #expect(s.f.answers.isEmpty && s.focus == before && !s.otherPane.isHidden)
    }

    // MARK: - What has the keys

    @Test func theKeyboardHolderIsReadFromTheWindow() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 20))
        window.contentView?.addSubview(field)
        window.makeFirstResponder(nil)
        #expect(AppStateStore.keyboardHolder(in: window) == .none)
        #expect(window.makeFirstResponder(field))
        #expect(AppStateStore.keyboardHolder(in: window) == .text)

        let f = F()
        let view = try #require(TerminalHostStore.shared.terminalView(for: f.before, windowID: f.store.windows[0].id))
        window.contentView = TerminalHostStore.shared.hostView(forWindowID: f.store.windows[0].id)
        defer { window.contentView = nil }
        #expect(window.makeFirstResponder(view))
        #expect(AppStateStore.keyboardHolder(in: window) == .terminal(tabID: f.before.id))
    }

    // MARK: - New Panes and Tabs

    nonisolated enum Typing: CaseIterable { case localTab, text, localTerminal }

    /// The user types in another Tab of the asking Tab's Pane, in a text field, or in a terminal that
    /// has the keys though the model has the focus elsewhere. In another app, comes back to it.
    @Test(arguments: Typing.allCases, [true, false])
    func aNewPaneOrTabTakesNoKeysFromElsewhere(_ typing: Typing, isKey: Bool) async throws {
        let s = try Setup()
        defer { s.close() }
        s.isKey = isKey
        switch typing {
        case .localTab: s.f.pane.activeTabID = s.f.before.id
        case .text: s.holder = .text
        case .localTerminal: s.holder = .terminal(tabID: s.f.before.id)
        }
        s.f.serve([ProgramSplitTests.pane(), ProgramSplitTests.pane("second")])
        let before = s.focus
        try await s.f.ask(["placement": .string("right")])
        try await s.f.askForTab("second")
        #expect(s.f.statuses == [.ok, .ok])
        #expect(s.f.pane.tabs.last?.remote?.terminalID == "second")
        #expect(s.focus == before)
    }

    /// As locally: while the user types in the asking terminal, is in another app, or looks at another Session.
    @Test(arguments: ["typing", "otherApp", "otherSession"])
    func aNewPaneAndTabTakeTheFocusOfTheirOwnServer(_ place: String) async throws {
        let s = try Setup()
        defer { s.close() }
        if place == "otherApp" { (s.isActive, s.isKey) = (false, false) }
        if place == "otherSession" { (s.window.selectedSessionID, s.holder) = (s.f.front.id, .text) }
        let selected = s.window.selectedSessionID
        s.f.serve([ProgramSplitTests.pane(), ProgramSplitTests.pane("second")])
        try await s.f.askForTab("second")
        #expect(s.f.pane.activeTab?.remote?.terminalID == "second")
        try await s.f.ask(["placement": .string("right")])
        #expect(s.f.statuses == [.ok, .ok])
        #expect(s.f.session.tree.allPanes.first { $0.id == s.f.session.tree.focusedPaneID }?.activeTab?.remote?.terminalID == "theirs")
        #expect(s.window.selectedSessionID == selected && s.activated == 0)
    }
}
