// ProjectRunningInOwnBelfryTests.swift

@testable import BattyHostTestSupport
import AppKit
import BattyXPCCore
import BelfryProtocol
import BelfryServer
import Foundation
import GatewayProtocol
import SwiftUI
import Synchronization
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

private typealias OpenResult = Result<AppStateStore.ProjectOpenResult, Error>

/// This Mac's Belfry as an open asks it: counts the questions and gives the
/// answers in order, the last one for good.
nonisolated private final class OwnBelfry: Sendable {
    private let state: Mutex<(answers: [Int?], asked: [String])>
    init(_ answers: Int?...) { state = Mutex((answers, [])) }
    var asked: [String] { state.withLock { $0.asked } }
    func answer(_ key: String, _ projectID: UUID) -> Int? {
        state.withLock { state in
            state.asked.append("\(key) \(projectID)")
            return state.answers.count > 1 ? state.answers.removeFirst() : state.answers[0]
        }
    }
}

/// Opening a Project on the server's own Mac while it already runs in that
/// Mac's Belfry (#1136).
@MainActor
struct ProjectRunningInOwnBelfryTests {
    // MARK: - Fixtures

    private func fixture(
        _ belfry: OwnBelfry, command: String? = "make", approved: Bool = false, wasOpenedThere: Bool = true, keys: Set<String> = ["aa11"], optIn: Bool = true,
        localFolders: LocalFolders = .unhurried()
    ) async throws -> RemoteProjectFixture {
        try await fixture(command: command, approved: approved, wasOpenedThere: wasOpenedThere, keys: keys, optIn: optIn, localFolders: localFolders) { belfry.answer($0, $1) }
    }

    private func fixture(
        command: String? = "make", approved: Bool = false, wasOpenedThere: Bool = true, keys: Set<String> = ["aa11"], optIn: Bool = true,
        localFolders: LocalFolders = .unhurried(), running: @escaping @Sendable (String, UUID) async -> Int?
    ) async throws -> RemoteProjectFixture {
        let f = try RemoteProjectFixture(
            optIn: optIn, localRootExists: true, startupCommand: command, remoteRootIsTheLocalRoot: true,
            localKeyHashes: { keys }, runningInOwnBelfry: running, localFolders: localFolders)
        await f.directory.refreshLocalServerKeys()
        var project = try stored(f)
        if wasOpenedThere { project.hosts["aa11"] = ProjectHostUse() }
        if approved { project.approvedCommandsHash = project.startupCommandsHash }
        try f.store.projectStore.upsert(project)
        return f
    }

    private func stored(_ f: RemoteProjectFixture) throws -> Project {
        try #require(f.store.projectStore.project(id: f.project.id))
    }

    private func settle(_ store: AppStateStore) async {
        var last: Task<Void, Never>?
        while let task = store.projectOpenTask, task != last {
            last = task
            await awaitTaskBounded(task)
        }
    }

    private func dialogs(_ f: RemoteProjectFixture) -> [ProjectRunningRequest] { f.store.windows.flatMap(\.pendingRunningProjects) }
    private func sheets(_ f: RemoteProjectFixture) -> [ProjectStartupTrustRequest] { f.store.windows.flatMap(\.pendingStartupTrusts) }
    private func sessions(_ f: RemoteProjectFixture) -> [SessionRuntime] {
        f.store.windows.flatMap(\.sessions).filter { $0.projectID == f.project.id }
    }

    private func isCancelled(_ result: OpenResult?) -> Bool {
        guard case .failure(let error)? = result else { return false }
        return error as? ProjectOpenError == .cancelled
    }

    // MARK: - The dialog

