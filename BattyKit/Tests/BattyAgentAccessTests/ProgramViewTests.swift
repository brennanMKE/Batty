// ProgramViewTests.swift

@testable import BattyChannelCore
@testable import BattyCLITestSupport
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// `pane split --view` in a remote terminal: a view of the asking Tab's server opens beside it.
@MainActor
struct ProgramViewTests {
    private typealias F = ProgramShowFixture
    nonisolated private static let kinds: [PaneContentKind] = [.gitStatus, .processStatus, .systemMetrics, .logs]
    private static let folder = "/srv/website"

    /// Another Session is in front, another Tab and another Pane have the focus.
    private struct Setup {
        let f: F
        let data: FakeRemoteData
        /// A terminal Pane of this Mac in the same Session, which has the focus.
        let other: PaneRuntime
    }

    private func setup(capabilities: [String]? = ["git/1", "processes/1", "host/1", "logs/1+macos"]) throws -> Setup {
        let data = FakeRemoteData()
        let f = F(data: data, remoteViews: true)
        pair(f, [F.server, F.otherServer], capabilities: capabilities)
        f.tab.workingDirectory = Self.folder
        let other = try #require(f.session.tree.splitPane(id: f.pane.id, direction: .horizontal, kind: .terminal, isSessionSelected: false))
        f.pane.activeTabID = f.after.id
        try #require(f.session.tree.focusedPaneID == other.id && f.pane.activeTabID != f.tab.id)
        return Setup(f: f, data: data, other: other)
    }

    private func pair(_ f: F, _ servers: [RemoteServerRef], capabilities: [String]?) {
        f.store.remoteServerDirectory.replace(with: servers.map {
            GatewayPairedServer(pin: $0.pin, name: $0.name, pairedAt: F.created, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil)
        })
        guard let capabilities else { return }
        f.store.remoteServerDirectory.noteInfo(pin: F.server.pin, ServerInfo(name: "cameron", serverVersion: "1", keyHash: F.server.pin, capabilities: capabilities))
    }

    @discardableResult
    private func ask(_ f: F, _ view: PaneContentKind, _ args: [String: ChannelJSON] = [:], policy: RemoteProgramRequestPolicy = .allow) throws -> ChannelAnswer {
        let args = ["view": ChannelJSON.string(view.rawValue)].merging(args) { $1 }
        try f.send(ChannelRequest.validate(try ChannelRequest(verb: ChannelVerb.paneSplit.rawValue, args: args).encoded()), policy: policy)
        return try #require(f.answers.last)
    }

    private func open(_ f: F, _ view: PaneContentKind, _ args: [String: ChannelJSON] = [:]) throws -> PaneRuntime {
        let answer = try ask(f, view, args)
        try #require(answer.status == .ok, "\(answer.message ?? "")")
        let created = try #require(answer.result(as: ChannelPaneCreated.self))
        #expect(created.created)
        return try #require(f.session.tree.allPanes.first { $0.id == created.paneID })
    }

    private func close(_ f: F, _ id: UUID) throws -> Bool {
        try f.send(ChannelRequest.validate(try ChannelRequest(verb: ChannelVerb.paneClose.rawValue, args: ["ids": F.ids(id.uuidString)]).encoded()))
        return try #require(f.answers.last?.result(as: ChannelPaneClosed.self)).closed
    }

    /// A view that no program opened. It shows nothing, so it reads nothing.
    private func add(_ f: F, _ source: PaneSource) throws -> PaneRuntime {
        let pane = f.session.tree.splitPane(
            id: f.pane.id, direction: .horizontal, kind: .systemMetrics,
            contentFactory: { _ in RemoteViewUnavailablePaneContent(kind: .systemMetrics, server: F.server) }, source: source, isSessionSelected: false)
        return try #require(pane)
    }

    private func views(_ f: F) -> [PaneRuntime] { f.store.windows.flatMap(\.sessions).flatMap(\.tree.allPanes).filter { $0.kind != .terminal } }

    // MARK: - Opening

    @Test func opensAtOnceBesideTheAskingTabsPane() throws {
        for (direction, expected) in [("horizontal", SplitDirection.horizontal), ("vertical", .vertical)] {
            let s = try setup()
            let bells = s.f.store.bellFeed.entries.count
            let pane = try open(s.f, .gitStatus, ["direction": .string(direction)])
            #expect(s.f.tab.remote?.notice == nil && s.f.lookups == 0 && s.f.store.bellFeed.entries.count == bells)
            #expect(s.f.session.tree.allPanes.map(\.id) == [s.f.pane.id, pane.id, s.other.id])
            #expect(s.f.front.tree.allPanes.count == 1)
            #expect(axis(s.f.session.tree.root, holding: pane.id) == expected)
        }
    }

