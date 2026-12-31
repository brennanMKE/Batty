// RemoteProjectSignInTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

private typealias OpenResult = Result<AppStateStore.ProjectOpenResult, Error>

/// Answers `info` only when told; everything else at once with `.done`.
private nonisolated final class SilentInfoCalls: GatewayCalling, @unchecked Sendable {
    let asked = AsyncMailbox<Bool>()
    let release = AsyncMailbox<Bool>()

    func call(_ call: GatewayCall) async throws(GatewayCallError) -> GatewayReply {
        guard case .info = call else { return .done }
        asked.put(true)
        _ = await release.next()
        throw .gatewayUnavailable(reason: "cancelled")
    }
}

/// Opening a Project in the app on a server bound to an account (#1233).
@MainActor
struct RemoteProjectSignInTests {
    private struct Opening {
        let f: RemoteProjectFixture
        let kit: SignInKit
        let calls: FakeTargetedGatewayCalls
        let clock = TestClock()

        @MainActor var trusts: [ProjectStartupTrustRequest] { f.store.windows.flatMap(\.pendingStartupTrusts) }
        @MainActor var sessions: [SessionRuntime] { f.store.windows.flatMap(\.sessions).filter { $0.projectID == f.project.id } }
        @MainActor var infoCalls: Int { calls.calls.filter { $0.kind == "info" }.count }
    }

    private static func info(account: AccountRequirements? = FakeOIDCServer.account) -> Result<GatewayReply, GatewayCallError> {
        .success(.info(ServerInfo(name: "gordon", serverVersion: "1", keyHash: "aa11", account: account)))
    }

    /// `gordon` is bound to an account that the user is signed out of.
    private func opening(bound: Bool = true, optIn: Bool = true, folderHere: Bool = false, startupCommand: String? = nil, panes: [ProjectPane]? = nil) throws -> Opening {
        let f = try RemoteProjectFixture(optIn: optIn, localRootExists: folderHere || !optIn, startupCommand: startupCommand, plainSession: true, panes: panes,
                                         servers: [bound ? RemoteSignInPreflightFixtures.boundGordon : RemoteProjectFixture.gordon])
        let calls = FakeTargetedGatewayCalls()
        calls.answer("info", pin: "aa11", with: Self.info())
        let kit = SignInKit()
        f.store.accountSignIn = kit.store
        f.store.remoteCalls = calls
        let opening = Opening(f: f, kit: kit, calls: calls)
        f.store.remoteListWaitClock = opening.clock
        return opening
    }

    @Test func openingAProjectAsksForTheSignInFirst() async throws {
        let o = try opening()
        defer { o.f.tearDown() }
        o.kit.presenter.holds = true
        var results: [OpenResult] = []
        o.f.store.requestOpenProject(id: o.f.project.id, onServer: o.f.remote, completion: { results.append($0) })
        try #require(await o.kit.presenter.shown.next() != nil)
        #expect(results.isEmpty && o.sessions.isEmpty && o.f.requests.isEmpty)
        #expect(o.kit.presenter.query("max_age") == "300")
        o.kit.presenter.release.put(true)
        await awaitTaskBounded(o.f.store.projectOpenTask)
        #expect(results.count == 1)
        #expect(try results.first?.get().wasCreated == true)
        #expect(o.sessions.count == 1)
        #expect(o.f.slotRequests.count == 3)
        #expect(o.kit.presenter.urls.count == 1)
        #expect(o.f.store.pendingStartupOpens.isEmpty)
    }

    @Test func cancellingItOpensNothing() async throws {
        let o = try opening(startupCommand: "make")
        defer { o.f.tearDown() }
        o.kit.presenter.cancels = true
        var results: [OpenResult] = [], shown: [Error] = []
        o.f.store.requestOpenProject(id: o.f.project.id, onServer: o.f.remote, completion: { results.append($0) })
        await awaitTaskBounded(o.f.store.projectOpenTask)
        #expect(throws: ProjectOpenError.cancelled) { _ = try #require(results.first).get() }
        ProjectOpenPresenter.open(id: o.f.project.id, mode: .focusExistingOrOpen, onServer: o.f.remote, in: o.f.store, showError: { shown.append($0) })
        await awaitTaskBounded(o.f.store.projectOpenTask)
        #expect(o.kit.presenter.urls.count == 2)
        #expect(shown.isEmpty)
        #expect(o.sessions.isEmpty && o.f.requests.isEmpty && o.trusts.isEmpty)
        #expect(o.f.store.pendingStartupOpens.isEmpty)
    }

