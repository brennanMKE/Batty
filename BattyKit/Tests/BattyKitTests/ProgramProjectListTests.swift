// ProgramProjectListTests.swift

@testable import BattyChannelCore
@testable import BattyKit
import Foundation
import GatewayProtocol
import Testing

/// `project list` in a remote terminal: the Projects that open on its own server, and no word of others.
@MainActor
struct ProgramProjectListTests {
    private typealias F = ProgramChangeFixture

    /// Saves one that opens on `server`, with Panes of `kinds`, and a folder on this Mac.
    @discardableResult
    private func save(
        _ p: ProgramProjectFixture, _ name: String, on server: RemoteServerRef = F.server, folder: String = "~/Developer/site", opensThere: Bool = true,
        kinds: [PaneContentKind] = [.terminal, .terminal]
    ) throws -> Project {
        let panes: [ProjectPane] = kinds.map { $0 == .terminal ? .terminal(tabs: [ProjectTab(startupCommand: "make HIDDEN-COMMAND")]) : ProjectPane(kind: $0) }
        let project = Project(
            name: name, rootPath: "/Users/someone/HIDDEN-ROOT/\(name)", color: .violet, symbol: .hammer,
            layout: ProjectLayout(root: .split(direction: .horizontal, children: panes.map(ProjectLayoutNode.pane))),
            remote: ProjectRemote(serverKeyHash: server.pin, serverName: server.name, rootPath: folder), opensOn: opensThere ? .remote : .thisMac)
        try p.store.projectStore.upsert(project)
        return project
    }

    private func pair(_ p: ProgramProjectFixture, _ servers: [RemoteServerRef]) {
        p.store.remoteServerDirectory.replace(with: servers.map {
            GatewayPairedServer(pin: $0.pin, name: $0.name, pairedAt: .distantPast, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil, shortName: $0.name)
        })
    }

    private func list(_ p: ProgramProjectFixture) async throws -> ChannelProjectList {
        let answer = try await p.answer(.projectList, [:]).answer
        #expect(answer.status == .ok, "\(answer.message ?? "")")
        return try #require(answer.result(as: ChannelProjectList.self))
    }