    private func axis(_ node: SplitTreeNode, holding id: UUID) -> SplitDirection? {
        guard case let .split(_, direction, _, left, right) = node else { return nil }
        for child in [left, right] {
            if case .leaf(let pane) = child, pane.id == id { return direction }
            if let found = axis(child, holding: id) { return found }
        }
        return nil
    }

    @Test(arguments: kinds)
    func readsTheAskingTabsServer(_ kind: PaneContentKind) throws {
        let s = try setup()
        let pane = try open(s.f, kind)
        #expect(pane.kind == kind && pane.source == .server(F.server))
        let server: RemoteServerRef? = switch pane.content {
        case let content as GitStatusPaneContent: content.server
        case let content as ProcessStatusPaneContent: content.server
        case let content as SystemMetricsPaneContent: content.server
        case let content as LogsPaneContent: content.server
        default: nil
        }
        #expect(server == F.server)
    }

    /// A second view of a kind, beside one that the user has read this Mac, included.
    @Test(arguments: kinds)
    func neverReadsThisMac(_ kind: PaneContentKind) throws {
        let s = try setup()
        _ = try add(s.f, .thisMac)
        s.f.store.windows[0].selectedSessionID = s.f.session.id
        // Logs reads nothing until it has a filter.
        let pane = try open(s.f, kind, kind == .logs ? ["predicate": .string("process == \"make\"")] : [:])
        #expect(pane.source.server?.pin == F.server.pin)
        #expect(!s.data.subscribes.isEmpty && s.data.subscribes.allSatisfy { $0.server.pin == F.server.pin })
        // Nor what a request may name for one.
        for name in ["server", "session", "tab", "command", "cwd"] {
            let body = ChannelFixture.body(verb: "pane.split", args: #"{"view":"\#(kind.rawValue)","\#(name)":"x"}"#)
            #expect(ChannelFixture.refusal(body) == ChannelFixture.invalid(name))
        }
    }

    @Test func focusAndSelectionStay() throws {
        for kind in Self.kinds {
            let s = try setup()
            _ = try open(s.f, kind)
            #expect(s.f.session.tree.focusedPaneID == s.other.id)
            s.f.session.tree.focusedPaneID = s.f.pane.id
            _ = try open(s.f, kind)
            #expect(s.f.session.tree.focusedPaneID == s.f.pane.id)
            #expect(s.f.pane.activeTabID == s.f.after.id)
            #expect(s.f.store.windows[0].selectedSessionID == s.f.front.id)
        }
    }

    @Test func itOpensBesideAViewThatThisTerminalOpened() throws {
        let s = try setup()
        let first = try open(s.f, .systemMetrics)
        let second = try open(s.f, .processStatus, ["pane": F.ids(first.id.uuidString)])
        #expect(s.f.session.tree.allPanes.map(\.id) == [s.f.pane.id, first.id, second.id, s.other.id])
        #expect((second.content as? ProcessStatusPaneContent)?.target == .followingTab(s.f.tab.id))
        #expect(s.f.session.tree.focusedPaneID == s.other.id)
        // A view takes no Tabs, and one that the user opened isn't the program's.
        try s.f.send(F.request(for: .tabNew, ["pane": F.ids(first.id.uuidString)]))
        #expect(s.f.answers.last?.status == .invalid)
        let users = try add(s.f, .server(F.server))
        for pane in [users, s.other] {
            let answer = try ask(s.f, .systemMetrics, ["pane": F.ids(pane.id.uuidString)])
            #expect(answer.status == .invalid && answer.field == "pane")
        }
    }

    @Test func theFolderIsTheAskingTabs() throws {
        let s = try setup()
        #expect((try open(s.f, .gitStatus).content as? GitStatusPaneContent)?.directoryPath == Self.folder)
        #expect((try open(s.f, .gitStatus, ["path": .string("~/Developer/Desk")]).content as? GitStatusPaneContent)?.directoryPath == "~/Developer/Desk")
        s.f.tab.workingDirectory = nil
        let answer = try ask(s.f, .gitStatus)
        #expect(answer.status == .invalid && answer.field == "path")
        #expect(views(s.f).count == 2)
    }

    @Test func processStatusFollowsTheAskingTab() throws {
        let s = try setup()
        #expect((try open(s.f, .processStatus).content as? ProcessStatusPaneContent)?.target == .followingTab(s.f.tab.id))
    }

    @Test func aPidIsPinned() throws {
        let s = try setup()
        let pane = try open(s.f, .processStatus, ["pid": .int(4_242)])
        #expect((pane.content as? ProcessStatusPaneContent)?.target == .pinned(4_242))
        #expect(pane.source == .server(F.server))
    }

    @Test func logsOpenWithTheFilter() throws {
        let s = try setup()
        let predicate = #"subsystem == "co.example.widget""#
        let content = try open(s.f, .logs, ["predicate": .string(predicate), "level": .string("info")]).content as? LogsPaneContent
        #expect(content?.settings == LogsStreamSettings(predicate: predicate, level: .info))
        // Batty's own rule: debug needs a process or a subsystem.
        let broad = try ask(s.f, .logs, ["predicate": .string(#"eventMessage CONTAINS "x""#), "level": .string("debug")])
        #expect(broad.status == .invalid && broad.field == "predicate")
        #expect(views(s.f).count == 1)
    }

    /// The server's text isn't run by `log` on this Mac or on another server.
    @Test(arguments: [true, false])
    func readFromLeavesTheProgramsFilterBehind(toThisMac: Bool) throws {
        let s = try setup()
        let source = toThisMac ? PaneSource.thisMac : .server(F.otherServer)
        let args: [String: ChannelJSON] = ["predicate": .string("process == \"make\""), "level": .string("info")]
        let pane = try open(s.f, .logs, args), edited = try open(s.f, .logs, args)
        try #require(s.f.store.readFrom(paneID: pane.id, source: source) && pane.source == source)
        #expect((pane.content as? LogsPaneContent)?.settings == LogsStreamSettings(predicate: ""))
        // One that the user typed goes along, as in a view of the user's.
        let own = LogsStreamSettings(predicate: "process == \"cc\"", level: .info)
        try #require(edited.content as? LogsPaneContent).apply(own)
        try #require(s.f.store.readFrom(paneID: edited.id, source: source))
        #expect((edited.content as? LogsPaneContent)?.settings == own)
    }

    // MARK: - Unique

    @Test func uniqueReusesAndIsNotCounted() throws {
        let s = try setup()
        let first = try open(s.f, .gitStatus)
        first.openedFor = nil
        for _ in 0..<(AppStateStore.programSplitLimit + 2) {
            let again = try #require(ask(s.f, .gitStatus, ["unique": .bool(true), "path": .string("/srv/other")]).result(as: ChannelPaneCreated.self))
            #expect(again == ChannelPaneCreated(paneID: first.id, created: false))
        }
        #expect(views(s.f).count == 1)
        #expect(s.f.store.recentProgramSplits[F.server.pin]?.count == 1)
        #expect(s.f.store.recentProgramChanges[F.server.pin]?.count == 1)
        // A view it only found isn't its own.
        #expect(first.openedFor == nil)
        #expect(try !close(s.f, first.id))
    }

    @Test func uniqueSurvivesARenamedServer() throws {
        let s = try setup()
        let first = try add(s.f, .server(RemoteServerRef(pin: F.server.pin, name: "studio")))
        #expect(try ask(s.f, .systemMetrics, ["unique": .bool(true)]).result(as: ChannelPaneCreated.self)?.paneID == first.id)
    }

    @Test func uniqueSkipsLocalHiddenAndOtherServersViews() throws {
        let s = try setup()
        let local = try add(s.f, .thisMac), others = try add(s.f, .server(F.otherServer))
        let hidden = try open(s.f, .systemMetrics)
        s.f.store.hidePane(id: hidden.id)
        try #require(hidden.isHidden)
        let fresh = try open(s.f, .systemMetrics, ["unique": .bool(true)])
        #expect(![local.id, others.id, hidden.id].contains(fresh.id))
    }

    // MARK: - Refused

    @Test func aMissingServiceIsNamed() throws {
        let names: [(PaneContentKind, String)] = [(.gitStatus, "git/1"), (.processStatus, "processes/1"), (.systemMetrics, "host/1"), (.logs, "logs/1+macos")]
        for (kind, name) in names {
            let s = try setup(capabilities: ["files/1", "logs/1+journald"])
            let answer = try ask(s.f, kind)
            #expect(answer.status == .failed && answer.message == "cameron doesn't offer \(name)")
            #expect(views(s.f).isEmpty)
            // Not known yet: the view opens and says it itself.
            let unknown = try setup(capabilities: nil)
            _ = try open(unknown.f, kind)
        }
    }

    @Test func aClosedGateFails() throws {
        let s = try setup()
        pair(s.f, [], capabilities: nil)
        let answer = try ask(s.f, .gitStatus)
        #expect(answer.status == .failed && answer.message == "Batty can't show views of cameron now")
        #expect(views(s.f).isEmpty)
    }

    /// Terminals and views share the limit.
    @Test func anEleventhNewPaneIsRefused() async throws {
        let s = try setup()
        let limit = AppStateStore.programSplitLimit
        s.f.serve([ProgramSplitTests.pane("theirs"), ProgramSplitTests.pane("late")])
        try await s.f.ask(["placement": .string("right")])
        try #require(s.f.statuses == [.ok])
        for _ in 1..<limit { _ = try open(s.f, .systemMetrics) }
        _ = await s.f.clock.advance(by: .seconds(15))
        let text = "too many new Panes and Tabs from this server; try again in 45 s"
        let refused = try ask(s.f, .gitStatus)
        #expect(refused.status == .failed && refused.message == text)
        try await s.f.ask(["ids": F.ids("late"), "placement": .string("right")])
        #expect(s.f.answers.last?.message == text)
        #expect(views(s.f).count == limit - 1)
        _ = await s.f.clock.advance(by: .seconds(45))
        _ = try open(s.f, .gitStatus)
    }

    @Test func neverOpensNothing() throws {
        let s = try setup()
        #expect(try ask(s.f, .gitStatus, policy: .never).status == .off)
        #expect(views(s.f).isEmpty)
    }

    @Test func aWatchingTabOpensNothing() throws {
        let s = try setup()
        s.f.tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "asking", connection: .live(.observer)))
        let args: [String: ChannelJSON] = ["view": .string("git-status")]
        try s.f.send(ChannelRequest.validate(try ChannelRequest(verb: ChannelVerb.paneSplit.rawValue, args: args).encoded()))
        #expect(views(s.f).isEmpty && s.f.answers.isEmpty)
    }

    @Test func theAnswerHoldsOnlyTheIDAndCreated() throws {
        let s = try setup()
        for unique in [false, true] {
            let answer = try ask(s.f, .gitStatus, ["unique": .bool(unique)])
            guard case .object(let fields)? = answer.result else { throw CancellationError() }
            #expect(Set(fields.keys) == ["paneID", "created"])
            #expect(answer.message == nil)
            let text = String(decoding: try #require(s.f.bytes.last), as: UTF8.self)
            #expect(!text.contains("website") && !text.contains("Client work"))
        }
    }

    // MARK: - Closing

    @Test func aViewItOpenedCanBeClosed() throws {
        let s = try setup()
        for kind in Self.kinds {
            let pane = try open(s.f, kind)
            #expect(try close(s.f, pane.id))
            #expect(views(s.f).isEmpty)
            #expect(try !close(s.f, pane.id), "it is gone already")
        }
        #expect(s.f.session.tree.allPanes.map(\.id) == [s.f.pane.id, s.other.id])
    }

    @Test func aViewOfTheUserCannotBeClosed() throws {
        let s = try setup()
        let users = try add(s.f, .server(F.server))
        let anothers = try open(s.f, .systemMetrics)
        anothers.openedFor = "another"
        // The user made these read something else.
        let switched = try open(s.f, .systemMetrics), moved = try open(s.f, .logs)
        for (pane, source) in [(switched, PaneSource.thisMac), (moved, .server(F.otherServer))] {
            let isSwitched = s.f.store.readFrom(paneID: pane.id, source: source) { kind, _ in RemoteViewUnavailablePaneContent(kind: kind, server: F.server) }
            try #require(isSwitched && pane.source == source && pane.openedFor == "asking")
        }
        for pane in [users, anothers, switched, moved, s.other, s.f.pane] {
            #expect(try !close(s.f, pane.id))
            #expect(s.f.session.tree.allPanes.contains { $0.id == pane.id })
        }
    }
}
