// RemoteProjectRunOpenFixtures.swift

@testable import BattyHostTestSupport
@testable import BattyKit
import BattyXPCCore
import BelfryIdentity
import BelfryProtocol
import BelfryServer
import Foundation
import GatewayProtocol
import Testing

typealias ProjectOpenOutcome = Result<AppStateStore.ProjectOpenResult, Error>

/// One Mac's store with the Project "Batty", whose folder is `/` and which it opens on a server. The Tabs have
/// scripted channels, and every other call goes to `calls`.
@MainActor
final class ProjectRunOpenWorld: RunCallWaits {
    static let tabs = [
        ProjectTab(title: "Server", startupCommand: "make serve"), ProjectTab(title: "Tests", startupCommand: "swift test"), ProjectTab(title: "Shell"),
    ]
    static let typed = ["make serve\n", "swift test\n"]

    let f: RemoteProjectFixture
    let calls: RunCallProxy
    /// Paces the sheet that says that a Project is opening.
    let clock = TestClock()
    /// Startup commands that Batty itself was to type.
    private(set) var armed = 0
    var store: AppStateStore { f.store }
    var id: UUID { f.project.id }
    /// Where `open` opens it.
    let remote: ProjectRemote

    init(pin: String, projectRuns: Bool = true, tabs: [ProjectTab] = tabs, id: UUID? = nil, calls: RunCallProxy) throws {
        self.calls = calls
        remote = ProjectRemote(serverKeyHash: pin, serverName: "cameron", rootPath: "/")
        let server = GatewayPairedServer(pin: pin, name: "cameron", pairedAt: .distantPast, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil, shortName: "cameron")
        f = try RemoteProjectFixture(plainSession: true, projectRuns: projectRuns, panes: [.terminal(tabs: tabs)], servers: [server])
        var project = f.project
        project.layout.root = .pane(.terminal(tabs: tabs))
        project.rootPath = "/"
        project.hosts[pin] = ProjectHostUse()
        project.runStartupCommandsOnOpen = true
        try store.projectStore.upsert(project)
        store.remoteCalls = calls
        store.remoteListWaitClock = clock
        store.projectRunClock = PollClock()
        store.startupInputSinkFactory = { [unowned self] tab in
            armed += 1
            return TerminalViewStateInputSink(tab: tab)
        }
    }

    convenience init(_ harness: EndToEndHarness, projectRuns: Bool = true, tabs: [ProjectTab] = tabs, passesStartIDs: Bool = false, passesInputNotTyped: Bool = false, starts: RunCallProxy.Fate...) throws {
        try self.init(pin: harness.target.pin, projectRuns: projectRuns, tabs: tabs,
                      calls: RunCallProxy(starts: starts, passesStartIDs: passesStartIDs, passesInputNotTyped: passesInputNotTyped) { await harness.call($0) })
    }

    var trusts: [ProjectStartupTrustRequest] { store.windows.flatMap(\.pendingStartupTrusts) }
    var openings: [ProjectOpeningRequest] { store.windows.flatMap(\.pendingProjectOpenings) }
    var sessions: [SessionRuntime] { store.windows.flatMap(\.sessions).filter { $0.projectID == id } }
    var starts: Int { calls.starts.count }

    func stored() throws -> Project { try #require(store.projectStore.project(id: id)) }

    /// Where an open chosen now goes: the folder is the Project's.
    func place() throws -> ProjectRemote {
        ProjectServerChoice.remote(for: try stored(), on: RemoteServerRef(pin: remote.serverKeyHash, name: remote.serverName))
    }

    /// The copy that opens on the server.
    func opening() throws -> Project { try stored().opening(on: remote) }

    func approval() throws -> String? { try stored().hosts[remote.serverKeyHash]?.approvedHash }

    func change(_ body: (inout Project) -> Void) throws {
        var project = try stored()
        body(&project)
        try store.projectStore.upsert(project)
    }

    /// Approves the stored commands, as "Don't ask again" does.
    func approve() throws {
        try store.projectStore.recordApproval(id: id, .host(pin: remote.serverKeyHash, opening().startupCommandsHash))
    }

    /// Opens it and answers the sheet, if one shows. Nil when a sheet waits for no answer given.
    @discardableResult
    func open(_ mode: AppStateStore.ProjectOpenMode = .focusExistingOrOpen, fromCli: Bool = false, withoutRunning: Bool = false,
              answer: ProjectStartupChoice? = nil) async -> ProjectOpenOutcome? {
        var result: ProjectOpenOutcome?
        store.requestOpenProject(id: id, mode: mode, onServer: remote, fromCli: fromCli, withoutRunning: withoutRunning, completion: { result = $0 })
        await finish(\.projectOpenTask)
        if let answer, let sheet = trusts.first {
            store.resolveStartupTrust(requestID: sheet.id, choice: answer)
            await finish(\.projectOpenTask)
        }
        return result
    }

    func close(_ session: SessionRuntime) throws {
        try f.window(of: session).removeSession(id: session.id)
    }

    func tearDown() {
        store.remoteTerminalRegistry.stop()
        for window in store.windows { window.tearDownAllPaneContent() }
        f.tearDown()
    }
}