    /// With a real Belfry local server on a socket of its own.
    @Test func aProjectRunningInThisMacsBelfryIsNotOpenedSilently() async throws {
        var template = Array((NSTemporaryDirectory() + "btXXXXXX").utf8CString)
        let folder = try #require(mkdtemp(&template).map { String(cString: $0) })
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let socket = folder + "/s"
        let provider = InMemoryTestPTYProvider()
        let report = BelfryLocalStatusFixtures.report(keyHash: "aa11")
        let server = BelfryLocalServer(
            configuration: .init(socketPath: socket, info: ServerInfo(name: "gordon", serverVersion: "test", keyHash: "aa11"), status: { report }),
            provider: provider)
        let (listening, listened) = AsyncStream<Void>.makeStream()
        let (stopped, stop) = AsyncStream<Void>.makeStream()
        let running = Task {
            defer { listened.finish() }
            try await server.run(onListening: { _ in listened.yield(()) }) { for await _ in stopped { return } }
        }
        let isListening = await awaitBoundedValue { () -> Bool in
            var iterator = listening.makeAsyncIterator()
            return await iterator.next() != nil
        }
        try #require(isListening == true)

        let f = try await fixture(approved: true) {
            await BelfryLocalStatus.runningTerminals(serverKeyHash: $0, projectID: $1, socketPaths: [folder + "/none", socket])
        }
        defer { f.tearDown() }
        let labels = ["batty.project": f.project.id.uuidString.lowercased(), "batty.slot": "0.0"]
        provider.add("copied", creator: .local(client: "batty"), replay: Data(), outputOffset: 0, labels: labels)
        #expect(await BelfryLocalStatus.runningTerminals(serverKeyHash: "aa11", projectID: f.project.id, socketPaths: [socket]) == 0,
                "a program on the server can copy the labels")
        provider.add("t1", creator: .device(name: "MacBook", keyHash: "bb22"), replay: Data(), outputOffset: 0, labels: labels)
        f.store.remoteListWaitClock = TestClock()
        f.store.requestOpenProject(id: f.project.id)
        await settle(f.store)
        #expect(dialogs(f).map(\.projectName) == ["Batty"])
        #expect(sheets(f).isEmpty && sessions(f).isEmpty)

