// ProgramProjectFixture.swift

@testable import BattyChannelCore
@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// `project.create` and `project.edit` from a remote Tab, saved in a real Projects file. The
/// requesting Tab's Session isn't the selected one.
@MainActor
final class ProgramProjectFixture {
    let world: ProjectBackgroundFixture
    let f = ProgramChangeFixture()
    let tab: TabRuntime
    let mine: SessionRuntime
    let other: SessionRuntime
    let store: AppStateStore
    /// Drafts handed to the Project Editor, which must never happen.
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
        store.showProgramDraft = { [unowned self] _, _, review in
            shownCount += 1
            review.end(.closed)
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
        #expect(try f.offers(tab).offer == nil && !f.offers(tab).isBusy)
    }

    /// Sends a request and gives its answer, which comes without a question and without the editor.
    @discardableResult
    func answer(_ verb: ChannelVerb, _ args: [String: ChannelJSON]) async throws -> (status: ChannelStatus, project: ChannelProject?, answer: ChannelAnswer) {
        let answer = try await f.answer(after: { try send(verb, args) })
        #expect(shownCount == 0)
        #expect(tab.remote?.notice == nil && store.bellFeed.entries.isEmpty)
        return (answer.status, answer.result(as: ChannelProject.self), answer)
    }

    static let orbit: [String: ChannelJSON] = [
        "background-set": .string("Deep Space"), "background-image": .string("Orbit at Sunrise"), "opacity": .int(60),
    ]
    static let orbitURL = URL(string: "https://batty.sstools.co/backgrounds/orbit.png")!

    /// Sends a request that names Orbit at Sunrise, does `meanwhile` while it downloads, and gives
    /// the answer.
    func whileDownloading(
        _ verb: ChannelVerb, _ args: [String: ChannelJSON] = [:], _ meanwhile: () throws -> Void
    ) async throws -> ChannelAnswer {
        try await world.loadBuiltInPictures(into: store.backgroundImages.hosted, downloading: [])
        world.catalogFetcher.hold(Self.orbitURL)
        let fetches = world.catalogFetcher.requests.count
        try send(verb, Self.orbit.merging(args) { $1 })
        try #require(await world.catalogFetcher.waitForRequests(fetches + 1))
        #expect(f.answers.isEmpty)
        try meanwhile()
        return try await f.answer(after: { world.catalogFetcher.release(Self.orbitURL) })
    }

    var storedBytes: Data? { try? Data(contentsOf: world.projectsFile) }

    func text(at index: Int = 0) -> String { String(decoding: f.bytes[index], as: UTF8.self) }
}