    @Test func onlyThisServersProjectsAreListed() async throws {
        let p = try ProgramProjectFixture()
        let namesake = RemoteServerRef(pin: "PIN-NAMESAKE", name: F.server.name)
        pair(p, [F.server, F.otherServer, namesake])
        let mine = try save(p, "Site")
        for (index, server) in [F.otherServer, namesake, RemoteServerRef(pin: "PIN-GONE", name: F.server.name)].enumerated() { try save(p, "Other \(index)", on: server) }
        let list = try await list(p)
        #expect(list.projects == [ChannelProjectList.Project(
            id: mine.id, name: "Site", folder: "~/Developer/site", color: "violet", symbol: "hammer", panes: 2, isOpen: false, opens: true)])
        #expect(list.server == "cameron" && list.omitted == nil)
    }

    /// Server is set, and Open on is this Mac. Also while a Session of it is on the server.
    @Test func aProjectThatOpensOnThisMacIsNotListed() async throws {
        let p = try ProgramProjectFixture()
        let project = try save(p, "Site", opensThere: false)
        #expect(try await list(p).projects.isEmpty)
        p.mine.projectID = project.id
        p.mine.remoteHome = SessionRemoteHome(server: F.server, folder: "~/Developer/site", localRoot: nil)
        #expect(try await list(p).projects.isEmpty)
    }

    /// The server is Belfry on this Mac, so the Project opens in a folder of this Mac.
    @Test func aProjectOfThisMacAsTheServerIsNotListed() async throws {
        let p = try ProgramProjectFixture()
        try save(p, "Site")
        #expect(try await list(p).projects.count == 1)
        RemoteCreateMemory.setOwnServerKeyHashes([F.server.pin], defaults: p.world.testDefaults.defaults)
        #expect(p.store.remoteServerDirectory.ownServerKeyHashes == [F.server.pin])
        #expect(try await list(p).projects.isEmpty)
    }

    /// The answer has the same bytes, whatever else is saved here.
    @Test(arguments: [true, false]) func nothingTellsOfOthers(hasOneOfItsOwn: Bool) async throws {
        let p = try ProgramProjectFixture()
        pair(p, [F.server, F.otherServer])
        if hasOneOfItsOwn { try save(p, "Site") }
        let alone = try await list(p)
        try save(p, "Secret client", on: F.otherServer)
        try save(p, "Site 2", on: F.otherServer)
        try save(p, "Taxes", opensThere: false)
        _ = try p.link([], name: "Diary")
        #expect(p.projects.count == (hasOneOfItsOwn ? 5 : 4))
        let among = try await list(p)
        #expect(try ChannelJSON.compactData(among) == ChannelJSON.compactData(alone))
        #expect(p.f.bytes[0].count == p.f.bytes[1].count)
    }

    @Test func noPathOfThisMacIsInTheAnswer() async throws {
        let p = try ProgramProjectFixture()
        try save(p, "Site", kinds: [.terminal, .storage])
        #expect(try await list(p).projects.first?.opens == false)
        for word in ["HIDDEN", "Users", "PIN-", "make"] { #expect(!p.text().contains(word), "\(word)") }
        #expect(p.text().contains("~\\/Developer\\/site") || p.text().contains("~/Developer/site"))
    }

    @Test func anUnreadableFileNamesNoPath() async throws {
        let p = try ProgramProjectFixture()
        try save(p, "Site")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: p.world.projectsFile.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: p.world.projectsFile.path) }
        let tab = p.f.remoteTab()
        let store = p.world.appStore(sessions: [p.f.session([tab])], featureFlags: p.store.featureFlags, data: FakeRemoteData())
        store.remoteServerDirectory = p.store.remoteServerDirectory
        try #require(store.projectFileProblemForXPC()?.contains(p.world.projectsFile.path) == true)
        for (verb, args) in [(ChannelVerb.projectList, [:]), (.projectOpen, ["name": ChannelJSON.string("Site")])] {
            let answer = try p.f.answer(verb, args, from: tab, to: store)
            #expect(answer.status == .failed && answer.message == "Batty can't read its Projects")
        }
    }

    /// An empty list would say that there are none.
    @Test func beforeTheServersAreKnownItSaysSo() async throws {
        let p = try ProgramProjectFixture()
        try save(p, "Site")
        pair(p, [F.otherServer])
        let answer = try await p.answer(.projectList, [:]).answer
        #expect(answer.status == .failed && answer.message == "Batty isn't ready to open Projects on cameron; try again in a moment")
    }

    @Test func aLongListFits() async throws {
        let p = try ProgramProjectFixture()
        for index in 0..<120 { try save(p, "Site \(index) " + String(repeating: "é", count: 60), folder: "~/" + String(repeating: "f", count: 80)) }
        try save(p, "Elsewhere", opensThere: false)
        let list = try await list(p)
        #expect(!list.projects.isEmpty && list.projects.count < 120)
        #expect(list.omitted == 120 - list.projects.count)
        #expect(p.f.bytes[0].count <= ChannelLimits.maxBytes)
    }

    @Test func anOpenOneIsMarkedOnlyWhenItIsOnThisServer() async throws {
        let p = try ProgramProjectFixture()
        let project = try save(p, "Site")
        p.other.projectID = project.id
        #expect(try await list(p).projects.first?.isOpen == false, "that Session is on this Mac")
        p.mine.projectID = project.id
        p.mine.remoteHome = SessionRemoteHome(server: F.server, folder: "~/Developer/site", localRoot: nil)
        #expect(try await list(p).projects.first?.isOpen == true)
    }

    /// Each kind of Pane is decided; the ones about a folder or a computer read the server only with remote views.
    @Test func whichPanesReadThisMac() {
        let always: Set<PaneContentKind> = [.storage, .lmStudioDashboard, .unavailable]
        for kind in PaneContentKind.allCases {
            let layout = ProjectLayout(root: .split(direction: .horizontal, children: [
                .pane(.terminal(tabs: [ProjectTab()])), .pane(kind == .terminal ? .terminal(tabs: [ProjectTab()]) : ProjectPane(kind: kind)),
            ]))
            #expect(ProgramProjectRule.readsThisMac(layout, hasRemoteViews: true) == always.contains(kind), "\(kind)")
            #expect(ProgramProjectRule.readsThisMac(layout, hasRemoteViews: false) == (kind != .terminal), "\(kind)")
        }
    }
}
