// CommandPaletteRemoteTests.swift

import AppKit
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import SwiftUI
import Testing

@MainActor
struct CommandPaletteRemoteTests {
    private typealias R = RemoteRelaunch

    private func state(_ f: RemoteCreateFixture) -> RemoteMenuState {
        RemoteMenuState(flags: f.store.featureFlags, optIn: true, servers: f.store.remoteServerDirectory.servers, denied: [])
    }

    private func commands(_ f: RemoteCreateFixture, state: RemoteMenuState, disconnected: [RemotePaletteReconnect],
                          reconnect: @escaping @MainActor (RemotePaletteReconnect) -> Void = { _ in }) -> [PaletteCommand] {
        RemoteTerminalsMenu.paletteCommands(state: state, hasTerminalPane: true, create: { _ in }, showSheet: {}, showList: {},
                                            disconnected: disconnected, reconnect: reconnect)
    }

    @Test func listsDisconnectedNewestFirstCappedAtEight() async throws {
        let order = [3, 7, 0, 9, 5, 1, 8, 2, 6, 4]
        let listed = order.map { n in
            R.own("t\(n)", inputAt: TimeInterval(n * 10), labels: n == 8 ? [RemoteAgentLabels.nameKey: "build"] : [:])
        }
        let (f, _) = await R.fixture(listing: listed)
        defer { f.tearDown() }
        let entries = f.store.remotePaletteReconnects()
        #expect(entries.map(\.terminalID) == (0...9).reversed().map { "t\($0)" })
        #expect(entries[1].name == "build")

        var chosen: [RemotePaletteReconnect] = []
        let all = commands(f, state: state(f), disconnected: entries) { chosen.append($0) }
        let reconnects = all.filter { $0.id.hasPrefix("remote.reconnect.") }
        #expect(reconnects.count == RemoteTerminalsMenu.paletteReconnectLimit)
        #expect(reconnects.count == 8)
        #expect(reconnects.map(\.id) == entries.prefix(8).map { "remote.reconnect.aa11.\($0.terminalID)" })
        let host = entries[0].server.name
        #expect(reconnects[0].title == "Reconnect zsh on \(host)")
        #expect(reconnects[1].title == "Reconnect build on \(host)")
        #expect(reconnects.allSatisfy { $0.keyHint == nil })
        #expect(all.filter { $0.id == "remote.list" }.count == 1)
        reconnects[1].action()
        #expect(chosen == [entries[1]])
    }

    @Test func listsNoneWhenNothingDisconnected() async throws {
        let (f, _) = await R.fixture(listing: [R.own("held", inputAt: 50, controller: "Joe's Mac")])
        defer { f.tearDown() }
        #expect(f.store.remotePaletteReconnects().isEmpty)
        let none = commands(f, state: state(f), disconnected: [])
        #expect(!none.contains { $0.id.hasPrefix("remote.reconnect.") })
        #expect(none.contains { $0.id == "remote.list" })

        let server = try #require(f.store.remoteTerminalRegistry.serverRef(pin: "aa11"))
        var closed = state(f)
        closed.optIn = false
        #expect(commands(f, state: closed, disconnected: [RemotePaletteReconnect(server: server, terminalID: "t1", name: "zsh")]).isEmpty)
    }

    /// The list's row, and the shortcut's action.
    @Test func bothShowRemoteTerminalsRowsNameTheWindow() async throws {
        let (f, _) = await R.fixture(listing: [R.own("new", inputAt: 90)])
        defer { f.tearDown() }
        let menuState = state(f)
        let host = f.store.openWindowRuntime(for: WindowID())
        nonisolated(unsafe) var named: [WindowID?] = []
        let token = NotificationCenter.default.addObserver(forName: .battyToggleRemoteTerminals, object: nil, queue: nil) {
            named.append(WindowCommandPost.windowID(in: $0))
        }
        defer { NotificationCenter.default.removeObserver(token) }
        var waiting: [@MainActor () -> Void] = []
        let view = CommandPaletteView(
            isPresented: .constant(true), store: f.store, hostWindow: host,
            afterDismiss: { waiting.append($0) }, remoteMenuState: { menuState })
        try #require(view.allCommands.first { $0.id == "remote.list" }).action()
        view.dispatch(.toggleRemoteTerminals)
        #expect(named.isEmpty)
        #expect(waiting.count == 2)
        for work in waiting { work() }
        #expect(named == [host.id, host.id])
    }

