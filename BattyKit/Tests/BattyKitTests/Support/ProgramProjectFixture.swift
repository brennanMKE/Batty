// ProgramProjectFixture.swift

@testable import BattyChannelCore
@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// `project.create` and `project.edit` from a remote Tab, answered through a real Project Editor
/// model without a window. The requesting Tab's Session isn't the selected one.
@MainActor
final class ProgramProjectFixture {
    let world: ProjectBackgroundFixture
    let f = ProgramChangeFixture()
    let tab: TabRuntime
    let mine: SessionRuntime
    let other: SessionRuntime
    let store: AppStateStore
    let model: ProjectEditorViewModel
    private let shown = AsyncMailbox<Bool>()
    private(set) var shownCount = 0

    var projects: [Project] { store.projectStore.projects }

    /// With `live`, the Tab takes its requests from that server's stream, as in the app.
    init(folder: String = "/srv/HIDDEN-ROOT/app", beside: (ProgramChangeFixture) -> [TabRuntime] = { _ in [] }, named: Bool = true,
         live: (server: RemoteServerRef, channel: any RemoteGatewayChannel)? = nil) throws {
        let server = live?.server ?? ProgramChangeFixture.server
        world = try ProjectBackgroundFixture()
        if let live { tab = f.requestingTab(live.server, channel: live.channel) } else { tab = f.remoteTab(title: "claude") }
        tab.applyReportedWorkingDirectory(folder)
        mine = f.session([tab] + beside(f), pinned: named)
        other = world.session()
        world.testDefaults.defaults.set(true, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        world.testDefaults.defaults.set(false, forKey: SettingsPreference.systemNotificationsKey)
        store = world.appStore(sessions: [other, mine], featureFlags: FeatureFlags(sharedProjectImages: false, remoteTerminals: true, remoteViews: true))
        store.isBattyActiveProvider = { false }
        store.nameSuggester = nil
        let directory = RemoteServerDirectory(
            calls: FakeGatewayCalls(), awaitConnected: { .disabled }, gateOn: { true }, localHostName: "x",
            defaults: world.testDefaults.defaults, localKeyHashes: { [] })
        directory.replace(with: [GatewayPairedServer(
            pin: server.pin, name: server.name, pairedAt: .distantPast, lastConnectedAt: nil, addresses: [],
            lastWorkingAddress: nil, shortName: server.name)])
        store.remoteServerDirectory = directory
        store.windows[0].selectedSessionID = other.id
        f.dress(mine, in: store)
        model = ProjectEditorViewModel(
            store: store.projectStore, backgrounds: store.projectBackgrounds, featureFlags: store.featureFlags,
            remoteServers: { [store] in store.remoteServerDirectory.servers }, remoteGateOpen: { true })
        ProjectEditorWindowController.connectSaves(of: model, to: store)
        store.showProgramDraft = { [unowned self] _, draft, review in
            shownCount += 1
            model.requestNavigation(.newDraft(draft, review: review))
            shown.put(true)
        }
        if live != nil { store.wireProgramRequests(tab) }
    }

    /// Stores a Project with no default look, and makes `sessions` Sessions of it. It opens on this
    /// Mac, unless `opensOnServer`.
    func link(_ sessions: [SessionRuntime], name: String = "Help Desk", background: TerminalBackgroundSettings? = nil, opensOnServer: Bool = false) throws -> Project {
        var project = Project(
            name: name, rootPath: world.root.path, color: .pink, symbol: .chip, layout: .preset(.threeRows), notificationsMuted: true)
        project.background = background
        if opensOnServer {
            project.remote = ProjectRemote(serverKeyHash: ProgramChangeFixture.server.pin, serverName: "cameron", rootPath: "~/Desk")
            project.opensOn = .remote
        }
        try store.projectStore.upsert(project)
        project = try #require(store.projectStore.project(id: project.id))
        for session in sessions {
            store.windows[0].applyProjectIdentity(project, to: session)
            store.seedProjectBackground(project, on: session)
            session.setProjectBase(project)
        }
        return project
    }

    func send(_ verb: ChannelVerb, _ args: [String: ChannelJSON]) throws {
        let args = verb == .projectCreate ? args.merging(["from-session": .bool(true)]) { $1 } : args
        try f.send(verb, args, from: tab, to: store)
    }

    func question() throws -> RemoteRequestQuestion { try #require(try f.question(tab)) }

    /// Clicks **Review…** and gives the draft once the editor has it.
    @discardableResult
    func review() async throws -> ProjectDraft {
        while !shown.buffered.isEmpty { _ = await shown.next() }
        try f.allow(tab)
        return try await nextDraft()
    }

    /// The next draft that the editor gets.
    func nextDraft() async throws -> ProjectDraft {
        try #require(await shown.next() == true)
        return try #require(model.draft)
    }

    /// The answer to a request that has ended by now.
    func answer() throws -> (status: ChannelStatus, project: ChannelProject?) {
        try #require(f.answers.count == 1)
        return (f.answers[0].status, f.answers[0].result(as: ChannelProject.self))
    }

    func text(at index: Int = 0) -> String { String(decoding: f.bytes[index], as: UTF8.self) }
}
