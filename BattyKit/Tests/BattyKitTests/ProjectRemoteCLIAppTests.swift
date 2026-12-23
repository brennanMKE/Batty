// ProjectRemoteCLIAppTests.swift

import BattyXPCCore
import Foundation
import GatewayProtocol
import Testing
@testable import BattyKit

/// The app side of `project create`/`edit`'s remote fields (#0911).
@MainActor
struct ProjectRemoteCLIAppTests {
    static let pinTwinA = GatewayPairedServer(pin: "dd44dd44aa", name: "Twin A", pairedAt: .distantPast, lastConnectedAt: nil,
                                              addresses: [], lastWorkingAddress: nil, shortName: "twina")
    static let pinTwinB = GatewayPairedServer(pin: "dd44dd44bb", name: "Twin B", pairedAt: .distantPast, lastConnectedAt: nil,
                                              addresses: [], lastWorkingAddress: nil, shortName: "twinb")

    private func makeStore(_ f: ProjectBackgroundFixture, flag: Bool = true, optIn: Bool = true,
                       servers: [GatewayPairedServer] = [RemoteCLIFixture.gordon, RemoteCLIFixture.joe]) -> AppStateStore {
        f.testDefaults.defaults.set(optIn, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        let store = f.appStore(featureFlags: FeatureFlags(sharedProjectImages: false, remoteTerminals: flag))
        let directory = RemoteServerDirectory(calls: FakeGatewayCalls(), awaitConnected: { .disabled }, gateOn: { true }, localHostName: "x", defaults: TestDefaults().defaults)
        directory.replace(with: servers)
        store.remoteServerDirectory = directory
        return store
    }

    private func reply(_ outcome: CLIOutcome<ProjectWriteReply>) -> ProjectWriteReply? {
        if case .success(let reply) = outcome { return reply }
        if case .failure(let message) = outcome { Issue.record("failed: \(message)") }
        return nil
    }

    private func failure(_ outcome: CLIOutcome<ProjectWriteReply>) -> String? {
        if case .failure(let message) = outcome { return message }
        return nil
    }

    private func remoteProject(_ f: ProjectBackgroundFixture, opensOn: ProjectOpensOn = .remote) -> Project {
        var project = f.project(name: "Remote", background: nil)
        project.remote = ProjectRemote(serverKeyHash: RemoteCLIFixture.gordon.pin, serverName: "gordon", rootPath: "/srv/remote")
        project.opensOn = opensOn
        return project
    }

    @Test func createWithRemoteSavesWhatTheEditorWould() async throws {
        let f = try ProjectBackgroundFixture()
        let store = makeStore(f)
        let request = ProjectWriteRequest(name: "RemoteTest", remoteServer: "gordon", remoteRoot: "~/Developer/Batty", opensOn: "remote")
        let made = try #require(reply(await store.createProjectForXPC(request)))
        #expect(made.remote == ProjectRemotePayload(server: "gordon", pin: RemoteCLIFixture.gordon.pin, rootPath: "~/Developer/Batty"))
        #expect(made.opensOn == "remote")
        let saved = try #require(store.projectStore.project(named: "RemoteTest"))
        #expect(saved.remote == ProjectRemote(serverKeyHash: RemoteCLIFixture.gordon.pin, serverName: "gordon", rootPath: "~/Developer/Batty"))
        #expect(saved.opensRemotely)
        #expect(saved.rootPath == "" && made.rootPath == "")
        let draft = ProjectDraft(stored: saved)
        #expect(draft.remote == saved.remote && draft.opensOn == .remote)
        #expect(draft.makeProject().remote == saved.remote)
    }

    @Test(arguments: ["gordon.example.net", "aa11aa11", "AA11AA11AA11"])
    func remoteByHostnameAndPinPrefixStoresTheFullPin(typed: String) async throws {
        let f = try ProjectBackgroundFixture()
        let store = makeStore(f)
        _ = try #require(reply(await store.createProjectForXPC(ProjectWriteRequest(name: "R", rootPath: f.root.path, remoteServer: typed))))
        let saved = try #require(store.projectStore.project(named: "R"))
        #expect(saved.remote?.serverKeyHash == RemoteCLIFixture.gordon.pin)
        #expect(saved.remote?.serverName == "gordon")
        #expect(saved.opensOn == .thisMac)
    }

    @Test func unknownAndAmbiguousServersFailAndSaveNothing() async throws {
        let f = try ProjectBackgroundFixture()
        let store = makeStore(f, servers: [RemoteCLIFixture.gordon, Self.pinTwinA, Self.pinTwinB])
        try store.projectStore.upsert(f.project(name: "Local", background: nil))
        let before = try Data(contentsOf: f.projectsFile)
        let unknown = try #require(failure(await store.editProjectForXPC(ProjectWriteRequest(target: "Local", remoteServer: "nobody"))))
        #expect(unknown.hasPrefix("remote: no paired server named \"nobody\""))
        let ambiguous = try #require(failure(await store.editProjectForXPC(ProjectWriteRequest(target: "Local", remoteServer: "dd44dd44"))))
        #expect(ambiguous.hasPrefix("remote: \"dd44dd44\" matches more than one paired server"))
        #expect(try Data(contentsOf: f.projectsFile) == before)
    }

    @Test func noPairedServerFails() async throws {
        let f = try ProjectBackgroundFixture()
        let store = makeStore(f, servers: [])
        let message = try #require(failure(await store.createProjectForXPC(ProjectWriteRequest(name: "R", rootPath: f.root.path, remoteServer: "gordon"))))
        #expect(message.hasPrefix("remote: no paired servers"))
        #expect(store.projectStore.project(named: "R") == nil)
    }

    private static let everyRemoteField: [ProjectWriteRequest] = [
        ProjectWriteRequest(target: "Remote", remoteServer: "gordon"),
        ProjectWriteRequest(target: "Remote", remoteRoot: "~/b"),
        ProjectWriteRequest(target: "Remote", opensOn: "this-mac"),
        ProjectWriteRequest(target: "Remote", clearRemote: true),
    ]

    @Test func everyRemoteFieldRefusedWithFlagOff() async throws {
        let f = try ProjectBackgroundFixture()
        let store = makeStore(f, flag: false)
        try store.projectStore.upsert(remoteProject(f))
        let before = try Data(contentsOf: f.projectsFile)
        for request in Self.everyRemoteField {
            let message = try #require(failure(await store.editProjectForXPC(request)))
            #expect(message == "remote: remote terminals aren't available in this build")
        }
        #expect(try Data(contentsOf: f.projectsFile) == before)
    }

    @Test func everyRemoteFieldRefusedWithOptInOff() async throws {
        let f = try ProjectBackgroundFixture()
        let store = makeStore(f, optIn: false)
        try store.projectStore.upsert(remoteProject(f))
        let before = try Data(contentsOf: f.projectsFile)
        for request in Self.everyRemoteField {
            let message = try #require(failure(await store.editProjectForXPC(request)))
            #expect(message == "remote: \(AppStateStore.remoteFeatureOffMessage)")
        }
        #expect(try Data(contentsOf: f.projectsFile) == before)
    }

    @Test func plainEditOfARemoteProjectNeedsNoGate() async throws {
        let f = try ProjectBackgroundFixture()
        let store = makeStore(f, optIn: false)
        try store.projectStore.upsert(remoteProject(f))
        _ = try #require(reply(await store.editProjectForXPC(ProjectWriteRequest(target: "Remote", color: "red"))))
        let saved = try #require(store.projectStore.project(named: "Remote"))
        #expect(saved.color == .red)
        #expect(saved.remote?.rootPath == "/srv/remote")
        #expect(saved.opensOn == .remote)
    }

    @Test func editNoRemoteClears() async throws {
        let f = try ProjectBackgroundFixture()
        let store = makeStore(f)
        try store.projectStore.upsert(remoteProject(f))
        let made = try #require(reply(await store.editProjectForXPC(ProjectWriteRequest(target: "Remote", clearRemote: true))))
        #expect(made.remote == nil && made.opensOn == "this-mac")
        let saved = try #require(store.projectStore.project(named: "Remote"))
        #expect(saved.remote == nil && saved.opensOn == .thisMac)
    }

    @Test func anEditWithRemoteKeepsAChangeSavedWhileTheServersLoad() async throws {
        let f = try ProjectBackgroundFixture()
        let store = makeStore(f)
        let gate = AsyncGate()
        defer { gate.open() }
        let calls = FakeGatewayCalls()
        calls.answer("servers", with: .success(.servers([RemoteCLIFixture.gordon])))
        let connected = RemoteServerDirectoryTests.connected
        store.remoteServerDirectory = RemoteServerDirectory(
            calls: calls, awaitConnected: { await gate.enterAndWait(); return connected },
            gateOn: { true }, localHostName: "x", defaults: f.testDefaults.defaults, clock: TestClock())
        try store.projectStore.upsert(f.project(name: "Local", background: nil))

        let edit = Task { await store.editProjectForXPC(ProjectWriteRequest(target: "Local", remoteServer: "gordon", remoteRoot: "~/b")) }
        try #require(await awaitMainQueueBoundedValue { await gate.waitUntilEntered(); return true } == true)
        _ = try #require(reply(await store.editProjectForXPC(ProjectWriteRequest(target: "Local", color: "red"))))
        gate.open()
        let outcome = try #require(await awaitTaskValueBounded(edit))
        #expect(reply(outcome) != nil)

        let saved = try #require(store.projectStore.project(named: "Local"))
        #expect(saved.color == .red)
        #expect(saved.remote?.serverKeyHash == RemoteCLIFixture.gordon.pin)
    }

    @Test func editRemoteReportsAppliesOnNextOpen() async throws {
        let f = try ProjectBackgroundFixture()
        let store = makeStore(f)
        try store.projectStore.upsert(remoteProject(f))
        let changed = try #require(reply(await store.editProjectForXPC(ProjectWriteRequest(target: "Remote", opensOn: "this-mac"))))
        #expect(changed.appliesOnNextOpen == ["remote"])
        #expect(changed.opensOn == "this-mac")
        let same = try #require(reply(await store.editProjectForXPC(ProjectWriteRequest(target: "Remote", color: "red"))))
        #expect(same.appliesOnNextOpen.isEmpty)
    }

    @Test func createOnAServerLeavesTheFolderEmpty() async throws {
        let f = try ProjectBackgroundFixture()
        let store = makeStore(f)
        let missing = f.base.appendingPathComponent("not-here").path
        let request = ProjectWriteRequest(name: "R", remoteServer: "gordon", remoteRoot: missing, opensOn: "remote")
        let made = try #require(reply(await store.createProjectForXPC(request)))
        #expect(made.rootPath == "" && made.warnings.isEmpty)
        #expect(store.projectStore.project(named: "R")?.hasLocalFolder == false)
        let named = ProjectWriteRequest(name: "Named", rootPath: missing, remoteServer: "gordon", remoteRoot: missing, opensOn: "remote")
        let kept = try #require(reply(await store.createProjectForXPC(named)))
        #expect(kept.rootPath == missing)
        #expect(kept.warnings == ["path: This folder isn't on this Mac. Tabs open on gordon."])
    }

    @Test func createWithARemoteNeedsNoPathForThisMac() async throws {
        let f = try ProjectBackgroundFixture()
        let store = makeStore(f)
        let made = try #require(reply(await store.createProjectForXPC(ProjectWriteRequest(name: "R", remoteServer: "gordon", remoteRoot: "~/b", opensOn: "this-mac"))))
        #expect(made.rootPath == "" && made.opensOn == "this-mac")
        #expect(made.warnings == ["path: There is no folder on this Mac. Batty asks for one when the Project opens here."])
    }

    @Test func noPathClearsTheFolderAndNeedsARemote() async throws {
        let f = try ProjectBackgroundFixture()
        let store = makeStore(f, optIn: false)
        try store.projectStore.upsert(remoteProject(f))
        try store.projectStore.upsert(f.project(name: "Local", background: nil))
        let cleared = try #require(reply(await store.editProjectForXPC(ProjectWriteRequest(target: "Remote", clearRoot: true))))
        #expect(cleared.rootPath == "")
        let saved = try #require(store.projectStore.project(named: "Remote"))
        #expect(saved.rootPath == "" && saved.remote == remoteProject(f).remote && saved.opensOn == .remote)
        let before = try Data(contentsOf: f.projectsFile)
        #expect(failure(await store.editProjectForXPC(ProjectWriteRequest(target: "Local", clearRoot: true))) == "path: Choose the Project's root folder.")
        #expect(try Data(contentsOf: f.projectsFile) == before)
        _ = try #require(reply(await store.editProjectForXPC(ProjectWriteRequest(target: "Remote", rootPath: f.root.path))))
        #expect(store.projectStore.project(named: "Remote")?.rootPath == f.root.path)
    }

    @Test func listJSONNeverHoldsTheStoredForm() async throws {
        let f = try ProjectBackgroundFixture()
        let store = makeStore(f)
        var project = remoteProject(f)
        project.rootPath = ""
        try store.projectStore.upsert(project)
        let list = store.projectListReplyForXPC()
        #expect(list.projects.map(\.rootPath) == [""])
        let edited = try #require(reply(await store.editProjectForXPC(ProjectWriteRequest(target: "Remote", color: "red"))))
        let clash = try #require(failure(await store.createProjectForXPC(ProjectWriteRequest(name: "Remote", rootPath: f.root.path))))
        #expect(clash.contains("root gordon:/srv/remote,"))
        let encoder = JSONEncoder()
        for text in [String(decoding: try encoder.encode(list), as: UTF8.self), String(decoding: try encoder.encode(edited), as: UTF8.self), clash] {
            #expect(!text.contains("no-local-folder"))
        }
    }

    /// No panel is asked for: only `ProjectOpenPresenter` shows one.
    @Test func openWithoutAFolderNamesThePathOption() async throws {
        let f = try ProjectBackgroundFixture()
        let store = makeStore(f)
        var project = remoteProject(f, opensOn: .thisMac)
        project.rootPath = ""
        try store.projectStore.upsert(project)
        let sessions = store.windows.flatMap(\.sessions).count
        var outcomes: [AppStateStore.ProjectOpenXPCOutcome] = []
        store.openProjectForXPC(name: "remote", openNew: false) { outcomes.append($0) }
        await awaitTaskBounded(store.projectOpenTask)
        #expect(outcomes == [.failed("\"Remote\" has no folder on this Mac; set one with: batty project edit \"Remote\" --path <folder>")])
        #expect(store.windows.flatMap(\.sessions).count == sessions)
    }

    @Test func listAndWriteRepliesCarryRemoteOnlyWithTheFlag() async throws {
        let f = try ProjectBackgroundFixture()
        let off = makeStore(f, flag: false)
        try off.projectStore.upsert(remoteProject(f))
        let entry = try #require(off.projectListReplyForXPC().projects.first)
        #expect(entry.remote == nil && entry.opensOn == nil)
        let encoder = JSONEncoder()
        let text = String(decoding: try encoder.encode(entry), as: UTF8.self)
        #expect(!text.contains("\"remote\"") && !text.contains("opensOn"))
        let edited = try #require(reply(await off.editProjectForXPC(ProjectWriteRequest(target: "Remote", color: "red"))))
        #expect(edited.remote == nil && edited.opensOn == nil)

        let on = makeStore(f)
        let listed = try #require(on.projectListReplyForXPC().projects.first)
        #expect(listed.remote == ProjectRemotePayload(server: "gordon", pin: RemoteCLIFixture.gordon.pin, rootPath: "/srv/remote"))
        #expect(listed.opensOn == "remote")
    }

    @Test func remoteEditOfASharedProjectPublishesARemoteAwareRecord() async throws {
        let f = try ProjectBackgroundFixture()
        let store = makeStore(f)
        let backend = SwitchableProjectSyncBackend()
        store.projectSyncBackendFactory = { backend }
        var shared = f.project(name: "Shared", background: nil)
        shared.isShared = true
        try store.projectStore.upsert(shared)
        let before = backend.published.count
        _ = try #require(reply(await store.editProjectForXPC(ProjectWriteRequest(target: "Shared", remoteServer: "gordon", remoteRoot: "~/b", opensOn: "remote"))))
        #expect(backend.published.count == before + 1)
        let record = try #require(backend.published.last)
        #expect(record.remote?.serverKeyHash == RemoteCLIFixture.gordon.pin)
        #expect(record.needsRemoteAwareReader)
    }

    @Test func relativeRemoteFolderFailsNamingRemoteRoot() async throws {
        let f = try ProjectBackgroundFixture()
        let store = makeStore(f)
        try store.projectStore.upsert(remoteProject(f))
        let message = try #require(failure(await store.editProjectForXPC(ProjectWriteRequest(target: "Remote", remoteRoot: "src/b"))))
        #expect(message.hasPrefix("remote-root: "))
        #expect(store.projectStore.project(named: "Remote")?.remote?.rootPath == "/srv/remote")
    }
}