    @Test func theSignInComesBeforeTheQuestionAboutCommands() async throws {
        let o = try opening(startupCommand: "make")
        defer { o.f.tearDown() }
        o.kit.presenter.holds = true
        var results: [OpenResult] = []
        o.f.store.requestOpenProject(id: o.f.project.id, onServer: o.f.remote, completion: { results.append($0) })
        try #require(await o.kit.presenter.shown.next() != nil)
        #expect(o.trusts.isEmpty)
        o.kit.presenter.release.put(true)
        await awaitTaskBounded(o.f.store.projectOpenTask)
        let sheet = try #require(o.trusts.first)
        #expect(o.trusts.count == 1 && results.isEmpty)
        o.f.store.resolveStartupTrust(requestID: sheet.id, choice: .run(rememberApproval: true))
        await awaitTaskBounded(o.f.store.projectOpenTask)
        #expect(try results.first?.get().session.startupCommandsRanOnServer == true)
        #expect(o.kit.presenter.urls.count == 1)
    }

    /// A Tab's folder changes while the page is up, or the Project
    /// opens on this Mac by then, after the commands were allowed.
    @Test(arguments: [false, true])
    func anApprovalIsNotCarriedPastASignInThatChangesThePlace(opensHere: Bool) async throws {
        let o = try opening(folderHere: true, startupCommand: "make")
        defer { o.f.tearDown() }
        #expect(await o.kit.store.signIn(account: FakeOIDCServer.account, serverName: "gordon", recent: true))
        var results: [OpenResult] = []
        o.f.store.requestOpenProject(id: o.f.project.id, onServer: o.f.remote, completion: { results.append($0) })
        await awaitTaskBounded(o.f.store.projectOpenTask)
        let sheet = try #require(o.trusts.first)
        // Too old by the time the user answers.
        o.kit.clock.advance(900)
        o.kit.server.authTime = o.kit.clock.now
        o.kit.server.issuedAt = o.kit.clock.now
        o.kit.presenter.holds = true
        o.f.store.resolveStartupTrust(requestID: sheet.id, choice: .run(rememberApproval: true))
        _ = await o.kit.presenter.shown.next()
        try #require(await o.kit.presenter.shown.next() != nil)
        if opensHere {
            o.f.defaults.set(false, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        } else {
            var moved = try #require(o.f.store.projectStore.project(id: o.f.project.id))
            moved.layout.setFolder("elsewhere", at: .tabDirectory(slot: 0, tab: 0))
            try o.f.store.projectStore.upsert(moved)
        }
        o.kit.presenter.release.put(true)
        await awaitTaskBounded(o.f.store.projectOpenTask)
        #expect(results.isEmpty && o.sessions.isEmpty)
        #expect(o.trusts.count == 1 && o.trusts.first?.id != sheet.id)
        #expect((o.trusts.first?.instead == nil) == !opensHere)
        let stored = o.f.store.projectStore.project(id: o.f.project.id)
        #expect(stored?.approvedCommandsHash == nil && stored?.hosts["aa11"]?.approvedHash == nil)
    }

    @Test(arguments: [AppStateStore.ProjectOpenMode.focusExistingOrOpen, .openNew], [nil, "make"])
    func aSecondClickDuringTheSignInJoins(_ mode: AppStateStore.ProjectOpenMode, _ command: String?) async throws {
        let o = try opening(startupCommand: command)
        defer { o.f.tearDown() }
        o.kit.presenter.holds = true
        var results: [OpenResult] = []
        o.f.store.requestOpenProject(id: o.f.project.id, mode: mode, onServer: o.f.remote, completion: { results.append($0) })
        let first = o.f.store.projectOpenTask
        try #require(await o.kit.presenter.shown.next() != nil)
        o.f.store.requestOpenProject(id: o.f.project.id, mode: mode, onServer: o.f.remote, completion: { results.append($0) })
        if o.f.store.projectOpenTask != first { await awaitTaskBounded(o.f.store.projectOpenTask) }
        #expect(o.f.store.pendingStartupOpens.count == 1)
        o.kit.presenter.release.put(true)
        await awaitTaskBounded(first)
        if command != nil {
            #expect(o.trusts.count == 1)
            o.f.store.resolveStartupTrust(requestID: try #require(o.trusts.first).id, choice: .openWithoutRunning)
            await awaitTaskBounded(o.f.store.projectOpenTask)
        }
        #expect(results.count == 2)
        #expect(Set(try results.map { try $0.get().session.id }).count == 1)
        #expect(o.sessions.count == 1)
        #expect(o.kit.presenter.urls.count == 1)
    }

    /// The page took an old sign-in: the Tabs then say so, and nothing loops.
    @Test func itIsAskedOnlyOnceForAnOpen() async throws {
        let o = try opening()
        defer { o.f.tearDown() }
        o.kit.server.authTime = SignInKit.start.addingTimeInterval(-3600)
        var results: [OpenResult] = []
        o.f.store.requestOpenProject(id: o.f.project.id, onServer: o.f.remote, completion: { results.append($0) })
        await awaitTaskBounded(o.f.store.projectOpenTask)
        #expect(try results.first?.get().wasCreated == true)
        #expect(!o.kit.store.hasRecentSignIn(FakeOIDCServer.account))
        #expect(o.kit.presenter.urls.count == 1)
    }

    private func expectOpensWithoutAPage(_ o: Opening, infoCalls: Int = 0, fromCli: Bool = false) async throws -> SessionRuntime {
        var results: [OpenResult] = []
        o.f.store.requestOpenProject(id: o.f.project.id, onServer: o.f.remote, fromCli: fromCli, completion: { results.append($0) })
        await awaitTaskBounded(o.f.store.projectOpenTask)
        #expect(o.kit.presenter.urls.isEmpty)
        #expect(o.infoCalls == infoCalls)
        #expect(results.count == 1)
        return try #require(results.first).get().session
    }

    @Test func theCLIsOpenShowsNoSignIn() async throws {
        let o = try opening()
        defer { o.f.tearDown() }
        #expect(try await expectOpensWithoutAPage(o, fromCli: true).remoteHome != nil)
    }

    @Test func restoringShowsNoSignIn() async throws {
        let o = try opening()
        defer { o.f.tearDown() }
        let spec = RemoteTabSpec(server: RemoteSignInPreflightFixtures.gordon, request: .restore(terminalID: "t1", savedRole: .controller),
                                 channel: FakeRemoteChannel(), clock: TestClock())
        let pane = try #require(o.f.store.windows.first?.sessions.first?.tree.allPanes.first)
        #expect(o.f.store.openRemoteTerminal(spec, inPaneID: pane.id) != nil)
        #expect(o.f.store.remoteSignInTask == nil && o.f.store.projectOpenTask == nil)
        #expect(o.kit.presenter.urls.isEmpty)
    }

    @Test func focusingAnOpenProjectShowsNoSignIn() async throws {
        let o = try opening()
        defer { o.f.tearDown() }
        let session = try o.f.open()
        #expect(try await expectOpensWithoutAPage(o).id == session.id)
    }

    @Test func aServerWithoutAnAccountIsNotAsked() async throws {
        let o = try opening(bound: false)
        defer { o.f.tearDown() }
        #expect(try await expectOpensWithoutAPage(o).remoteHome != nil)
    }

    @Test func aProjectThatOpensHereShowsNoSignIn() async throws {
        let o = try opening(optIn: false)
        defer { o.f.tearDown() }
        #expect(try await expectOpensWithoutAPage(o).remoteHome == nil)
    }

    @Test func aProjectWithoutATerminalPaneShowsNoSignIn() async throws {
        let o = try opening(panes: [ProjectPane(kind: .gitStatus, repositoryPath: "repo")])
        defer { o.f.tearDown() }
        _ = try await expectOpensWithoutAPage(o)
    }

    /// Its owner turned the account off since Batty last read its details.
    @Test func aServerNoLongerBoundShowsNoPage() async throws {
        let o = try opening()
        defer { o.f.tearDown() }
        o.calls.answer("info", pin: "aa11", with: Self.info(account: nil))
        #expect(try await expectOpensWithoutAPage(o, infoCalls: 1).remoteHome != nil)
        #expect(o.f.directory.account(pin: "aa11") == nil)
    }

    @Test func aServerThatDoesNotAnswerShowsNoPage() async throws {
        let o = try opening()
        defer { o.f.tearDown() }
        let silent = SilentInfoCalls()
        o.f.store.remoteCalls = silent
        var results: [OpenResult] = []
        o.f.store.requestOpenProject(id: o.f.project.id, onServer: o.f.remote, completion: { results.append($0) })
        try #require(await silent.asked.next() != nil)
        #expect(await o.clock.waitForSleepers(1))
        #expect(results.isEmpty)
        #expect(await o.clock.advance(by: .seconds(3)) == 1)
        await awaitTaskBounded(o.f.store.projectOpenTask)
        silent.release.put(true)
        #expect(try results.first?.get().session.remoteHome != nil)
        #expect(o.kit.presenter.urls.isEmpty)
        #expect(o.f.directory.account(pin: "aa11") != nil, "no answer isn't an answer")
    }
}
