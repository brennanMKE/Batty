// ProjectRemoteCLIAppTests.swift

import BattyXPCCore
import Foundation
import GatewayProtocol
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

/// The app side of `project create`/`edit`'s options for a server (#0911), of which nothing is
/// saved (#1349).
@MainActor
struct ProjectRemoteCLIAppTests {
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

    private static let gordon = RemoteCLIFixture.gordon.pin
    private static let ignored = "a Project doesn't store where it opens; use `batty project open NAME --server HOST`"

    /// Opened on gordon before.
    private func opened(_ f: ProjectBackgroundFixture) -> Project {
        var project = f.project(name: "Remote", background: nil)
        project.hosts[Self.gordon] = ProjectHostUse(approvedHash: "there", lastOpenedAt: Date(timeIntervalSince1970: 1_000))
        return project
    }

    /// Each old option, with the switches that used to refuse it: it is accepted, changes nothing
    /// of the Project, and the reply says so.
    @Test(arguments: [(true, true), (true, false), (false, true)])
    func everyOldOptionIsAcceptedAndSavesNothing(flag: Bool, optIn: Bool) async throws {
        let f = try ProjectBackgroundFixture()
        let store = makeStore(f, flag: flag, optIn: optIn)
        try store.projectStore.upsert(opened(f))
        let stored = try #require(store.projectStore.project(named: "Remote"))
        for request in [
            ProjectWriteRequest(target: "Remote", remoteServer: "gordon"), ProjectWriteRequest(target: "Remote", remoteServer: "nobody"),
            ProjectWriteRequest(target: "Remote", remoteRoot: "~/b"), ProjectWriteRequest(target: "Remote", opensOn: "this-mac"),
            ProjectWriteRequest(target: "Remote", opensOn: "remote"), ProjectWriteRequest(target: "Remote", clearRemote: true),
        ] {
            let made = try #require(reply(await store.editProjectForXPC(request)))
            #expect(made.remote == nil && made.opensOn == "this-mac" && made.appliesOnNextOpen.isEmpty, "\(request)")
            #expect(made.warnings.contains { $0.contains(Self.ignored) }, "\(made.warnings)")
            var saved = try #require(store.projectStore.project(named: "Remote"))
            saved.modifiedAt = stored.modifiedAt
            #expect(saved == stored, "\(request)")
        }
        // Without one the reply has no word of a server.
        let plain = try #require(reply(await store.editProjectForXPC(ProjectWriteRequest(target: "Remote", color: "red"))))
        #expect(plain.opensOn == nil && !plain.warnings.contains { $0.contains(Self.ignored) })
        #expect(!String(decoding: try JSONEncoder().encode(plain), as: UTF8.self).contains("opensOn"))
    }

    @Test func createTakesTheServersFolderWithoutAPath() async throws {
        let f = try ProjectBackgroundFixture()
        let store = makeStore(f, optIn: false)
        let made = try #require(reply(await store.createProjectForXPC(ProjectWriteRequest(name: "R", remoteServer: "gordon", remoteRoot: "~/no-such-folder-1349", opensOn: "remote"))))
        #expect(made.rootPath == NSHomeDirectory() + "/no-such-folder-1349")
        #expect(made.warnings.contains { $0.contains(Self.ignored) })
        let saved = try #require(store.projectStore.project(named: "R"))
        #expect(saved.rootPath == made.rootPath && saved.hosts.isEmpty && !saved.opensRemotely)
        let named = try #require(reply(await store.createProjectForXPC(ProjectWriteRequest(name: "Named", rootPath: f.root.path, remoteRoot: "~/b"))))
        #expect(named.rootPath == f.root.path)
    }

    /// The one line on a folder that is elsewhere, and no refusal.
    @Test func aFolderThatIsNotHereSavesWithAPlainWarning() async throws {
        let f = try ProjectBackgroundFixture()
        let store = makeStore(f)
        let missing = f.base.appendingPathComponent("not-here").path
        let made = try #require(reply(await store.createProjectForXPC(ProjectWriteRequest(name: "R", rootPath: missing))))
        #expect(made.warnings == ["path: This folder isn't on this Mac."])
    }

    @Test func noPathIsRefused() async throws {
        let f = try ProjectBackgroundFixture()
        let store = makeStore(f)
        try store.projectStore.upsert(opened(f))
        let before = try Data(contentsOf: f.projectsFile)
        #expect(failure(await store.editProjectForXPC(ProjectWriteRequest(target: "Remote", clearRoot: true))) == "path: a Project needs a folder; give another one with --path")
        #expect(try Data(contentsOf: f.projectsFile) == before)
    }

    @Test func aRelativeServerFolderIsNoFolder() async throws {
        let f = try ProjectBackgroundFixture()
        let store = makeStore(f)
        #expect(failure(await store.createProjectForXPC(ProjectWriteRequest(name: "R", remoteRoot: "src/b"))) != nil)
        #expect(store.projectStore.project(named: "R") == nil)
    }

    /// The placeholder is for the file alone.
    @Test func noReplyHoldsTheStoredForm() async throws {
        let f = try ProjectBackgroundFixture()
        let store = makeStore(f)
        var project = opened(f)
        project.rootPath = ""
        try store.projectStore.upsert(project)
        let list = store.projectListReplyForXPC()
        #expect(list.projects.map(\.rootPath) == [""] && list.projects.allSatisfy { $0.remote == nil && $0.opensOn == nil })
        let clash = try #require(failure(await store.createProjectForXPC(ProjectWriteRequest(name: "Remote", rootPath: f.root.path))))
        for text in [String(decoding: try JSONEncoder().encode(list), as: UTF8.self), clash] {
            #expect(!text.contains("no-local-folder"))
        }
    }

    @Test func openWithoutAFolderNamesThePathOption() async throws {
        let f = try ProjectBackgroundFixture()
        let store = makeStore(f)
        var project = opened(f)
        project.rootPath = ""
        try store.projectStore.upsert(project)
        let sessions = store.windows.flatMap(\.sessions).count
        var outcomes: [AppStateStore.ProjectOpenXPCOutcome] = []
        store.openProjectForXPC(name: "remote", openNew: false) { outcomes.append($0) }
        await awaitTaskBounded(store.projectOpenTask)
        #expect(outcomes == [.failed("\"Remote\" has no folder on this Mac; set one with: batty project edit \"Remote\" --path <folder>")])
        #expect(store.windows.flatMap(\.sessions).count == sessions)
    }

    @Test func anEditOfASharedProjectPublishesARecordWithoutAServer() async throws {
        let f = try ProjectBackgroundFixture()
        let store = makeStore(f)
        let backend = SwitchableProjectSyncBackend()
        store.projectSyncBackendFactory = { backend }
        var shared = opened(f)
        shared.isShared = true
        try store.projectStore.upsert(shared)
        let before = backend.published.count
        _ = try #require(reply(await store.editProjectForXPC(ProjectWriteRequest(target: "Remote", color: "red", remoteServer: "gordon", opensOn: "remote"))))
        #expect(backend.published.count == before + 1)
        let record = try #require(backend.published.last)
        #expect(record.remote == nil && record.opensOn == nil && !record.needsRemoteAwareReader)
    }
}
