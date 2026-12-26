// CommandPaletteRemoteTests.swift

import AppKit
@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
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
            var view = CommandPaletteView(isPresented: .constant(true), store: f.store, hostWindow: f.window, afterDismiss: { waiting.append($0) })
            view.attachProject = { attached.append($0) }
            #expect(rows(view).isEmpty)
            let first = f.window.sessions[0]
            let key = ProjectRunKey(projectID: try #require(UUID(uuidString: RunningProjectRowTests.id)), pin: "aa11")
            await f.answerRuns([RunningProjectRowTests.run(name: "Site")])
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
}
