// AppXPCServiceDeadlineTests.swift

@testable import BattyHostTestSupport
import BattyXPCCore
import Foundation
import Testing
@testable import BattyKitTestSupport
@testable import batty
@testable import BattyKit
@testable import BattySystemSupport

/// Every wait on it is over at once.
private nonisolated final class ExpiredClock: SchedulingClock {
    var now: Date { Date(timeIntervalSince1970: 0) }
    var uptime: Duration { .zero }
    func sleep(for duration: Duration) async {}
    func sleepStrictly(for duration: Duration) async {}
}

/// Every `XPCVerb`, read from its source, so that a new verb is covered
/// without a change here.
nonisolated func everyXPCVerb() throws -> [String] {
    let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../Sources/BattyXPCCore/XPCVerb.swift").standardizedFileURL
    let text = try String(contentsOf: source, encoding: .utf8)
    return text.matches(of: #/public static let \w+ = "(\w+)"/#).map { String($0.1) }
}

@MainActor
struct AppXPCServiceDeadlineTests {
    let testDefaults = TestDefaults()
    let store: AppStateStore
    let session: SessionRuntime

    init() throws {
        store = AppStateStore(preferences: testDefaults.defaults)
        session = try #require(store.addSession(title: "late"))
    }

    private struct Work: Equatable {
        var sessions: Int, panes: Int, tabs: Int, bells: Int
    }

    private var work: Work {
        let panes = store.windows.flatMap(\.sessions).flatMap(\.tree.allPanes)
        return Work(sessions: store.windows.flatMap(\.sessions).count, panes: panes.count, tabs: panes.flatMap(\.tabs).count, bells: store.bellFeed.entries.count)
    }

    private func respond(_ service: AppXPCService, _ request: XPCRequest, connectionID: ObjectIdentifier? = nil) async throws -> XPCResponse {
        let data = try JSONEncoder().encode(request)
        let reply: Data = await withCheckedContinuation { continuation in
            service.perform(data, connectionID: connectionID) { continuation.resume(returning: $0) }
        }
        return try JSONDecoder().decode(XPCResponse.self, from: reply)
    }

    enum Change: CaseIterable, Sendable { case paneSplit, tabNew, notify, paneSplitWait }

    private func send(_ change: Change, to endpoint: NSXPCListenerEndpoint) -> (isNotStarted: Bool, exitCode: Int32?) {
        func result<T>(_ outcome: AppServiceClient.Outcome<T>) -> (Bool, Int32?) {
            if case .notStarted = outcome { return (true, outcome.failure?.exitCode) }
            return (false, outcome.failure?.exitCode)
        }
        let pane = session.focusedPaneAnyKind.id
        switch change {
        case .paneSplit:
            return result(AppServiceClient.paneSplit(endpoint: endpoint, paneID: pane, direction: .horizontal, command: "./deploy.sh", timeout: 30))
        case .paneSplitWait:
            return result(AppServiceClient.paneSplit(endpoint: endpoint, paneID: pane, direction: .horizontal, command: "./deploy.sh", wait: true, waitTimeoutSeconds: 60, timeout: 90))
        case .tabNew:
            return result(AppServiceClient.tabNew(endpoint: endpoint, request: TabNewRequest(paneID: pane, sourceTabID: nil, command: "./deploy.sh", workingDirectory: nil, background: nil), timeout: 30))
        case .notify:
            let request = try? JSONEncoder().encode(NotifyRequest(tabID: nil, title: "late", body: nil, sound: false))
            let outcome: AppServiceClient.Outcome<NotifyReply> = AppServiceClient.perform(verb: XPCVerb.notify, requestPayload: request, endpoint: endpoint, timeout: 30, logLabel: "notify")
            return result(outcome)
        }
    }

    /// The hunter's case, over a real connection. The call itself holds the
    /// main actor, as a freeze would, until the app's answer arrives.
    @Test(arguments: Change.allCases)
    func aFrozenAppSaysSoAndNeverDoesTheWorkLater(_ change: Change) async throws {
        let before = work
        let registry = AppXPCConnectionRegistry()
        let service = AppXPCService(store: { [store] in store }, clock: ExpiredClock(), connectionRegistry: registry, resolvedShell: { "/bin/zsh" })
        let delegate = AppXPCListenerDelegate(exportedObject: service, connectionRegistry: registry)
        let listener = NSXPCListener.anonymous()
        listener.delegate = delegate
        listener.resume()
        defer { listener.invalidate() }
        let answer = send(change, to: listener.endpoint)
        #expect(answer.isNotStarted)
        #expect(answer.exitCode == XPCExitCode.notStarted)
        // Runs after the late request had its turn on the main actor.
        #expect(try await respond(service, XPCRequest(verb: XPCVerb.status)).ok)
        #expect(work == before)
    }

    /// As from an older `batty`, which sends no deadline and goes away.
    @Test func aClosedConnectionWithdrawsAWaitingRequest() async throws {
        let before = work
        let registry = AppXPCConnectionRegistry()
        let connection = NSXPCConnection(listenerEndpoint: NSXPCListener.anonymous().endpoint)
        registry.register(connection)
        let service = AppXPCService(store: { [store] in store }, clock: TestClock(), connectionRegistry: registry)
        let payload = try JSONEncoder().encode(PaneSplitRequest(paneID: session.focusedPaneAnyKind.id, direction: .horizontal))
        let request = try JSONEncoder().encode(XPCRequest(verb: XPCVerb.paneSplit, payload: payload))
        let reply: Data = await withCheckedContinuation { continuation in
            service.perform(request, connectionID: ObjectIdentifier(connection)) { continuation.resume(returning: $0) }
            registry.unregister(id: ObjectIdentifier(connection))
        }
        #expect(try JSONDecoder().decode(XPCResponse.self, from: reply).error == XPCNotStartedSignal.busy)
        #expect(try await respond(service, XPCRequest(verb: XPCVerb.status)).ok)
        #expect(work == before)
    }

    @Test func workThatHasStartedIsFinishedAndAnswered() async throws {
        let clock = TestClock()
        let service = AppXPCService(store: { [store] in store }, clock: clock, uptime: { 0 })
        let payload = try JSONEncoder().encode(ServerWaitRequest(port: 9999, waitTimeoutSeconds: 60))
        let answer = Task { try await respond(service, XPCRequest(verb: XPCVerb.serverWait, payload: payload, startBy: 10_000_000_000)) }
        await store.servers.waitForPendingEntryWaiters(1)
        await clock.waitForSleepers(1)
        await clock.advance(by: .seconds(60))
        let response = try await answer.value
        #expect(response.ok, "\(response.error ?? "")")
        let reply = try JSONDecoder().decode(ServerWaitReply.self, from: try #require(response.payload))
        #expect(reply.waitResult == .timedOut)
    }

    @Test func everyVerbButWatchIsClaimed() async throws {
        let verbs = try everyXPCVerb()
        #expect(verbs.count > 50 && verbs.contains(XPCVerb.watch), "precondition")
        let before = work
        let service = AppXPCService(store: { [store] in store }, clock: TestClock(), uptime: { 100 }, windowReady: { _ in })
        let folder = try JSONEncoder().encode(SessionNewRequest(path: "/tmp"))
        for verb in verbs where verb != XPCVerb.watch {
            let response = try await respond(service, XPCRequest(verb: verb, payload: verb == XPCVerb.sessionNew ? folder : nil, startBy: 50))
            #expect(response == XPCResponse(ok: false, error: XPCNotStartedSignal.busy), "\(verb)")
        }
        #expect(work == before)
    }

    @Test func aRequestInTimeOrWithoutADeadlineWorksAsBefore() async throws {
        let service = AppXPCService(store: { [store] in store }, clock: TestClock(), uptime: { 100 })
        #expect(try await respond(service, XPCRequest(verb: XPCVerb.status)).ok)
        #expect(try await respond(service, XPCRequest(verb: XPCVerb.status, startBy: 101)).ok)
    }
}
