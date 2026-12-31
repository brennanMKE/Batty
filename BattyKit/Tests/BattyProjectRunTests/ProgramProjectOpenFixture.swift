// ProgramProjectOpenFixture.swift

@testable import BattyHostTestSupport
import AppKit
@testable import BattyChannelCore
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryIdentity
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// `project.open` from a remote Tab, for the Project "Batty" of `ProjectRunOpenWorld`: with
/// `projectRuns` a real server starts it, and without, each of its Tabs asks for its own terminal.
@MainActor
final class ProgramProjectOpenFixture {
    /// A window that was never on screen shows no sheet.
    private final class KeyWindow: OffscreenTestWindow {
        override var attachedSheet: NSWindow? { nil }
    }

    let harness: EndToEndHarness
    let w: ProjectRunOpenWorld
    let kit = SignInKit()
    let projectRuns: Bool
    /// In the first Window, and in a Session of its own.
    let tab: TabRuntime
    let asking: SessionRuntime
    private let hook = RunCallHook()
    private let key: KeyWindow
    private let clock = TestClock()
    private(set) var answers: [ChannelAnswer] = []
    private(set) var activated = 0
    private var requestID: UUID?
    private var beforeItsTurn: (() throws -> Void)?
    /// Whether the user types in the asking Tab, in the key Window of the active app.
    var isTyping = false
    /// Nil: what the model says has the focus.
    var holder: KeyboardHolder?

    var store: AppStateStore { w.store }
    var window: WindowRuntime { store.windows[0] }
    var server: RemoteServerRef { RemoteServerRef(pin: harness.target.pin, name: "cameron") }
    var typed: [String] { harness.provider.typed }
    /// The Project's Tabs that ask the server for a terminal, by name.
    var slots: [String?] { w.f.slotRequests.map(\.terminalDescription) }

