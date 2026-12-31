// RemoteViewHelperReconnectTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// The server views' real sources over `GatewayRemoteData` and
/// `GatewayClient`, with a raw peer as BattyGateway that goes away and comes
/// back (#1074).
@MainActor
struct RemoteViewHelperReconnectTests {
    enum View: String, CaseIterable {
        case gitStatus, systemMetrics, processStatus, logs

        /// Subscriptions the view holds.
        var openCount: Int { self == .systemMetrics ? 2 : 1 }
    }

    private static let server = RemoteDataFixtures.server

    /// A started source; `delivered` gets one entry per state, snapshot,
    /// sample or log batch.
    private struct Running {
        var statuses = AsyncMailbox<RemoteViewStatus>()
        var delivered = AsyncMailbox<Bool>()
        var logEvents = AsyncMailbox<LogsSourceEvent>()
        var setPaused: (Bool) -> Void = { _ in }
        var refresh: @MainActor @Sendable () async -> Void = {}
        var stop: () -> Void = {}
        /// Keeps the source alive.
        var source: AnyObject?
    }

    private func start(_ view: View, _ harness: ReconnectHarness, gitPath: String = "~/Developer/Batty") -> Running {
        let data = GatewayRemoteData(client: harness.client, isEnabled: { true })
        var running = Running()
        let (statuses, delivered, logEvents) = (running.statuses, running.delivered, running.logEvents)
        switch view {
        case .gitStatus:
            let source = RemoteGitStatusSource(server: Self.server, data: data, capabilities: { _ in ["git/1", ServerCapability.gitRescan] })
            source.onStatus = { statuses.put($0) }
            source.start(path: gitPath, paused: false, onState: { _ in delivered.put(true) }, onRefreshing: { _ in })
            running.setPaused = { source.setPaused($0) }
            running.refresh = { await source.refresh() }
            running.stop = { source.stop() }
            running.source = source
        case .systemMetrics:
            let source = RemoteSystemMetricsSource(server: Self.server, data: data, capabilities: { _ in nil })
            source.onStatus = { statuses.put($0) }
            source.start(interval: .seconds(1), paused: false) { _ in delivered.put(true) }
            running.setPaused = { source.setPaused($0) }
            running.stop = { source.stop() }
            running.source = source
        case .processStatus:
            let source = RemoteProcessStatusSource(server: Self.server, remoteTab: { _ in nil }, data: data, capabilities: { _ in nil })
            source.onStatus = { statuses.put($0) }
            source.start(target: .pinned(42), interval: .seconds(1), paused: false) { _ in delivered.put(true) }
            running.setPaused = { source.setPaused($0) }
            running.stop = { source.stop() }
            running.source = source
        case .logs:
            let source = RemoteLogsSource(server: Self.server, data: data, capabilities: { _ in ["logs/1+macos"] })
            source.onStatus = { statuses.put($0) }
            source.start(settings: LogsStreamSettings(predicate: "process == \"x\""), paused: false) { event in
                logEvents.put(event)
                if case .batch = event { delivered.put(true) }
            }
            running.setPaused = { source.setPaused($0) }
            running.stop = { source.stop() }
            running.source = source
        }
        return running
    }

    /// Opens what the view asks for and sends each one payload, always with
    /// the same `seq`, as a new helper would.
    private func serve(_ view: View, _ peer: RawGatewayPeer) async throws -> [GatewayDataOpen] {
        var opens: [GatewayDataOpen] = []
        for _ in 0..<view.openCount {
            let open = try await peer.nextDataOpen()
            opens.append(open)
            let service = open.open.service
            let (kind, json): (GatewayDataPayload.Kind, Data) = switch service {
            case "git":
                (.snapshot, try RemoteDataFixtures.json(GitStatusUpdate(state: .snapshot, status: RemoteDataFixtures.statusFixture())))
            case "host":
                (.snapshot, try RemoteDataFixtures.json(RemoteDataFixtures.macSnapshot))
            case "processes" where view == .systemMetrics:
                (.snapshot, try RemoteDataFixtures.json(RemoteDataFixtures.macProcessList))
            case "processes":
                (.snapshot, try RemoteDataFixtures.json(encoding: RemoteDataFixtures.processSnapshot(.running, process: RemoteDataFixtures.processDetail())))
            default:
                (.events, try BelfryJSON.encoder().encode(LogBatch(dropped: 0, records: [
                    LogRecord(time: LogTime(microsecondsSince1970: 1_850_000_000_000_000), level: .info, subsystem: "s",
                              category: "c", process: "x", pid: 7, message: "m", messageTruncated: nil),
                ])))
            }
            peer.send(.dataOpened(GatewayDataOpened(subscriptionID: open.subscriptionID, opened: DataOpened(service: service, version: 1), epoch: "e")))
            peer.send(.dataPayload(GatewayDataPayload(subscriptionID: open.subscriptionID, kind: kind, seq: 1, json: json)))
        }
        return opens
    }

    private func interrupted(_ running: Running) async -> Bool {
        await running.statuses.next { if case .interrupted = $0 { true } else { false } } != nil
    }