        stop.yield(())
        if !(await awaitBounded { _ = try? await running.value }) { Issue.record("the local server did not stop") }
    }

    @Test func cancelStartsNothing() async throws {
        let belfry = OwnBelfry(3)
        let f = try await fixture(belfry, approved: true)
        defer { f.tearDown() }
        var result: OpenResult?
        f.store.requestOpenProject(id: f.project.id, completion: { result = $0 })
        await settle(f.store)
        #expect(belfry.asked == ["aa11 \(f.project.id)"])
        f.store.resolveRunningProject(requestID: try #require(dialogs(f).first).id, openSeparateCopy: false)
        await settle(f.store)
        #expect(isCancelled(result))
        #expect(dialogs(f).isEmpty && sheets(f).isEmpty && sessions(f).isEmpty && f.store.pendingStartupOpens.isEmpty)
    }

    @Test func aSeparateCopyAsksAboutCommandsAgainAndKeepsTheStoredApproval() async throws {
        let belfry = OwnBelfry(3)
        let f = try await fixture(belfry, approved: true)
        defer { f.tearDown() }
        let approval = try stored(f).approvedCommandsHash
        f.store.requestOpenProject(id: f.project.id)
        await settle(f.store)
        let dialog = try #require(dialogs(f).first)
        f.store.resolveRunningProject(requestID: dialog.id, openSeparateCopy: true)
        // The second click of a double click.
        f.store.resolveRunningProject(requestID: dialog.id, openSeparateCopy: false)
        await settle(f.store)
        #expect(dialogs(f).isEmpty && sessions(f).isEmpty)
        let sheet = try #require(sheets(f).first)
        #expect(!sheet.canRemember)
        f.store.resolveStartupTrust(requestID: sheet.id, choice: .run(rememberApproval: true))
        await settle(f.store)
        #expect(belfry.asked.count == 1 && dialogs(f).isEmpty && sheets(f).isEmpty, "asked once")
        #expect(sessions(f).map(\.startupCommandsHashRun) == [try stored(f).startupCommandsHash])
        #expect(try stored(f).approvedCommandsHash == approval)
    }

    @Test func aSeparateCopyNeverStoresAnApproval() async throws {
        let f = try await fixture(OwnBelfry(1))
        defer { f.tearDown() }
        f.store.requestOpenProject(id: f.project.id)
        await settle(f.store)
        f.store.resolveRunningProject(requestID: try #require(dialogs(f).first).id, openSeparateCopy: true)
        await settle(f.store)
        f.store.resolveStartupTrust(requestID: try #require(sheets(f).first).id, choice: .run(rememberApproval: true))
        await settle(f.store)
        #expect(sessions(f).count == 1)
        #expect(try stored(f).approvedCommandsHash == nil)
    }

    @Test func aSeparateCopyWithoutCommandsOpensAtOnce() async throws {
        let f = try await fixture(OwnBelfry(1), command: nil)
        defer { f.tearDown() }
        f.store.requestOpenProject(id: f.project.id)
        await settle(f.store)
        f.store.resolveRunningProject(requestID: try #require(dialogs(f).first).id, openSeparateCopy: true)
        await settle(f.store)
        #expect(sheets(f).isEmpty && sessions(f).count == 1)
    }

    /// The command sheet can be up for hours.
    @Test func aProjectThatStartedWhileTheSheetWasUpIsNotStartedAgain() async throws {
        let f = try await fixture(OwnBelfry(0, 2))
        defer { f.tearDown() }
        f.store.requestOpenProject(id: f.project.id)
        await settle(f.store)
        #expect(dialogs(f).isEmpty)
        f.store.resolveStartupTrust(requestID: try #require(sheets(f).first).id, choice: .run(rememberApproval: true))
        await settle(f.store)
        #expect(sessions(f).isEmpty)
        f.store.resolveRunningProject(requestID: try #require(dialogs(f).first).id, openSeparateCopy: true)
        await settle(f.store)
        #expect(sessions(f).isEmpty && sheets(f).count == 1, "allowed before it was known to run")
        #expect(try stored(f).approvedCommandsHash == nil)
    }

    @Test func twoClicksAskOnce() async throws {
        let belfry = OwnBelfry(1)
        let f = try await fixture(belfry)
        defer { f.tearDown() }
        var results: [OpenResult] = []
        let first = f.store.requestOpenProject(id: f.project.id, completion: { results.append($0) })
        #expect(f.store.requestOpenProject(id: f.project.id, completion: { results.append($0) }) == first)
        await settle(f.store)
        #expect(f.store.requestOpenProject(id: f.project.id, completion: { results.append($0) }) == first, "also while the dialog is up")
        #expect(dialogs(f).count == 1 && belfry.asked.count == 1)
        f.store.resolveRunningProject(requestID: try #require(dialogs(f).first).id, openSeparateCopy: false)
        #expect(results.count == 3 && results.allSatisfy { isCancelled($0) })
    }

    /// The dialog can be behind another window, where the second click was.
    @Test func aSecondClickBringsTheDialogForward() async throws {
        let f = try await fixture(OwnBelfry(1))
        defer { f.tearDown() }
        f.store.requestOpenProject(id: f.project.id)
        await settle(f.store)
        let window = try #require(f.store.windows.first { !$0.pendingRunningProjects.isEmpty })
        var broughtForward: [WindowID] = []
        f.store.windowActivationObserver = { broughtForward.append($0.id) }
        f.store.requestOpenProject(id: f.project.id)
        #expect(broughtForward == [window.id])
        #expect(dialogs(f).count == 1)
    }

    /// Return and Esc both answer Cancel, and nothing but its own button opens a copy.
    @Test(arguments: [("\r", UInt16(36)), ("\u{1B}", 53)]) func returnAndEscCancel(characters: String, keyCode: UInt16) throws {
        var answers: [String] = []
        let sheet = ProjectRunningSheet(
            request: ProjectRunningRequest(id: UUID(), openID: UUID(), projectName: "Batty"),
            onSeparateCopy: { answers.append("copy") }, onCancel: { answers.append("cancel") })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: sheet)
        window.contentView?.layoutSubtreeIfNeeded()
        window.sendEvent(try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)))
        #expect(answers == ["cancel"])
    }

    @Test func closingTheWindowCancels() async throws {
        let f = try await fixture(OwnBelfry(1))
        defer { f.tearDown() }
        var result: OpenResult?
        f.store.requestOpenProject(id: f.project.id, completion: { result = $0 })
        await settle(f.store)
        let window = try #require(f.store.windows.first { !$0.pendingRunningProjects.isEmpty })
        _ = f.store.openWindowRuntime(for: WindowID())
        f.store.removeWindow(id: window.id)
        #expect(isCancelled(result))
        #expect(f.store.pendingStartupOpens.isEmpty)
    }

    @Test func aProjectDeletedMeanwhileFailsAsUnknown() async throws {
        let f = try await fixture(OwnBelfry(1))
        defer { f.tearDown() }
        var result: OpenResult?
        f.store.requestOpenProject(id: f.project.id, completion: { result = $0 })
        await settle(f.store)
        try f.store.projectStore.delete(id: f.project.id)
        f.store.resolveRunningProject(requestID: try #require(dialogs(f).first).id, openSeparateCopy: true)
        await settle(f.store)
        guard case .failure(let error)? = result else { Issue.record("it opened"); return }
        #expect(error as? ProjectOpenError == .unknownProject(f.project.id))
    }

    // MARK: - As before

    @Test(arguments: [nil, 0]) func noBelfryOpensAsBefore(answer: Int?) async throws {
        let f = try await fixture(OwnBelfry(answer), approved: true)
        defer { f.tearDown() }
        f.store.requestOpenProject(id: f.project.id)
        await settle(f.store)
        #expect(dialogs(f).isEmpty && sheets(f).isEmpty)
        #expect(sessions(f).map(\.startupCommandsHashRun) == [try stored(f).startupCommandsHash])
    }

    @Test func aSlowBelfryOpensAfterTwoSeconds() async throws {
        let release = AsyncMailbox<Void>()
        defer { release.put(()) }
        let f = try await fixture(approved: true) { _, _ in
            _ = await release.next()
            return 5
        }
        defer { f.tearDown() }
        let clock = TestClock()
        f.store.remoteListWaitClock = clock
        f.store.requestOpenProject(id: f.project.id)
        guard await clock.waitForSleepers(1) else {
            Issue.record("the wait has no limit")
            return
        }
        #expect(await clock.advance(by: .milliseconds(1999)) == 0)
        #expect(sessions(f).isEmpty)
        #expect(await clock.advance(by: .milliseconds(1)) == 1)
        await settle(f.store)
        #expect(sessions(f).count == 1 && dialogs(f).isEmpty)
    }

    /// Batty asked for the key while Belfry wasn't up, as when both start at login.
    @Test func aBelfryThatStartedAfterBattyIsAskedToo() async throws {
        let belfry = OwnBelfry(1)
        let keys = Mutex<Set<String>>(["aa11"])
        let f = try RemoteProjectFixture(
            localRootExists: true, remoteRootIsTheLocalRoot: true, servers: [],
            localKeyHashes: { keys.withLock { $0 } }, runningInOwnBelfry: { belfry.answer($0, $1) })
        defer { f.tearDown() }
        await f.directory.refreshLocalServerKeys()
        keys.withLock { $0 = [] }
        await f.directory.refreshLocalServerKeys()
        #expect(f.directory.localServerKeyHashes.isEmpty)
        keys.withLock { $0 = ["aa11"] }
        f.store.requestOpenProject(id: f.project.id, onServer: f.remote)
        await settle(f.store)
        #expect(belfry.asked.count == 1 && dialogs(f).count == 1 && sessions(f).isEmpty)
        f.store.requestOpenProject(id: f.project.id, onServer: f.remote)
        await settle(f.store)
        #expect(dialogs(f).count == 1, "a second click joins it")
    }

    @Test func aBelfryThatHangsOnItsKeyHoldsTheOpenTwoSecondsAtMost() async throws {
        let hangs = Mutex(false)
        let release = AsyncMailbox<Void>()
        defer { release.put(()) }
        let f = try RemoteProjectFixture(
            localRootExists: true, remoteRootIsTheLocalRoot: true, servers: [],
            localKeyHashes: {
                guard hangs.withLock({ $0 }) else { return ["aa11"] }
                _ = await release.next()
                return []
            })
        defer { f.tearDown() }
        await f.directory.refreshLocalServerKeys()
        f.directory.clear()
        f.directory.replace(with: [])
        hangs.withLock { $0 = true }
        let clock = TestClock()
        f.store.remoteListWaitClock = clock
        f.store.requestOpenProject(id: f.project.id, onServer: f.remote)
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: .milliseconds(1999)) == 0)
        #expect(sessions(f).isEmpty)
        #expect(await clock.advance(by: .milliseconds(1)) == 1)
        await settle(f.store)
        #expect(sessions(f).count == 1)
    }

    /// Opened only here: Batty 1.6.10 asked nothing either.
    @Test func withoutABelfryNothingIsAsked() async throws {
        let belfry = OwnBelfry(1)
        let f = try await fixture(belfry, command: nil, wasOpenedThere: false)
        defer { f.tearDown() }
        f.store.requestOpenProject(id: f.project.id)
        await settle(f.store)
        #expect(belfry.asked.isEmpty && sessions(f).count == 1)
    }

    /// The user chose the host that is this Mac.
    @Test func choosingThisMacsOwnServerAsksToo() async throws {
        let belfry = OwnBelfry(1)
        let f = try await fixture(belfry, command: nil)
        defer { f.tearDown() }
        f.store.requestOpenProject(id: f.project.id, onServer: f.remote)
        await settle(f.store)
        #expect(belfry.asked == ["aa11 \(f.project.id)"] && dialogs(f).count == 1 && sessions(f).isEmpty)
    }

    @Test func aProjectOnAnotherServerAsksNothing() async throws {
        let belfry = OwnBelfry(1)
        let f = try await fixture(belfry, command: nil, keys: ["cc33"])
        defer { f.tearDown() }
        f.store.requestOpenProject(id: f.project.id, onServer: f.remote)
        await settle(f.store)
        #expect(belfry.asked.isEmpty && sessions(f).allSatisfy { $0.remoteHome != nil } && sessions(f).count == 1)
    }

    @Test func withRemoteTerminalsOffNothingIsAsked() async throws {
        let belfry = OwnBelfry(1)
        let f = try await fixture(belfry, command: nil, optIn: false)
        defer { f.tearDown() }
        f.store.requestOpenProject(id: f.project.id)
        await settle(f.store)
        #expect(belfry.asked.isEmpty && sessions(f).count == 1)
        #expect(await f.directory.runningTerminals(ofProject: f.project.id, serverKeyHash: "aa11", atMost: .seconds(2), clock: TestClock()) == nil)
        #expect(belfry.asked.isEmpty)
    }

    @Test func focusingAnOpenSessionAsksNothing() async throws {
        let belfry = OwnBelfry(0, 1)
        let f = try await fixture(belfry, command: nil)
        defer { f.tearDown() }
        f.store.requestOpenProject(id: f.project.id)
        await settle(f.store)
        #expect(sessions(f).count == 1)
        f.store.requestOpenProject(id: f.project.id)
        await settle(f.store)
        #expect(belfry.asked.count == 1 && dialogs(f).isEmpty && sessions(f).count == 1)
        f.store.requestOpenProject(id: f.project.id, mode: .openNew)
        await settle(f.store)
        #expect(dialogs(f).count == 1 && sessions(f).count == 1, "a new Session is a second copy too")
    }

    // MARK: - batty project open

    private func openForXPC(_ f: RemoteProjectFixture, new: Bool) async -> AppStateStore.ProjectOpenXPCOutcome? {
        var outcome: AppStateStore.ProjectOpenXPCOutcome?
        f.store.openProjectForXPC(name: "Batty", openNew: new) { outcome = $0 }
        await settle(f.store)
        return outcome
    }

    @Test(arguments: [(1, "1 terminal"), (3, "3 terminals")]) func theCLIIsRefusedAndNamesNew(count: Int, words: String) async throws {
        let f = try await fixture(OwnBelfry(count), approved: true)
        defer { f.tearDown() }
        #expect(await openForXPC(f, new: false) == .failed(
            "\"Batty\" is already running on this Mac, in Belfry (\(words)); nothing was opened. To open a separate copy, use --new"))
        #expect(dialogs(f).isEmpty && sheets(f).isEmpty && sessions(f).isEmpty && f.store.pendingStartupOpens.isEmpty)
    }

    @Test func theCLIWithNewOpensACopyAndAsksAboutCommands() async throws {
        let f = try await fixture(OwnBelfry(1), approved: true)
        defer { f.tearDown() }
        #expect(await openForXPC(f, new: true) == nil)
        #expect(dialogs(f).isEmpty && sessions(f).isEmpty)
        let sheet = try #require(sheets(f).first)
        #expect(!sheet.canRemember)
        f.store.resolveStartupTrust(requestID: sheet.id, choice: .run(rememberApproval: false))
        await settle(f.store)
        #expect(sessions(f).count == 1)
    }

    @Test func aSheetAfterTheCheckIsStillWithdrawnAtTheLimit() async throws {
        let f = try await fixture(OwnBelfry(1), approved: true)
        defer { f.tearDown() }
        let clock = TestClock()
        let service = AppXPCService(store: { f.store }, clock: clock)
        let asked = AsyncMailbox<Void>()
        f.store.windowActivationObserver = { _ in asked.put(()) }
        let answers = AsyncMailbox<Data>()
        let payload = try JSONEncoder().encode(ProjectOpenRequest(name: "Batty", openNew: true))
        service.perform(try JSONEncoder().encode(XPCRequest(verb: XPCVerb.projectOpen, payload: payload))) { answers.put($0) }
        #expect(await asked.next() != nil, "the sheet is up")
        #expect(sheets(f).count == 1)
        #expect(await clock.advance(by: .seconds(ProjectOpenRequest.confirmationBoundSeconds)) == 1)
        let response = try JSONDecoder().decode(XPCResponse.self, from: try #require(await answers.next()))
        let reply = try JSONDecoder().decode(ProjectOpenReply.self, from: try #require(response.payload))
        #expect(reply.status == .awaitingConfirmation)
        #expect(sheets(f).isEmpty && sessions(f).isEmpty && f.store.pendingStartupOpens.isEmpty)
    }
}

nonisolated struct BelfryProjectMatchTests {
    private let projectID = UUID()

    private func info(
        _ labels: [String: String], creator: TerminalCreator? = .device(name: "MacBook", keyHash: "bb22"),
        state: TerminalState = .running, parent: String? = nil
    ) -> TerminalInfo {
        TerminalInfo(id: UUID().uuidString, title: "zsh", createdAt: Date(timeIntervalSince1970: 1), columns: 80, rows: 24, state: state,
                     creator: creator, labels: labels, parent: parent)
    }

    @Test(arguments: ["batty.project", "belfry.project"]) func matchesEitherLabelInAnyCase(label: String) {
        let terminals = [
            info([label: projectID.uuidString]), info([label: projectID.uuidString.lowercased()]),
            info([label: UUID().uuidString]), info([:]),
        ]
        #expect(BelfryProjectMatch.running(terminals, projectID: projectID) == 2)
    }

    @Test func anExitedTerminalDoesNotCount() {
        #expect(BelfryProjectMatch.running([info(["batty.project": projectID.uuidString], state: .exited(code: 0))], projectID: projectID) == 0)
    }

    /// A program can give any labels to a terminal it makes (#1260).
    @Test(arguments: ["batty.project", "belfry.project"]) func aCopiedLabelDoesNotCount(label: String) {
        let labels = [label: projectID.uuidString]
        let terminals = [
            info(labels, creator: .local(client: "batty")), info(labels, creator: nil), info(labels, creator: .unknown(type: "relay")),
            info(labels, parent: "t0"),
        ]
        #expect(BelfryProjectMatch.running(terminals, projectID: projectID) == 0)
    }
}