    init(projectRuns: Bool, tabs: [ProjectTab] = ProjectRunOpenWorld.tabs, permissions: DevicePermissions = [.controlOwn, .observeLocal]) async throws {
        self.projectRuns = projectRuns
        harness = try await EndToEndHarness(permissions: permissions, runs: true)
        let (harness, hook) = (harness, hook)
        w = try ProjectRunOpenWorld(pin: harness.target.pin, projectRuns: projectRuns, tabs: tabs, calls: RunCallProxy(passesStartIDs: true) { call in
            if let answer = await hook.body?(call) { return answer }
            return await harness.call(call)
        })
        let spec = RemoteTabSpec(
            server: RemoteServerRef(pin: harness.target.pin, name: "cameron"), request: .attach(terminalID: "asking", role: .controller),
            channel: FakeRemoteChannel(), clock: clock)
        tab = TabRuntime(hostBridgeFactory: .disabled, remote: spec)
        tab.remote?.announceNotice = { _ in }
        tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "asking", connection: .live(.controller)))
        let id = UUID()
        w.store.windows[0].adoptRecoveredSession(id: id, paneID: UUID(), tabs: [tab], folder: nil)
        asking = try #require(w.store.windows[0].sessions.first { $0.id == id })
        key = KeyWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        key.isReleasedWhenClosed = false
        window.selectedSessionID = asking.id
        store.accountSignIn = kit.store
        store.registerNSWindow(key, for: window.id)
        store.typeAhead = PickerTypeAhead()
        store.windowActivationObserver = { [weak self] _ in self?.activated += 1 }
        store.isBattyActiveProvider = { [weak self] in self?.isTyping ?? false }
        store.keyWindowProvider = { [weak self] in self?.isTyping == true ? self?.key : nil }
        store.keyboardHolder = { [weak self] _ in
            guard let self else { return .none }
            if let holder { return holder }
            guard let pane = window.selectedSession?.focusedPaneAnyKind else { return .none }
            return pane.kind == .terminal ? .terminal(tabID: pane.activeTabID) : .none
        }
    }

    /// `body` with a fixture whose commands are approved, unless told otherwise.
    static func with(
        projectRuns: Bool, tabs: [ProjectTab] = ProjectRunOpenWorld.tabs, approved: Bool = true, _ body: (ProgramProjectOpenFixture) async throws -> Void
    ) async throws {
        let f = try await ProgramProjectOpenFixture(projectRuns: projectRuns, tabs: tabs)
        var thrown: Error?
        do {
            if approved { try f.w.approve() }
            try await body(f)
        } catch {
            thrown = error
        }
        f.store.unregisterNSWindow(f.key)
        f.w.tearDown()
        await f.harness.shutdown()
        if let thrown { throw thrown }
    }

    /// Runs once while the open waits: before the server answers what is asked first, or without
    /// `projectRuns`, where it isn't asked, before the open's task has its turn.
    func meanwhile(_ body: @escaping @MainActor () throws -> Void) {
        guard projectRuns else { return beforeItsTurn = body }
        hook.body = { [weak self] _ in
            self?.hook.body = nil
            do { try body() } catch { Issue.record(error) }
            return nil
        }
    }

    /// For the user's own opens, which would bring the real window and app forward.
    func hidesItsWindow() { store.unregisterNSWindow(key) }

    /// The Window's terminals are in it, as while the app shows it, so one can start. Ends with `body`.
    func whileItsWindowHasTerminals(_ body: () async throws -> Void) async throws {
        key.contentView = TerminalHostStore.shared.hostView(forWindowID: window.id)
        var thrown: Error?
        do { try await body() } catch { thrown = error }
        for tab in store.windows.flatMap(\.sessions).flatMap(\.tree.allPanes).flatMap(\.tabs) { TerminalHostStore.shared.releaseTerminalView(forTabID: tab.id) }
        key.contentView = nil
        TerminalHostStore.shared.releaseHost(forWindowID: window.id)
        if let thrown { throw thrown }
    }

    /// The server is bound to an account that the user is signed out of.
    func wantsASignIn() {
        store.remoteServerDirectory.replace(with: [GatewayPairedServer(
            pin: server.pin, name: "cameron", pairedAt: .distantPast, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil, shortName: "cameron",
            details: RemoteSignInPreflightFixtures.details)])
        let info = ServerInfo(name: "cameron", serverVersion: "1", keyHash: server.pin, account: FakeOIDCServer.account)
        hook.body = { call in if case .info = call { .success(.info(info)) } else { nil } }
    }

    func send(_ name: String = "Batty", from tab: TabRuntime? = nil) throws {
        let request = try ChannelRequest.validate(ChannelRequest(verb: ChannelVerb.projectOpen.rawValue, args: ["name": .string(name)]).encoded())
        requestID = request.id
        store.receiveProgramRequest(.success(request), from: (tab ?? self.tab).id, policy: .allow, mac: "Test MacBook") { [weak self] data in
            do { self?.answers.append(try ChannelAnswer.decode(data)) } catch { Issue.record(error) }
        }
    }

    /// Nil when there is no answer, as for a request that was withdrawn.
    @discardableResult
    func ask(_ name: String = "Batty", from tab: TabRuntime? = nil) async throws -> ChannelAnswer? {
        let count = answers.count
        try send(name, from: tab)
        try beforeItsTurn?()
        beforeItsTurn = nil
        var done: Set<Task<Void, Never>> = []
        while let task = [store.startAgainTask, store.projectOpenTask].compactMap(\.self).first(where: { !done.contains($0) }) {
            await w.finish(task)
            done.insert(task)
        }
        // Whatever it did, nothing waits for the user, and no window came forward.
        #expect(w.trusts.isEmpty && w.openings.isEmpty && kit.presenter.urls.isEmpty && activated == 0)
        #expect(store.windows.allSatisfy { $0.pendingStartsAgain.isEmpty && $0.pendingChangedProjects.isEmpty })
        #expect(store.pendingStartupOpens.isEmpty && store.bellFeed.entries.isEmpty && answers.count <= count + 1)
        return answers.count == count ? nil : answers.last
    }

    func opened(_ name: String = "Batty", from tab: TabRuntime? = nil) async throws -> ChannelProjectOpened {
        let answer = try #require(await ask(name, from: tab))
        #expect(answer.status == .ok, "\(answer.message ?? "")")
        return try #require(answer.result(as: ChannelProjectOpened.self))
    }

    func withdraw() throws { store.cancelProgramRequest(id: try #require(requestID), from: tab.id) }

    /// Nothing was started, shown or asked for.
    func openedNothing() async -> Bool {
        let running = await harness.provider.terminals()
        return w.sessions.isEmpty && w.starts == 0 && w.f.requests.isEmpty && typed.isEmpty && running.isEmpty
    }

    /// Later than any limit of the asking server.
    func passAMinute() async { await clock.advance(by: .seconds(61)) }
}