    private func isLive(_ running: Running) async -> Bool {
        await running.statuses.next { $0 == .live } != nil
    }

    @Test(arguments: View.allCases)
    func eachViewGetsDataAgainAfterTheHelperReturns(view: View) async throws {
        let harness = ReconnectHarness()
        let running = start(view, harness)
        let first = try await harness.acceptedPeer()
        let before = try await serve(view, first)
        #expect(await running.delivered.next() == true)
        #expect(await isLive(running))

        first.close()
        #expect(await interrupted(running))
        #expect(await harness.fireRetry(after: 1))
        // Everything the first helper sent has been handled.
        while !running.delivered.buffered.isEmpty { _ = await running.delivered.next() }
        let second = try await harness.acceptedPeer()
        #expect(try await serve(view, second) == before)
        #expect(await isLive(running))
        #expect(await running.delivered.next() == true)
        #expect(harness.opener.count == 2)
        running.stop()
        harness.client.stop()
    }

    @Test func logsMarksTheGap() async throws {
        let harness = ReconnectHarness()
        let running = start(.logs, harness)
        let first = try await harness.acceptedPeer()
        _ = try await serve(.logs, first)
        #expect(await running.logEvents.next() == .started)
        guard case .batch? = await running.logEvents.next() else {
            Issue.record("expected a batch")
            return
        }
        first.close()
        #expect(await interrupted(running))
        #expect(await harness.fireRetry(after: 1))
        _ = try await serve(.logs, try await harness.acceptedPeer())
        #expect(await running.logEvents.next() == .reconnected)
        #expect(await running.logEvents.next() == .started)
        running.stop()
        harness.client.stop()
    }

    @Test func gitStatusTryAgainRescansAfterTheHelperReturns() async throws {
        let harness = ReconnectHarness()
        let running = start(.gitStatus, harness)
        let first = try await harness.acceptedPeer()
        _ = try await serve(.gitStatus, first)
        #expect(await running.delivered.next() == true)
        first.close()
        #expect(await interrupted(running))
        #expect(await harness.clock.waitForSleepers(1))

        // Try Again connects at once.
        await running.refresh()
        let second = try await harness.acceptedPeer()
        let open = try #require(try await serve(.gitStatus, second).first)
        #expect(await running.delivered.next() == true)
        let refreshed = Task { await running.refresh() }
        guard case .request(let request)? = await second.messages.next() else {
            Issue.record("expected a request")
            return
        }
        #expect(request.call == .dataRequest(subscriptionID: open.subscriptionID, DataRequest(name: GitService.Request.rescan, params: nil)))
        second.send(.response(GatewayResponse(id: request.id, result: .success(.dataResponse(.null)))))
        await refreshed.value
        #expect(harness.opener.count == 2)
        running.stop()
        harness.client.stop()
    }

    @Test(arguments: View.allCases)
    func aHiddenViewWaitsUntilShown(view: View) async throws {
        let harness = ReconnectHarness()
        let running = start(view, harness)
        let first = try await harness.acceptedPeer()
        let before = try await serve(view, first)
        #expect(await running.delivered.next() == true)
        running.setPaused(true)
        for _ in 0..<view.openCount {
            guard case .dataPause? = await first.messages.next() else {
                Issue.record("expected dataPause")
                return
            }
        }
        first.close()
        #expect(await interrupted(running))
        harness.settle()
        #expect(harness.hasNoRetry)
        _ = await harness.clock.advance(by: .seconds(60))
        harness.settle()
        #expect(harness.opener.count == 1)

        while !running.delivered.buffered.isEmpty { _ = await running.delivered.next() }
        running.setPaused(false)
        let second = try await harness.acceptedPeer()
        // A second subscription's resume may come after the first's reconnected.
        #expect(try await serve(view, second).map(\.subscriptionID) == before.map(\.subscriptionID))
        #expect(await running.delivered.next() == true)
        #expect(harness.opener.count == 2)
        running.stop()
        harness.client.stop()
    }

    /// A Git Status Pane on a folder that isn't a repository also holds a
    /// `files/1` subscription, which mustn't keep a hidden Pane reconnecting.
    @Test func aHiddenGitStatusOutsideARepositoryDoesNotReconnect() async throws {
        let harness = ReconnectHarness()
        let running = start(.gitStatus, harness, gitPath: "~/Developer/Plain")
        let first = try await harness.acceptedPeer()
        let git = try await first.nextDataOpen()
        first.send(.dataOpened(GatewayDataOpened(subscriptionID: git.subscriptionID, opened: DataOpened(service: "git", version: 1), epoch: "e")))
        first.send(.dataPayload(GatewayDataPayload(subscriptionID: git.subscriptionID, kind: .snapshot, seq: 1,
                                                   json: try RemoteDataFixtures.json(GitStatusUpdate(state: .notARepository)))))
        #expect(try await first.nextDataOpen().open.service == "files")
        running.setPaused(true)
        harness.settle()
        first.close()
        #expect(await interrupted(running))
        harness.settle()
        #expect(harness.hasNoRetry)
        #expect(harness.opener.count == 1)
        running.stop()
        harness.client.stop()
    }
}
