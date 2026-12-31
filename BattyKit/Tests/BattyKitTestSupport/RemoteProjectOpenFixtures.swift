// RemoteProjectOpenFixtures.swift

@testable import BattyHostTestSupport
@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import os
import Testing

/// Open on Remote (#0855): what opening a Project on a Belfry server builds, and
/// where ⌘T, ⌘D, the Tab bar's + and New Local Tab put new terminals.
@MainActor
final class RemoteProjectFixture {
    static let gordon = GatewayPairedServer(pin: "aa11", name: "Gordon's Mac mini", pairedAt: .distantPast, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil, shortName: "gordon")
    static let remoteRoot = "~/Developer/Batty"

    let testDefaults = TestDefaults()
    let base: URL
    let localRoot: URL
    let store: AppStateStore
    let directory: RemoteServerDirectory
    let data = FakeRemoteData()
    private(set) var requests: [(RemoteServerRef, RemoteTerminalRequest)] = []
    /// As stored: with one folder, and no server.
    private(set) var project: Project
    /// The place `open()` opens it at.
    let remote: ProjectRemote

    init(
        flag: Bool = true, optIn: Bool = true, localRootExists: Bool = false, startupCommand: String? = nil,
        plainSession: Bool = false, remoteRootIsTheLocalRoot: Bool = false,
        remoteViews: Bool = false, projectRuns: Bool = false, panes: [ProjectPane]? = nil, servers: [GatewayPairedServer]? = [RemoteProjectFixture.gordon],
        localKeyHashes: @escaping @Sendable () async -> Set<String> = { [] },
        runningInOwnBelfry: @escaping @Sendable (String, UUID) async -> Int? = { _, _ in nil }, localFolders: LocalFolders = .unhurried()
    ) throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("batty-remote-project-\(UUID().uuidString)")
        localRoot = base.appendingPathComponent("Batty")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        if localRootExists {
            try FileManager.default.createDirectory(at: localRoot.appendingPathComponent("repo"), withIntermediateDirectories: true)
        }
        let defaults = testDefaults.defaults
        defaults.set(optIn, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        defaults.set(false, forKey: SettingsPreference.systemNotificationsKey)
        let flags = FeatureFlags(sharedProjectImages: false, remoteTerminals: flag, remoteViews: remoteViews, projectRuns: projectRuns)
        let sessions = plainSession
            ? [SessionRuntime(tree: SplitTree(root: .leaf(PaneRuntime(tabs: [TabRuntime(workingDirectory: NSHomeDirectory(), hostBridgeFactory: .disabled)]))))]
            : []
        store = AppStateStore(sessions: sessions, localFolders: localFolders, preferences: defaults, projectsFileURL: base.appendingPathComponent("projects.json"), featureFlags: flags, remoteViewData: data)
        store.isBattyActiveProvider = { false }
        // A test about a limit sets its own clock afterwards and moves it.
        store.remoteListWaitClock = TestClock()
        store.projectRunClock = PollClock()
        store.arrangementClock = TestClock()
        directory = RemoteServerDirectory(
            calls: FakeGatewayCalls(), awaitConnected: { .disabled },
            gateOn: { SettingsPreference.remoteTerminalsEnabled(flags: flags, defaults: defaults) },
            localHostName: "x", defaults: TestDefaults().defaults, localKeyHashes: localKeyHashes,
            runningInOwnBelfry: runningInOwnBelfry)
        // Nil leaves the list unloaded, as right after launch.
        if let servers { directory.replace(with: servers) }
        store.remoteServerDirectory = directory
        var layout = ProjectLayout.preset(.mainLeftTwoRight, kinds: [.terminal, .gitStatus, .terminal])
        layout.root = layout.root.withPanes([
            .terminal(tabs: [
                ProjectTab(title: "build", workingDirectory: ".", startupCommand: startupCommand),
                ProjectTab(title: "src", workingDirectory: "src"),
            ]),
            ProjectPane(kind: .gitStatus, repositoryPath: "repo"),
            .terminal(tabs: [ProjectTab(workingDirectory: "docs")]),
        ])
        if let panes {
            layout = ProjectLayout(root: .split(direction: .horizontal, children: panes.map(ProjectLayoutNode.pane)))
        }
        remote = ProjectRemote(serverKeyHash: "aa11", serverName: "gordon.local", rootPath: remoteRootIsTheLocalRoot ? localRoot.path : Self.remoteRoot)
        project = Project(name: "Batty", rootPath: localRoot.path, layout: layout, runStartupCommandsOnOpen: startupCommand != nil)
        try store.projectStore.upsert(project)
        store.remoteTabSpecFactory = { [unowned self] server, request in
            requests.append((server, request))
            return RemoteTabSpec(server: server, request: request, channel: FakeRemoteChannel(), clock: TestClock())
        }
    }

    var defaults: UserDefaults { testDefaults.defaults }

    func open() throws -> SessionRuntime {
        try store.openProject(id: project.id, onServer: remote, contentFactory: nil).session
    }

    func window(of session: SessionRuntime) throws -> WindowRuntime {
        try #require(store.windows.first { $0.sessions.contains { $0.id == session.id } })
    }

    var slotRequests: [ProjectSlotRequest] {
        requests.compactMap { if case .projectSlot(let slot) = $0.1 { slot } else { nil } }
    }

    var lastCreate: (folder: String?, labels: [String: String], tags: [String])? {
        requests.last.flatMap { if case .create(let folder, _, let labels, let tags, _) = $0.1 { (folder, labels, tags) } else { nil } }
    }

    func tearDown() {
        testDefaults.tearDown()
        try? FileManager.default.removeItem(at: base)
    }
}
