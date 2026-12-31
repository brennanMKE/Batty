// ProjectStartupPlaceTests.swift

@testable import BattyHostTestSupport
import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

private typealias OpenResult = Result<AppStateStore.ProjectOpenResult, Error>

/// Waits for the open, also when it was followed by another one.
@MainActor
private func settle(_ store: AppStateStore) async {
    var last: Task<Void, Never>?
    while let task = store.projectOpenTask, task != last {
        last = task
        await awaitTaskBounded(task)
    }
}

@MainActor
private func sheets(_ f: RemoteProjectFixture) -> [ProjectStartupTrustRequest] {
    f.store.windows.flatMap(\.pendingStartupTrusts)
}

@MainActor
private func openSessions(_ f: RemoteProjectFixture) -> [SessionRuntime] {
    f.store.windows.flatMap(\.sessions).filter { $0.projectID == f.project.id }
}

@MainActor
private func folderHere(_ f: RemoteProjectFixture) -> String {
    ProjectPickerModel.abbreviate(path: f.localRoot.path, homeDirectory: NSHomeDirectory())
}

@MainActor
private func stored(_ f: RemoteProjectFixture) throws -> Project {
    try #require(f.store.projectStore.project(id: f.project.id))
}

/// Stores what an open on the server with Don't ask again stored.
@MainActor
private func approveOnTheServer(_ f: RemoteProjectFixture) throws {
    var project = try stored(f)
    project.hosts["aa11"] = ProjectHostUse(approvedHash: project.opening(on: f.remote).startupCommandsHash)
    try f.store.projectStore.upsert(project)
}

@MainActor
private func changeCommand(_ f: RemoteProjectFixture, to command: String) throws {
    var project = try stored(f)
    var panes = project.layout.panes
    panes[0].tabs[0].startupCommand = command
    project.layout.root = project.layout.root.withPanes(panes)
    try f.store.projectStore.upsert(project)
}

/// A command that was allowed for one computer never runs on another (#1208).
/// These tests use nothing that the change added, so they also build, and
/// fail, on the code before it.
@MainActor
struct ProjectStartupPlaceTests {
    @Test func remoteTurnedOffAsksBeforeRunningHere() async throws {
        let f = try RemoteProjectFixture(optIn: false, localRootExists: true, startupCommand: "make")
        defer { f.tearDown() }
        try approveOnTheServer(f)
        f.store.requestOpenProject(id: f.project.id, onServer: f.remote)
        await settle(f.store)
        #expect(sheets(f).map { $0.rows.map(\.folder) } == [[folderHere(f)]])
        #expect(openSessions(f).isEmpty)
    }

    @Test func anUnpairedServerWhoseFolderIsHereAsks() async throws {
        let f = try RemoteProjectFixture(localRootExists: true, startupCommand: "make", remoteRootIsTheLocalRoot: true, servers: [])
        defer { f.tearDown() }
        try approveOnTheServer(f)
        f.store.requestOpenProject(id: f.project.id, onServer: f.remote)
        await settle(f.store)
        #expect(sheets(f).map { $0.rows.map(\.folder) } == [[folderHere(f)]])
        #expect(openSessions(f).isEmpty)
    }

    @Test func withoutTheFeatureItAsks() async throws {
        let f = try RemoteProjectFixture(flag: false, localRootExists: true, startupCommand: "make")
        defer { f.tearDown() }
        try approveOnTheServer(f)
        f.store.requestOpenProject(id: f.project.id, onServer: f.remote)
        await settle(f.store)
        #expect(sheets(f).map { $0.rows.map(\.folder) } == [[folderHere(f)]])
        #expect(openSessions(f).isEmpty)
    }

    @Test func aPlaceThatChangesDuringTheWaitAsksAgain() async throws {
        let f = try RemoteProjectFixture(localRootExists: true, startupCommand: "make", remoteRootIsTheLocalRoot: true, servers: nil)
        defer { f.tearDown() }
        let clock = TestClock()
        f.store.remoteListWaitClock = clock
        try approveOnTheServer(f)
        f.store.requestOpenProject(id: f.project.id, onServer: f.remote)
        #expect(await clock.waitForSleepers(1))
        #expect(sheets(f).isEmpty, "approved for the server, where it opens as far as is known")
        f.directory.replace(with: [])
        await settle(f.store)
        #expect(sheets(f).map { $0.rows.map(\.folder) } == [[folderHere(f)]])
        #expect(openSessions(f).isEmpty)
    }