    /// The terminal may be in another Window, which can't come forward while
    /// the palette's sheet is still closing (#1149).
    @Test func reconnectRowsWaitForThePaletteToClose() async throws {
        let (f, _) = await R.fixture(listing: [R.own("new", inputAt: 90), R.own("old", inputAt: 10)])
        defer { f.tearDown() }
        let menuState = state(f)
        var waiting: [@MainActor () -> Void] = []
        let view = CommandPaletteView(isPresented: .constant(true), store: f.store, afterDismiss: { waiting.append($0) }, remoteMenuState: { menuState })
        let rows = view.allCommands
        try #require(rows.first { $0.id == "remote.reconnect.aa11.old" }).action()
        #expect(f.requests.isEmpty)
        #expect(waiting.count == 1)
        waiting.popLast()?()
        #expect(f.requests.map(\.1) == [.restore(terminalID: "old", savedRole: .controller)])

        view.dispatch(.reconnectLastRemoteTerminal)
        #expect(f.requests.count == 1)
        #expect(waiting.count == 1)
        waiting.popLast()?()
        #expect(f.requests.last?.1 == .restore(terminalID: "new", savedRole: .controller))
    }

    /// End Project (#1022): for the Session and the server that it names, and only a question.
    @Test func endProjectNamesItsServer() async throws {
        for isOn in [true, false] {
            let f = MenuBarFixture(projectRuns: isOn)
            defer { f.tearDown() }
            var waiting: [@MainActor () -> Void] = []
            let view = CommandPaletteView(isPresented: .constant(true), store: f.store, hostWindow: f.window, afterDismiss: { waiting.append($0) })
            func row() -> PaletteCommand? { view.allCommands.first { $0.id == "project.end" } }
            #expect(row() == nil)
            let session = f.window.sessions[0], id = UUID()
            session.run = SessionRun(pin: "aa11", projectID: id, runID: "run")
            session.title = "Batty"
            guard isOn else {
                #expect(row() == nil)
                continue
            }
            let end = try #require(row())
            #expect(end.title == "End Project: Batty on gordon\u{2026}" && end.keyHint == nil)
            end.action()
            #expect(f.store.pendingProjectEnds.isEmpty && waiting.count == 1, "it shows a sheet, so it waits for the palette's")
            f.window.addSession()
            waiting.removeFirst()()
            #expect(f.store.pendingProjectEnds.values.map(\.key) == [ProjectRunKey(projectID: id, pin: "aa11")])
            f.store.cancelProjectEnd(id: try #require(f.store.pendingProjectEnds.keys.first))
            await awaitTaskBounded(f.store.projectEndTask)
        }
    }

    /// Start Project Again (#1135): for the Session and the server that it names.
    @Test func startAgainNamesItsServer() async throws {
        for isOn in [true, false] {
            let f = MenuBarFixture(projectRuns: isOn)
            defer { f.tearDown() }
            var waiting: [@MainActor () -> Void] = []
            let view = CommandPaletteView(isPresented: .constant(true), store: f.store, hostWindow: f.window, afterDismiss: { waiting.append($0) })
            func row() -> PaletteCommand? { view.allCommands.first { $0.id == "project.startAgain" } }
            let session = f.window.sessions[0]
            session.run = SessionRun(pin: "aa11", projectID: UUID(), runID: "run")
            session.title = "Batty"
            #expect(row() == nil)
            session.runEnd = .lost
            guard isOn else {
                #expect(row() == nil)
                continue
            }
            let start = try #require(row())
            #expect(start.title == "Start Project Again: Batty on gordon" && start.keyHint == nil)
            start.action()
            #expect(f.store.pendingStartsAgain.isEmpty && waiting.count == 1, "it shows a sheet, so it waits for the palette's")
            waiting.removeFirst()()
            #expect(f.store.pendingStartsAgain.values.map(\.sessionID) == [session.id])
            f.store.cancelStartAgain(id: try #require(f.store.pendingStartsAgain.keys.first))
            await awaitTaskBounded(f.store.startAgainTask)
        }
    }

    /// Attach and Detach (#1133), by the servers' last answers. Opening the palette asks nothing.
    @Test func attachAndDetachAreThereOnlyWithARun() async throws {
        func rows(_ view: CommandPaletteView) -> [PaletteCommand] { view.allCommands.filter { $0.id.hasPrefix("project.attach.") || $0.id == "project.detach" } }
        for isOn in [true, false] {
            let f = MenuBarFixture(projectRuns: isOn)
            defer { f.tearDown() }
            var waiting: [@MainActor () -> Void] = [], attached: [ProjectRunKey] = []
            // A palette keeps the rows it opened with, so each look is a new one.
            var view: CommandPaletteView {
                var view = CommandPaletteView(isPresented: .constant(true), store: f.store, hostWindow: f.window, afterDismiss: { waiting.append($0) })
                view.attachProject = { attached.append($0) }
                return view
            }
            #expect(rows(view).isEmpty)
            let first = f.window.sessions[0]
            let key = ProjectRunKey(projectID: try #require(UUID(uuidString: RunningProjectRowFixtures.id)), pin: "aa11")
            await f.answerRuns([RunningProjectRowFixtures.run(name: "Site")])
            first.run = SessionRun(pin: "aa11", projectID: UUID(), runID: "run")
            first.title = "Batty"
            guard isOn else {
                #expect(rows(view).isEmpty)
                continue
            }
            #expect(rows(view).map(\.title) == ["Detach Project: Batty", "Attach Project: Site on gordon"])
            #expect(rows(view).allSatisfy { $0.keyHint == nil })
            let count = f.calls.calls.count
            rows(view)[1].action()
            #expect(attached.isEmpty && waiting.count == 1, "it can show a sheet, so it waits for the palette's")
            waiting.removeFirst()()
            #expect(attached == [key] && f.calls.calls.count == count)
            // It is for the Session that it names.
            let detach = rows(view)[0]
            let second = f.window.addSession()
            #expect(rows(view).map(\.title) == ["Attach Project: Site on gordon"])
            first.tree.allPanes[0].tabs[0].needsConfirmCloseOverride = false
            detach.action()
            #expect(f.window.sessions.count == 2)
            waiting.removeFirst()()
            #expect(f.window.sessions.map(\.id) == [second.id])
        }
    }

    // MARK: - Agents (#1311)

    private typealias A = RemoteNamedAgentFixtures

    private func agentRows(_ view: CommandPaletteView) -> [PaletteCommand] { view.allCommands.filter { $0.id.hasPrefix("remote.agent.") } }

    private func palette(_ f: RemoteCreateFixture, afterDismiss: ((@escaping @MainActor () -> Void) -> Void)? = nil) -> CommandPaletteView {
        let menuState = state(f)
        return CommandPaletteView(isPresented: .constant(true), store: f.store, hostWindow: f.window, afterDismiss: afterDismiss, remoteMenuState: { menuState })
    }

    private func relist(_ f: RemoteCreateFixture, _ calls: FakeTargetedGatewayCalls, _ terminals: [TerminalInfo]) async {
        calls.answer("terminals", pin: "aa11", with: .success(.terminals(terminals)))
        await f.store.remoteTerminalRegistry.refresh(pins: ["aa11"])
    }

    /// How often `work` asks for the Remote Terminals list.
    private func listShown(_ work: @MainActor () throws -> Void) rethrows -> [WindowID?] {
        nonisolated(unsafe) var named: [WindowID?] = []
        let token = NotificationCenter.default.addObserver(forName: .battyToggleRemoteTerminals, object: nil, queue: nil) {
            named.append(WindowCommandPost.windowID(in: $0))
        }
        defer { NotificationCenter.default.removeObserver(token) }
        try work()
        return named
    }

    @Test func anAgentIsOfferedByName() async throws {
        let (f, calls) = await R.fixture(listing: [
            R.own("free", inputAt: 90), A.agent("a2", name: "Homelab"), A.agent("a1", controller: "Joe's Mac"), A.agent("old", name: "Old", state: .exited(code: 0)),
            A.agent("build", name: nil), A.agent("theirs", mine: false),
        ])
        defer { f.tearDown() }
        var waiting: [@MainActor () -> Void] = []
        let view = palette(f) { waiting.append($0) }
        let asked = calls.calls.count
        let rows = agentRows(view)
        #expect(rows.map(\.title) == ["Open Agent AWS on gordon", "Open Agent Homelab on gordon"])
        #expect(rows.allSatisfy { $0.keyHint == nil })
        #expect(view.allCommands.map(\.id).filter { $0.hasPrefix("remote.reconnect.") || $0.hasPrefix("remote.agent.") || $0 == "remote.list" }
            == ["remote.reconnect.aa11.free", "remote.agent.aa11.a1", "remote.agent.aa11.a2", "remote.list"])
        #expect(calls.calls.count == asked, "opening the palette asks nothing")

        rows[0].action()
        #expect(f.requests.isEmpty && waiting.count == 1, "it can bring another Window forward, so it waits for the palette's sheet")
        #expect(listShown { waiting.removeFirst()() }.isEmpty)
        // As the row's Observe: somebody else has control, and keeps it.
        #expect(f.requests.map(\.1) == [.attach(terminalID: "a1", role: .observer)])
        let tab = try #require(f.firstPane.tabs.last)
        #expect(tab.remote?.terminalID == "a1" && f.firstPane.activeTabID == tab.id)
        let record = try #require(tab.remoteBridge?.persistedRecord)
        #expect(record.role == .observer && record.agreed && !record.agreedToControl)
    }

    @Test func withoutAgentsThePaletteIsAsBefore() async {
        let plain = [R.own("free", inputAt: 90), A.agent("build", name: nil)]
        let (f, _) = await R.fixture(listing: plain)
        defer { f.tearDown() }
        #expect(!palette(f).allCommands.contains { $0.title.contains("Agent") })
        let (g, _) = await R.fixture(listing: [A.agent("a1")])
        defer { g.tearDown() }
        var closed = state(g)
        closed.optIn = false
        let view = CommandPaletteView(isPresented: .constant(true), store: g.store, hostWindow: g.window, remoteMenuState: { closed })
        #expect(agentRows(view).isEmpty)
    }

    @Test func anOpenAgentGoesToItsTab() async throws {
        let (f, _) = await R.fixture(listing: [A.agent("a1")])
        defer { f.tearDown() }
        let agent = try #require(f.store.remotePaletteAgents().first)
        #expect(f.store.openRemoteAgent(agent, in: f.window))
        let tab = try #require(f.firstPane.tabs.last)
        let view = palette(f)
        let row = try #require(agentRows(view).first)
        f.window.addSession()
        row.action()
        #expect(f.requests.count == 1)
        #expect(f.window.selectedSession?.focusedTerminalPane?.activeTabID == tab.id)
    }

    @Test func atMostEightAgents() async {
        let (f, _) = await R.fixture(listing: (1...10).reversed().map { A.agent("t\($0)", name: "agent \($0)") })
        defer { f.tearDown() }
        #expect(agentRows(palette(f)).map(\.title) == (1...8).map { "Open Agent agent \($0) on gordon" })
    }

    /// The palette in a hosted view that is never on screen, with `search` typed.
    /// Returns what presses Return.
    private func typed(_ search: String, into view: CommandPaletteView, _ body: @MainActor (_ pressReturn: @MainActor () throws -> Void) async throws -> Void) async throws {
        let sheet = SessionPickerViewFixtures.KeyWindow(contentRect: CGRect(x: 0, y: 0, width: 580, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        let content = NSHostingView(rootView: view)
        sheet.contentView = content
        defer { sheet.contentView = nil }
        func press(_ key: String, _ code: UInt16 = 11) throws {
            sheet.sendEvent(try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 10, windowNumber: sheet.windowNumber, context: nil,
                characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)))
        }
        content.layoutSubtreeIfNeeded()
        sheet.makeFirstResponder(SessionPickerViewFixtures.textField(in: content))
        for key in search { try press(String(key)) }
        content.layoutSubtreeIfNeeded()
        try await body {
            content.layoutSubtreeIfNeeded()
            // A test in another window can have taken the focus since.
            if !(sheet.firstResponder is NSTextView) { sheet.makeFirstResponder(SessionPickerViewFixtures.textField(in: content)) }
            try press("\r", 36)
        }
    }

    private func first(_ search: String, in view: CommandPaletteView) throws -> PaletteCommand {
        try #require(CommandPaletteFilter.apply(query: search, to: view.allCommands).first)
    }

    /// The servers push their lists. A row that left would put the next one
    /// under the selection just as Return comes.
    @Test func theRowsStayWhileThePaletteIsOpen() async throws {
        let (f, calls) = await R.fixture(listing: [A.agent("a1"), A.agent("a2", name: "Homelab")])
        defer { f.tearDown() }
        try await typed("open agent", into: palette(f)) { pressReturn in
            await relist(f, calls, [A.agent("a0", name: "Aardvark"), A.agent("a2", name: "Homelab")])
            #expect(agentRows(palette(f)).map(\.title) == ["Open Agent Aardvark on gordon", "Open Agent Homelab on gordon"])
            // AWS was selected and is gone: neither of the others opens, but the list.
            let shown = try listShown(pressReturn)
            #expect(shown == [f.window.id])
            #expect(f.requests.isEmpty)
        }
    }

    @Test func reconnectRowsStayWhileThePaletteIsOpen() async throws {
        func own(_ id: String, _ name: String, inputAt: TimeInterval, controller: String? = nil) -> TerminalInfo {
            R.own(id, inputAt: inputAt, controller: controller, labels: [RemoteAgentLabels.nameKey: name])
        }
        let (f, calls) = await R.fixture(listing: [own("t1", "server", inputAt: 90), own("t2", "tests", inputAt: 10)])
        defer { f.tearDown() }
        #expect(try first("reconnect server", in: palette(f)).id == "remote.reconnect.aa11.t1")
        try await typed("reconnect ser", into: palette(f)) { pressReturn in
            // Another Mac took it, and "tests" has a name that the search finds too.
            await relist(f, calls, [own("t1", "server", inputAt: 90, controller: "Joe's Mac"), own("t2", "serial tests", inputAt: 95)])
            #expect(try first("reconnect ser", in: palette(f)).id == "remote.reconnect.aa11.t2")
            try pressReturn()
            // As a restore, which takes control from nobody.
            #expect(f.requests.map(\.1) == [.restore(terminalID: "t1", savedRole: .controller)])
        }
    }

    /// Reconnect Last was selected, and the last one left: no other row runs.
    @Test func reconnectLastWithNothingLeftShowsTheList() async throws {
        let (f, calls) = await R.fixture(listing: [R.own("t1", inputAt: 90)])
        defer { f.tearDown() }
        #expect(try first("reconnect last", in: palette(f)).id == "remote.reconnectLast")
        try await typed("reconnect last", into: palette(f)) { pressReturn in
            await relist(f, calls, [])
            #expect(!palette(f).allCommands.contains { $0.id == "remote.reconnectLast" })
            let shown = try listShown(pressReturn)
            #expect(shown == [f.window.id])
            #expect(f.requests.isEmpty)
        }
    }

    @Test func attachRowsStayWhileThePaletteIsOpen() async throws {
        let f = MenuBarFixture(projectRuns: true)
        defer { f.tearDown() }
        let other = "0B8C7C5E-2D0B-4B52-9E0E-3B1D6F6C1A77"
        let runs = [RunningProjectRowFixtures.run(name: "Site"), RunningProjectRowFixtures.run(other, run: "run2", name: "Tools")]
        await f.answerRuns(runs)
        let site = ProjectRunKey(projectID: try #require(UUID(uuidString: RunningProjectRowFixtures.id)), pin: "aa11")
        var attached: [ProjectRunKey] = []
        var view = CommandPaletteView(isPresented: .constant(true), store: f.store, hostWindow: f.window)
        view.attachProject = { attached.append($0) }
        #expect(try first("attach project", in: view).title == "Attach Project: Site on gordon")
        try await typed("attach project", into: view) { pressReturn in
            await f.answerRuns([runs[1]])
            #expect(f.store.runningProjectItems().map(\.name) == ["Tools"])
            try pressReturn()
            // The attach asks the server and says that it isn't running any more.
            #expect(attached == [site])
        }
    }

    @Test func aRowOpensTheAgentThatItNames() async throws {
        let (f, calls) = await R.fixture(listing: [A.agent("a1")])
        defer { f.tearDown() }
        let row = try #require(agentRows(palette(f)).first)
        // Its label was changed: that terminal isn't AWS any more.
        await relist(f, calls, [A.agent("a1", name: "Homelab")])
        #expect(listShown { row.action() } == [f.window.id])
        #expect(f.requests.isEmpty)
        // It was started again while the palette was open.
        await relist(f, calls, [A.agent("a1", state: .exited(code: 1)), A.agent("a3", created: -60), A.agent("a2", created: -600)])
        #expect(listShown { row.action() }.isEmpty)
        #expect(f.requests.map(\.1) == [.attach(terminalID: "a3", role: .observer)])
    }

    /// Nobody agrees to type into one that ended.
    @Test func oneThatEndedShowsItsOutput() async throws {
        let (f, calls) = await R.fixture(listing: [A.agent("a1")])
        defer { f.tearDown() }
        let row = try #require(agentRows(palette(f)).first)
        await relist(f, calls, [A.agent("a1", state: .exited(code: 1))])
        row.action()
        #expect(f.requests.map(\.1) == [.attach(terminalID: "a1", role: .observer)])
        #expect(f.firstPane.tabs.last?.remoteBridge?.persistedRecord?.agreed != true)
    }
}