    @Test func dontAskAgainHereLeavesTheServersApprovalAlone() async throws {
        let f = try RemoteProjectFixture(optIn: false, localRootExists: true, startupCommand: "make")
        defer { f.tearDown() }
        f.store.requestOpenProject(id: f.project.id, onServer: f.remote)
        await settle(f.store)
        f.store.resolveStartupTrust(requestID: try #require(sheets(f).first).id, choice: .run(rememberApproval: true))
        await settle(f.store)
        #expect(openSessions(f).count == 1)
        #expect(try stored(f).hosts["aa11"]?.approvedHash == nil)
    }

    @Test func anApprovalHereDoesNotCountOnTheServer() async throws {
        let f = try RemoteProjectFixture(optIn: false, localRootExists: true, startupCommand: "make")
        defer { f.tearDown() }
        f.store.requestOpenProject(id: f.project.id, onServer: f.remote)
        await settle(f.store)
        f.store.resolveStartupTrust(requestID: try #require(sheets(f).first).id, choice: .run(rememberApproval: true))
        await settle(f.store)
        #expect(openSessions(f).count == 1)
        f.defaults.set(true, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        f.store.requestOpenProject(id: f.project.id, mode: .openNew, onServer: f.remote)
        await settle(f.store)
        #expect(sheets(f).map { $0.rows.map(\.folder) } == [["gordon:\(RemoteProjectFixture.remoteRoot)"]])
        #expect(openSessions(f).count == 1)
    }

    @Test func theSheetWaitsForTheServersWhenTheProjectMayOpenHere() async throws {
        let f = try RemoteProjectFixture(localRootExists: true, startupCommand: "make", remoteRootIsTheLocalRoot: true, servers: nil)
        defer { f.tearDown() }
        let clock = TestClock()
        f.store.remoteListWaitClock = clock
        f.store.requestOpenProject(id: f.project.id, onServer: f.remote)
        try #require(sheets(f).isEmpty)
        #expect(await clock.waitForSleepers(1))
        #expect(sheets(f).isEmpty)
        f.directory.replace(with: [])
        await settle(f.store)
        #expect(sheets(f).map { $0.rows.map(\.folder) } == [[folderHere(f)]])
    }

    @Test func anOpenThatCanNotHappenAsksNothing() async throws {
        let f = try RemoteProjectFixture(optIn: false, startupCommand: "make")
        defer { f.tearDown() }
        var results: [OpenResult] = []
        f.store.requestOpenProject(id: f.project.id, onServer: f.remote, completion: { results.append($0) })
        await settle(f.store)
        #expect(sheets(f).isEmpty)
        #expect(throws: ProjectOpenError.remoteOff("gordon.local")) { _ = try #require(results.first).get() }
        #expect(results.count == 1)
    }

    /// The new terminal runs on the Tab's server; the approval is for another one.
    @Test func startMyOwnOnAnotherServerThanTheApprovedRunsNothing() async throws {
        let f = try RemoteProjectFixture(startupCommand: "make")
        defer { f.tearDown() }
        let channel = FakeRemoteChannel()
        channel.reply { call in
            switch call {
            case .device:
                return .success(.device(DeviceInfo(deviceName: "Batty", keyHash: "cc33", permissions: ["controlOwn", "observeOthers"])))
            case .terminals(_, let labels):
                return .success(.terminals([TerminalInfo(
                    id: "theirs-\(labels["batty.slot"] ?? "-")", title: "zsh", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24,
                    creator: .device(name: "MacBook Pro", keyHash: "ffee"), labels: labels)]))
            case .create(_, let body):
                return .success(.created(TerminalInfo(
                    id: "own", title: "zsh", createdAt: Date(timeIntervalSince1970: 1), columns: 80, rows: 24,
                    creator: .device(name: "Mac", keyHash: "cc33"), labels: body.labels), usage: nil))
            default:
                return .success(.done)
            }
        }
        f.store.remoteTabSpecFactory = { RemoteTabSpec(server: $0, request: $1, channel: channel, clock: TestClock()) }
        let session = try f.open()
        let bridges = session.tree.allPanes.flatMap(\.tabs).compactMap(\.remoteBridge)
        for bridge in bridges { bridge.handleResize(RemoteTerminalBridgeFixtures.grid) }
        for _ in bridges { _ = try #require(await channel.opens.next()) }
        for bridge in bridges { await bridge.pendingAttach?.value }
        let tab = try #require(session.tree.allPanes.first?.tabs.first)
        await awaitTerminalStatePublish { tab.remote?.observedSlot != nil }

        var moved = try stored(f)
        let rimu = ProjectRemote(serverKeyHash: "bb22", serverName: "rimu", rootPath: RemoteProjectFixture.remoteRoot)
        moved.hosts["bb22"] = ProjectHostUse(approvedHash: moved.opening(on: rimu).startupCommandsHash)
        try f.store.projectStore.upsert(moved)

        let result = await withCheckedContinuation { continuation in
            f.store.startMyOwnTerminal(tabID: tab.id) { created, armed in continuation.resume(returning: (created: created, armed: armed)) }
        }
        #expect(result.created)
        #expect(tab.remote?.server.pin == "aa11")
        #expect(!result.armed)
        #expect(!tab.terminalDelegate.hasPendingStartupCommandForTesting)
    }
}

/// `batty project open` keeps its limit over every question (#1208). Like the
/// suite above, these build and fail on the code before the change.
@MainActor
struct ProjectOpenLimitTests {
    private static let limit = ProjectOpenRequest.confirmationBoundSeconds

    /// Sends `batty project open Batty` and returns the reply once it comes.
    private func openFromTheCLI(_ f: RemoteProjectFixture, clock: TestClock, server: String? = "gordon") -> Task<XPCResponse, Error> {
        let service = AppXPCService(store: { f.store }, clock: clock)
        return Task { @MainActor in
            let payload = try JSONEncoder().encode(ProjectOpenRequest(name: "Batty", openNew: false, server: server))
            let request = try JSONEncoder().encode(XPCRequest(verb: XPCVerb.projectOpen, payload: payload))
            let trace = XPCRequestTrace()
            let data: Data? = await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
                let once = ResumeOnce(continuation)
                let progressGuard = MainQueueProgressGuard(progress: { trace.count }, onExpire: { _ in once.resume(nil) })
                once.setOnResumed { progressGuard.cancel() }
                progressGuard.arm()
                service.perform(request) { data in
                    trace.record(.replied)
                    once.resume(data)
                }
            }
            return try JSONDecoder().decode(XPCResponse.self, from: try #require(data, "no reply"))
        }
    }

    private func status(_ response: XPCResponse) throws -> ProjectOpenReply.Status {
        try JSONDecoder().decode(ProjectOpenReply.self, from: try #require(response.payload)).status
    }

    @Test func aSecondSheetIsWithdrawnAtTheSameLimit() async throws {
        let f = try RemoteProjectFixture(startupCommand: "make")
        defer { f.tearDown() }
        let clock = TestClock()
        let reply = openFromTheCLI(f, clock: clock)
        #expect(await clock.waitForSleepers(1))
        await settle(f.store)
        let first = try #require(sheets(f).first)
        try changeCommand(f, to: "make install")
        f.store.resolveStartupTrust(requestID: first.id, choice: .run(rememberApproval: false))
        await settle(f.store)
        let second = try #require(sheets(f).first)
        #expect(second.id != first.id)

        #expect(await clock.advance(by: .seconds(Self.limit)) == 1)
        #expect(try status(await reply.value) == .awaitingConfirmation)
        #expect(sheets(f).isEmpty, "the caller was told that nothing opens")
        f.store.resolveStartupTrust(requestID: second.id, choice: .run(rememberApproval: true))
        await settle(f.store)
        #expect(openSessions(f).isEmpty)
        #expect(try stored(f).approvedCommandsHash == nil && stored(f).hosts["aa11"]?.approvedHash == nil)
    }

    @Test func aSheetAfterAnOpenWithoutAQuestionHasTheLimitToo() async throws {
        let held = HeldFolders()
        defer { held.disk.releaseAll() }
        let f = try RemoteProjectFixture(localRootExists: true, startupCommand: "make", localFolders: held.folders)
        defer { f.tearDown() }
        let clock = TestClock()
        var project = try stored(f)
        project.approvedCommandsHash = project.startupCommandsHash
        try f.store.projectStore.upsert(project)
        held.disk.hold(f.localRoot.path)
        let reply = openFromTheCLI(f, clock: clock, server: nil)
        #expect(await held.disk.started.next() != nil)
        #expect(sheets(f).isEmpty)
        try changeCommand(f, to: "make install")
        held.disk.releaseAll()
        await settle(f.store)
        let sheet = try #require(sheets(f).first)
        guard clock.pendingCount == 1 else {
            Issue.record("the sheet has no limit")
            f.store.cancelStartupTrust(requestID: sheet.id)
            _ = try await reply.value
            return
        }
        #expect(await clock.advance(by: .seconds(Self.limit)) == 1)
        #expect(try status(await reply.value) == .awaitingConfirmation)
        #expect(sheets(f).isEmpty)
        #expect(openSessions(f).isEmpty)
    }

    @Test func theLimitCountsOnceOverAllSheets() async throws {
        let f = try RemoteProjectFixture(startupCommand: "make")
        defer { f.tearDown() }
        let clock = TestClock()
        let reply = openFromTheCLI(f, clock: clock)
        #expect(await clock.waitForSleepers(1))
        await settle(f.store)
        let first = try #require(sheets(f).first)
        #expect(await clock.advance(by: .seconds(100)) == 0)
        try changeCommand(f, to: "make install")
        f.store.resolveStartupTrust(requestID: first.id, choice: .run(rememberApproval: false))
        await settle(f.store)
        #expect(sheets(f).count == 1)
        #expect(await clock.advance(by: .seconds(Self.limit - 100)) == 1)
        #expect(try status(await reply.value) == .awaitingConfirmation)
        #expect(sheets(f).isEmpty)
        #expect(openSessions(f).isEmpty)
    }
}
