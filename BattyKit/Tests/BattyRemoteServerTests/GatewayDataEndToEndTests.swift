// GatewayDataEndToEndTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattySystemSupport
@testable import BattyKitTestSupport
import BattyGatewayCore
import BelfryIdentity
import BelfryProtocol
import BelfryServer
import Foundation
import GatewayProtocol
import Testing

/// The gateway's data hub on its real path (`BelfryClients.live`, mutual TLS)
/// against a `BelfryServer` with an in-process `DataHub` on 127.0.0.1.
nonisolated struct GatewayDataEndToEndTests {
    /// No minimum interval and an hour between samples: a snapshot comes on
    /// open and on resume, never on its own.
    static let limits = DataLimits(connectionsPerDevice: 2, subscriptionsPerConnection: 32, operationsPerMinute: 600,
                                   operationsBurst: 100, maxMessageBytes: 2 * 1024 * 1024, minimumSnapshotIntervalSeconds: 0)
    static let opened = DataOpened(service: "counter", version: 1)

    private func makeHub() -> DataHub {
        DataHub(services: [CounterDataService()], limits: Self.limits, clock: TestDataClock(), epoch: "e1")
    }

    private struct Subscribed {
        var handle: GatewayDataHandle
        var events: AsyncMailbox<GatewayDataEvent>
    }

    private func subscribe(_ harness: EndToEndHarness, _ open: DataOpen) -> Subscribed {
        let events = AsyncMailbox<GatewayDataEvent>()
        let handle = harness.client.openData(target: harness.target, open: open) { events.put($0) }
        return Subscribed(handle: handle, events: events)
    }

    private func snapshot(_ events: AsyncMailbox<GatewayDataEvent>) async -> String? {
        guard case .payload(let payload)? = await events.next(where: { if case .payload = $0 { true } else { false } }),
              payload.kind == .snapshot else { return nil }
        return String(decoding: payload.json, as: UTF8.self)
    }

    @Test func subscriptionRoundTripsAgainstTheInProcessServer() async throws {
        let hub = makeHub()
        let harness = try await EndToEndHarness(dataHub: hub)
        let first = subscribe(harness, CounterDataService.open(source: "a"))
        #expect(await first.events.next() == .opened(Self.opened, epoch: "e1"))
        #expect(await snapshot(first.events) == "{\"n\":1}")
        first.handle.close()
        // The server reads frames in order: once this open is answered, the close was handled.
        let second = subscribe(harness, CounterDataService.open(source: "b"))
        #expect(await second.events.next() == .opened(Self.opened, epoch: "e1"))
        #expect(await hub.producerCount == 1)
        #expect(await hub.connectionCount == 1)
        #expect(first.events.buffered.isEmpty)
        await harness.shutdown()
    }

    /// Belfry's own `ping()` behind the seam: answered beside open subscriptions, and an error once closed.
    @Test func aRealServerAnswersAPingOnADataConnection() async throws {
        let harness = try await EndToEndHarness(dataHub: makeHub())
        let url = try #require(GatewayServerAddress(kind: .manual, host: "127.0.0.1", port: harness.port).baseURL)
        let link = try await BelfryClients.live(url, harness.serverIdentity.pin, harness.gateway, nil).openDataLink()
        _ = try await link.open(CounterDataService.open(source: "a"))
        let answered = await awaitBoundedValue { () -> Bool in (try? await link.ping()) != nil }
        #expect(answered == true)
        link.close()
        let afterwards = await awaitBoundedValue { () -> Bool in (try? await link.ping()) != nil }
        #expect(afterwards == false)
        await harness.shutdown()
    }

    @Test func pauseAndResumeAgainstTheInProcessServer() async throws {
        let harness = try await EndToEndHarness(dataHub: makeHub())
        let subscribed = subscribe(harness, CounterDataService.open(source: "a"))
        #expect(await subscribed.events.next() == .opened(Self.opened, epoch: "e1"))
        #expect(await snapshot(subscribed.events) == "{\"n\":1}")
        subscribed.handle.pause()
        subscribed.handle.resume()
        #expect(await snapshot(subscribed.events) == "{\"n\":2}")
        await harness.shutdown()
    }

    @Test func twoGatewaySubscribersAreOneHubSubscription() async throws {
        let hub = makeHub()
        let harness = try await EndToEndHarness(dataHub: hub)
        let first = subscribe(harness, CounterDataService.open(source: "a"))
        #expect(await first.events.next() == .opened(Self.opened, epoch: "e1"))
        #expect(await snapshot(first.events) == "{\"n\":1}")
        let second = subscribe(harness, CounterDataService.open(source: "a"))
        #expect(await second.events.next() == .opened(Self.opened, epoch: "e1"))
        #expect(await snapshot(second.events) == "{\"n\":1}")
        #expect(await hub.producerCount == 1)
        #expect(await hub.connectionCount == 1)
        await harness.shutdown()
    }

    /// Two System Metrics Panes on one server: the gateway opens `host/1`
    /// on Belfry once, and both get its snapshot.
    @MainActor
    @Test func twoRemoteSystemMetricsSourcesShareOneBelfrySubscription() async throws {
        let host = FakeHostDataService()
        let hub = DataHub(services: [host], limits: Self.limits, clock: TestDataClock(), epoch: "e1")
        let harness = try await EndToEndHarness(dataHub: hub)
        let data = GatewayRemoteData(client: harness.client, isEnabled: { true })
        let server = RemoteServerRef(pin: harness.target.pin, name: "loopback")
        let first = RemoteSystemMetricsSource(server: server, data: data)
        let second = RemoteSystemMetricsSource(server: server, data: data)
        let firstSnapshots = AsyncMailbox<SystemMetricsSnapshot>()
        let secondSnapshots = AsyncMailbox<SystemMetricsSnapshot>()
        first.start(interval: .seconds(1), paused: false) { firstSnapshots.put($0) }
        #expect(await firstSnapshots.next()?.cpu.coreCount == 6)
        second.start(interval: .seconds(1), paused: false) { secondSnapshots.put($0) }
        #expect(await secondSnapshots.next()?.cpu.coreCount == 6)
        #expect(host.subscribeCount == 1)
        #expect(await hub.producerCount == 1)
        first.stop()
        second.stop()
        await harness.shutdown()
    }

    /// A Process Status Pane following a remote Tab subscribes to its
    /// terminal, shows its process and answers the on-demand reads.
    @MainActor
    @Test func remoteProcessStatusFollowsATerminalAndAnswersRequests() async throws {
        let processes = FakeProcessesDataService()
        let hub = DataHub(services: [processes], limits: Self.limits, clock: TestDataClock(), epoch: "e1")
        let harness = try await EndToEndHarness(dataHub: hub)
        let data = GatewayRemoteData(client: harness.client, isEnabled: { true })
        let server = RemoteServerRef(pin: harness.target.pin, name: "loopback")
        let model = RemoteTabModel(server: server, clock: TestClock())
        model.apply(RemoteTerminalSnapshot(terminalID: "term-1", connection: .live(.controller)))
        let source = RemoteProcessStatusSource(server: server, remoteTab: { _ in model }, data: data)
        let samples = AsyncMailbox<ProcessStatusSample>()
        source.start(target: .followingTab(UUID()), interval: .seconds(1), paused: false) { samples.put($0) }
        let first = await samples.next()
        #expect(first?.runState == .running)
        #expect(first?.snapshot?.pid == 42)
        #expect(processes.targets == [.terminal(id: "term-1")])
        let files = await source.openFileListing(pid: 42)
        #expect(files?.items.map(\.path) == ["/tmp/log"])
        #expect(files?.totalCount == 2)
        let children = await source.childListing(pid: 42)
        #expect(children?.items.map(\.id) == [50])
        source.stop()
        await harness.shutdown()
    }

    /// The terminal ends on the server: the view tombstones as a closed Tab.
    @MainActor
    @Test func remoteProcessStatusTombstonesWhenTheTerminalEnds() async throws {
        let processes = FakeProcessesDataService()
        let hub = DataHub(services: [processes], limits: Self.limits, clock: TestDataClock(), epoch: "e1")
        let harness = try await EndToEndHarness(dataHub: hub)
        let data = GatewayRemoteData(client: harness.client, isEnabled: { true })
        let server = RemoteServerRef(pin: harness.target.pin, name: "loopback")
        let model = RemoteTabModel(server: server, clock: TestClock())
        model.apply(RemoteTerminalSnapshot(terminalID: "term-1", connection: .live(.controller)))
        let source = RemoteProcessStatusSource(server: server, remoteTab: { _ in model }, data: data)
        let samples = AsyncMailbox<ProcessStatusSample>()
        source.start(target: .followingTab(UUID()), interval: .seconds(1), paused: false) { samples.put($0) }
        #expect(await samples.next()?.runState == .running)
        processes.endTerminal()
        // A resume samples again; the terminal is gone by then.
        source.setPaused(true)
        source.setPaused(false)
        let tombstone = await samples.next()
        #expect(tombstone?.runState == .exited)
        #expect(tombstone?.hasNoSelection == false)
        #expect(tombstone?.snapshot?.pid == 42)
        source.stop()
        await harness.shutdown()
    }

    @Test func handOffReconnectsAndResubscribes() async throws {
        let hub = makeHub()
        let harness = try await EndToEndHarness(dataHub: hub)
        let subscribed = subscribe(harness, CounterDataService.open(source: "a"))
        #expect(await subscribed.events.next() == .opened(Self.opened, epoch: "e1"))
        #expect(await snapshot(subscribed.events) == "{\"n\":1}")
        await hub.handOff()
        guard case .interrupted(let interruption)? = await subscribed.events.next(where: { if case .interrupted = $0 { true } else { false } }) else {
            Issue.record("expected an interruption")
            await harness.shutdown()
            return
        }
        #expect(interruption.retrying)
        await hub.cancelHandOff()
        #expect(await harness.dataClock.waitForSleepers(1))
        #expect(await harness.dataClock.advance(by: .seconds(1)) == 1)
        #expect(await subscribed.events.next(where: { if case .opened = $0 { true } else { false } }) == .opened(Self.opened, epoch: "e1"))
        #expect(await snapshot(subscribed.events) != nil)
        await harness.shutdown()
    }

    /// The gateway asks for a third connection while the server still counts two that are dying. Belfry
    /// closes the oldest for it. Belfry 0.3.0 refused the new one instead; for that see
    /// `GatewayDataRelayTests.aThirdRefusalKeepsBackingOff`.
    @Test func viewsOpenAtOnceWhileTheServerStillCountsDeadConnections() async throws {
        let hub = makeHub()
        let harness = try await EndToEndHarness(dataHub: hub)
        var dead: [InProcessDataConnection] = []
        for _ in 0..<Self.limits.connectionsPerDevice {
            let connection = InProcessDataConnection(hub, pin: harness.gateway.pin, devices: harness.devices)
            #expect(await connection.isCounted())
            dead.append(connection)
        }
        let subscribed = subscribe(harness, CounterDataService.open(source: "a"))
        #expect(await subscribed.events.next() == .opened(Self.opened, epoch: "e1"))
        #expect(await dead[0].closed() == "\(BelfryCloseCode.tryAgainLater) \(BelfryCloseReason.replacedByNewerConnection)")
        for connection in dead { #expect(await connection.end()) }
        subscribed.handle.close()
        await harness.shutdown()
    }

    /// Eight views and two quick drops: 24 opens against Belfry's real budget of 20, refilled at one a second.
    /// Before the last round 20 - 8 + 1 - 8 + 2 = 7 are left for 8 opens, so one view has to wait.
    @Test func eightViewsSurviveTwoQuickDrops() async throws {
        let serverClock = TestDataClock()
        var limits = DataLimits.standard
        limits.minimumSnapshotIntervalSeconds = 0
        // Room for the dropped connections, however long the server counts them: this is about the budget only.
        limits.connectionsPerDevice = 8
        let harness = try await EndToEndHarness(dataHub: DataHub(services: [CounterDataService()], limits: limits, clock: serverClock, epoch: "e1"))
        let views = (0..<8).map { subscribe(harness, CounterDataService.open(source: "s\($0)")) }
        /// Waits until `view` opened, or for how it ended. Each wait for the budget lets both clocks run a second.
        func opens(_ view: Subscribed) async -> Bool {
            while true {
                let event = await view.events.next {
                    switch $0 {
                    case .opened, .ended: true
                    case .interrupted(let interruption): if case .dataRequestFailed = interruption.error { true } else { false }
                    case .payload: false
                    }
                }
                switch event {
                case .opened?:
                    return true
                case .interrupted?:
                    guard await harness.dataClock.waitForSleepers(1) else {
                        Issue.record("a view waits, but nothing opens it")
                        return false
                    }
                    serverClock.advance(by: .seconds(1))
                    _ = await harness.dataClock.advance(by: .seconds(1))
                default:
                    Issue.record("a view ended for good: \(String(describing: event))")
                    return false
                }
            }
        }
        rounds: for round in 0..<3 {
            for view in views {
                guard await opens(view) else { break rounds }
            }
            guard round < 2 else { break }
            harness.server.liveStreams.drop(harness.gateway.pin, .init(code: BelfryCloseCode.tryAgainLater, reason: BelfryCloseReason.serverRestarting), kinds: [.data])
            guard await harness.dataClock.waitForSleepers(1) else {
                Issue.record("no reconnect was scheduled")
                break
            }
            let wait: Duration = .seconds(1 << round)
            serverClock.advance(by: wait)
            _ = await harness.dataClock.advance(by: wait)
        }
        views.forEach { $0.handle.close() }
        await harness.shutdown()
    }

    @Test func unknownServiceIsRefusedWithItsCode() async throws {
        let harness = try await EndToEndHarness(dataHub: makeHub())
        let subscribed = subscribe(harness, DataOpen(service: "nope", version: 1, topic: "state"))
        guard case .ended(.refused(let error))? = await subscribed.events.next() else {
            Issue.record("expected a refusal")
            await harness.shutdown()
            return
        }
        #expect(error.code == .unknownService)
        await harness.shutdown()
    }

    private static let logsOpen = DataOpen(service: "logs", version: LogsService.version, topic: LogsService.Topic.stream,
                                           params: try? JSONValue(encoding: LogStreamParams(query: .predicate("subsystem == \"t\""))))

    /// One events batch from a `logs/1 stream` source goes through Belfry's
    /// client buffer and the hub to the app, records in order, nothing dropped.
    @Test func logsEventsBatchReachesTheApp() async throws {
        let hub = DataHub(services: [FakeLogsDataService()], limits: Self.limits, clock: TestDataClock(), epoch: "e1")
        let harness = try await EndToEndHarness(dataHub: hub)
        let subscribed = subscribe(harness, Self.logsOpen)
        var records: [LogRecord] = []
        while records.count < 2 {
            guard case .payload(let payload)? = await subscribed.events.next(where: {
                if case .payload(let payload) = $0 { payload.kind == .events } else { false }
            }) else {
                Issue.record("expected an events payload")
                break
            }
            let batch = try BelfryJSON.decoder().decode(LogBatch.self, from: payload.json)
            #expect(batch.dropped == 0)
            #expect(payload.droppedHere == 0)
            records += batch.records
        }
        #expect(records.map(\.message) == ["first", "second"])
        subscribed.handle.close()
        await harness.shutdown()
    }

    // MARK: - RemoteLogsSource against Belfry's own LogsDataService

    @MainActor
    private func remoteLogs(_ harness: EndToEndHarness, _ predicate: String) -> (RemoteLogsSource, AsyncMailbox<LogsSourceEvent>) {
        let data = GatewayRemoteData(client: harness.client, isEnabled: { true })
        let server = RemoteServerRef(pin: harness.target.pin, name: "loopback")
        let source = RemoteLogsSource(server: server, data: data, capabilities: { _ in ["logs/1+macos"] })
        let events = AsyncMailbox<LogsSourceEvent>()
        source.start(settings: LogsStreamSettings(predicate: predicate), paused: false) { events.put($0) }
        return (source, events)
    }

    private static func logsHub(_ runner: ScriptedLogCommandRunner) -> DataHub {
        DataHub(services: [LogsDataService(runner: runner)], limits: Self.limits, clock: TestDataClock(), epoch: "e1")
    }

    @MainActor
    @Test func remoteLogsSourceStreamsBelfrysRealLogsService() async throws {
        let runner = ScriptedLogCommandRunner(.stream([ScriptedLogCommandRunner.line(message: "hello from cameron")]))
        let harness = try await EndToEndHarness(dataHub: Self.logsHub(runner))
        let (source, events) = remoteLogs(harness, "subsystem == \"com.example.app\"")
        #expect(await events.next() == .started)
        guard case .batch(let entries, let dropped)? = await events.next() else {
            Issue.record("expected a batch")
            source.stop()
            await harness.shutdown()
            return
        }
        #expect(dropped == 0)
        #expect(entries.map(\.message) == ["hello from cameron"])
        #expect(entries.first?.process == "example")
        #expect(entries.first?.pid == 42)
        #expect(entries.first?.subsystem == "com.example.app")
        #expect(runner.streamCount == 1)
        source.stop()
        await harness.shutdown()
    }

    /// Load Earlier Records against Belfry's real `show`: a `history` open, `opened`, one `show`
    /// with `until`, and a `LogBatch` cut to `[since, until)`.
    @MainActor
    @Test func logsShowRoundTripsOverAHistoryChannel() async throws {
        let stamp = "2026-12-10 07:43:54.000001-0800"
        let inWindow = ScriptedLogCommandRunner.line(message: "earlier on cameron")
        let afterUntil = ScriptedLogCommandRunner.line(message: "too late").replacingOccurrences(of: stamp, with: "2026-12-10 07:45:54.000001-0800")
        let runner = ScriptedLogCommandRunner(.show([inWindow, afterUntil]))
        let harness = try await EndToEndHarness(dataHub: Self.logsHub(runner))
        let data = GatewayRemoteData(client: harness.client, isEnabled: { true })
        let server = RemoteServerRef(pin: harness.target.pin, name: "loopback")
        let source = RemoteLogsSource(server: server, data: data,
                                      capabilities: { _ in ["logs/1+macos", ServerCapability.logsShowUntil] })
        source.start(settings: LogsStreamSettings(predicate: "subsystem == \"com.example.app\""), paused: true) { _ in }
        source.setPaused(false)
        let time = try #require(LogTime(stamp)).date
        let results = AsyncMailbox<LogsHistoryResult>()
        source.showHistory(LogsHistoryRequest(settings: LogsStreamSettings(predicate: "subsystem == \"com.example.app\""),
                                              since: time.addingTimeInterval(-60), until: time.addingTimeInterval(60))) {
            results.put($0)
        }
        guard case .records(let entries, let olderLeftOut)? = await results.next() else {
            Issue.record("expected records")
            source.stop()
            await harness.shutdown()
            return
        }
        #expect(entries.map(\.message) == ["earlier on cameron"])
        #expect(olderLeftOut == 0)
        let show = try #require(runner.arguments.first { $0.first == "show" })
        #expect(show.contains("--end"))
        source.stop()
        await harness.shutdown()
    }

    @MainActor
    @Test func remoteLogsSourceShowsLogsOwnRefusal() async throws {
        let runner = ScriptedLogCommandRunner(.refuse(status: 64, stderr: "log: Bad predicate (subsystem ==)"))
        let harness = try await EndToEndHarness(dataHub: Self.logsHub(runner))
        let (source, events) = remoteLogs(harness, "subsystem ==")
        #expect(await events.next() == .refused(message: "log: Bad predicate (subsystem ==)"))
        source.stop()
        await harness.shutdown()
    }

    @MainActor
    @Test func twoRemoteLogsSourcesWithTheSamePredicateShareOneStream() async throws {
        let runner = ScriptedLogCommandRunner(.stream([]))
        let harness = try await EndToEndHarness(dataHub: Self.logsHub(runner))
        let (first, firstEvents) = remoteLogs(harness, "subsystem == \"a\"")
        #expect(await firstEvents.next() == .started)
        let (second, secondEvents) = remoteLogs(harness, "subsystem == \"a\"")
        #expect(await secondEvents.next() == .started)
        #expect(runner.streamCount == 1)
        first.stop()
        second.stop()
        await harness.shutdown()
    }

    @MainActor
    @Test func thirdDistinctQueryFromThisMacIsRefusedAtTheDeviceLimit() async throws {
        let runner = ScriptedLogCommandRunner(.stream([]))
        let harness = try await EndToEndHarness(dataHub: Self.logsHub(runner))
        let (first, firstEvents) = remoteLogs(harness, "subsystem == \"a\"")
        #expect(await firstEvents.next() == .started)
        let (second, secondEvents) = remoteLogs(harness, "subsystem == \"b\"")
        #expect(await secondEvents.next() == .started)
        let (third, thirdEvents) = remoteLogs(harness, "subsystem == \"c\"")
        #expect(await thirdEvents.next() == .refused(message: RemoteLogsText.deviceLimit(server: "loopback")))
        #expect(runner.streamCount == 2)
        first.stop()
        second.stop()
        third.stop()
        await harness.shutdown()
    }

    @Test func logsOpenIsRefusedWithoutTheLogsBit() async throws {
        let hub = DataHub(services: [FakeLogsDataService()], limits: Self.limits, clock: TestDataClock(), epoch: "e1")
        let harness = try await EndToEndHarness(permissions: [.controlOwn, .observeOthers], dataHub: hub)
        let subscribed = subscribe(harness, Self.logsOpen)
        #expect(Self.isParked(await subscribed.events.next()))
        await harness.shutdown()
    }

    /// The gateway's "refused for want of a permission; waiting for a grant".
    private static func isParked(_ event: GatewayDataEvent?) -> Bool {
        guard case .interrupted(let interrupted)? = event, case .dataRequestFailed(let error) = interrupted.error else { return false }
        return error.code == .notPermitted && interrupted.attempt == 0 && !interrupted.retrying
    }

    private static func isInterrupted(_ event: GatewayDataEvent) -> Bool {
        if case .interrupted = event { true } else { false }
    }

    private func makeCounterAndLogsHub() -> DataHub {
        DataHub(services: [CounterDataService(), FakeLogsDataService()], limits: Self.limits, clock: TestDataClock(), epoch: "e1")
    }

    private func isOpened(_ event: GatewayDataEvent) -> Bool {
        if case .opened = event { true } else { false }
    }

    @Test func takingLogsAwayKeepsCounterAndParksLogs() async throws {
        let harness = try await EndToEndHarness(dataHub: makeCounterAndLogsHub())
        let counter = subscribe(harness, CounterDataService.open(source: "a"))
        #expect(await counter.events.next() == .opened(Self.opened, epoch: "e1"))
        #expect(await snapshot(counter.events) != nil)
        let logs = subscribe(harness, Self.logsOpen)
        #expect(await logs.events.next() == .opened(DataOpened(service: "logs", version: LogsService.version), epoch: "e1"))
        _ = try harness.server.setPermissions([.controlOwn, .observeOthers], for: harness.gateway.pin)
        #expect(await counter.events.next(where: isOpened) == .opened(Self.opened, epoch: "e1"))
        #expect(await snapshot(counter.events) != nil)
        #expect(Self.isParked(await logs.events.next(where: Self.isInterrupted)))
        #expect(harness.dataClock.pendingCount == 0)
        await harness.shutdown()
    }

    @Test func grantingLogsRevivesAParkedLogsSubscription() async throws {
        let harness = try await EndToEndHarness(permissions: [.controlOwn, .observeOthers], dataHub: makeCounterAndLogsHub())
        let logs = subscribe(harness, Self.logsOpen)
        #expect(Self.isParked(await logs.events.next()))
        // Past the 30 s linger: nothing was armed, so the connection is still there for the grant's 4001.
        #expect(await harness.dataClock.advance(by: .seconds(31)) == 0)
        _ = try harness.server.setPermissions(.standard, for: harness.gateway.pin)
        #expect(await logs.events.next(where: isOpened) == .opened(DataOpened(service: "logs", version: LogsService.version), epoch: "e1"))
        #expect(harness.dataClock.pendingCount == 0)
        await harness.shutdown()
    }

    /// The grant offers counter, not logs: the 4001 reconnect reopens logs once, and it parks again.
    @Test func refusedAgainAfterAnUnrelatedGrantStaysParked() async throws {
        let harness = try await EndToEndHarness(permissions: [.observeOthers], dataHub: makeCounterAndLogsHub())
        let logs = subscribe(harness, Self.logsOpen)
        #expect(Self.isParked(await logs.events.next()))
        _ = try harness.server.setPermissions([.controlOwn, .observeOthers], for: harness.gateway.pin)
        #expect(Self.isParked(await logs.events.next()))
        #expect(harness.dataClock.pendingCount == 0)
        // The link is still open: a counter subscription, now offered, opens on it.
        let counter = subscribe(harness, CounterDataService.open(source: "a"))
        #expect(await counter.events.next() == .opened(Self.opened, epoch: "e1"))
        #expect(logs.events.buffered.isEmpty)
        await harness.shutdown()
    }

    // MARK: - The terminal list, pushed (#1317)

    @MainActor
    private struct PushedList {
        var harness: EndToEndHarness
        var provider: InMemoryTestPTYProvider
        var clock: TestDataClock
        var feed: RemoteTerminalListFeed
        var events: AsyncMailbox<RemoteTerminalListFeed.Event>

        func nextList() async -> RemoteTerminalListFeed.List? {
            let event = await events.next { if case .list = $0 { true } else { false } }
            return if case .list(let list, _)? = event { list } else { nil }
        }
    }

    /// `mine` is this Mac's, `other` another one's.
    @MainActor
    private func pushedList(permissions: DevicePermissions = .standard) async throws -> PushedList {
        let provider = InMemoryTestPTYProvider(reportsTerminalChanges: true)
        let clock = TestDataClock()
        let service = try #require(TerminalsDataService(provider: provider))
        let hub = DataHub(services: [service], limits: Self.limits, clock: clock, epoch: "e1")
        let harness = try await EndToEndHarness(permissions: permissions, dataHub: hub, provider: provider)
        provider.add("mine", creator: harness.creator, replay: Data(), outputOffset: 0)
        provider.add("other", creator: .device(name: "Joe", keyHash: "dd44"), replay: Data(), outputOffset: 0)
        let events = AsyncMailbox<RemoteTerminalListFeed.Event>()
        let data = GatewayRemoteData(client: harness.client, isEnabled: { true })
        let server = RemoteServerRef(pin: harness.target.pin, name: "loopback")
        let opened = RemoteTerminalListFeed(server: server, mode: .closed, data: data, clock: TestClock()) { events.put($0) }
        let feed = try #require(opened)
        return PushedList(harness: harness, provider: provider, clock: clock, feed: feed, events: events)
    }

    @MainActor
    @Test func anAttentionIsPushed() async throws {
        let list = try await pushedList()
        #expect(await list.events.next() == .live)
        #expect(await list.nextList()?.terminals.map(\.id) == ["mine", "other"])
        list.provider.change("mine") { $0.attention = TerminalAttention(level: .question) }
        list.clock.advance(by: .seconds(10))
        let next = await list.events.next()
        guard case .list(let pushed, let onlyActivity)? = next else {
            Issue.record("no list, but \(String(describing: next))")
            return
        }
        #expect(pushed.terminals.first?.attention.level == .question && !onlyActivity)
        list.feed.cancel()
        await list.harness.shutdown()
    }

    @MainActor
    @Test(arguments: [true, false])
    func aChangeOfRightsBringsTheNewList(isGrant: Bool) async throws {
        let some: DevicePermissions = [.controlOwn], more: DevicePermissions = [.controlOwn, .observeOthers]
        let list = try await pushedList(permissions: isGrant ? some : more)
        #expect(await list.nextList()?.terminals.map(\.id) == (isGrant ? ["mine"] : ["mine", "other"]))
        _ = try list.harness.server.setPermissions(isGrant ? more : some, for: list.harness.gateway.pin)
        #expect(await list.events.next() == .lost)
        #expect(await list.events.next() == .live)
        #expect(await list.nextList()?.terminals.map(\.id) == (isGrant ? ["mine", "other"] : ["mine"]))
        list.feed.cancel()
        await list.harness.shutdown()
    }

    @MainActor
    @Test func readIsNewerThanWhatWasPushed() async throws {
        let list = try await pushedList()
        let first = try #require(await list.nextList())
        list.provider.change("other") { $0.state = .exited(code: 0) }
        try await list.provider.forget("other", by: ClientIdentity(deviceName: "Joe", keyHash: "dd44"))
        // No time passes: nothing more is pushed.
        let read = try #require(await list.feed.read())
        #expect(read.terminals.map(\.id) == ["mine"])
        #expect(read.order > first.order)
        list.feed.cancel()
        await list.harness.shutdown()
    }

    @Test func unpairingEndsDataSubscriptionsByPolicy() async throws {
        let harness = try await EndToEndHarness(dataHub: makeHub())
        let counter = subscribe(harness, CounterDataService.open(source: "a"))
        #expect(await counter.events.next() == .opened(Self.opened, epoch: "e1"))
        _ = try harness.server.unpair(harness.gateway.pin)
        #expect(await counter.events.next(where: { if case .ended = $0 { true } else { false } })
                == .ended(.disconnected(.policy(reason: BelfryCloseReason.deviceUnpaired))))
        #expect(harness.dataClock.pendingCount == 0)
        await harness.shutdown()
    }

    /// Unpaired before the view connects (#1290): it says so, keeps trying, and is back once paired again.
    @Test func aViewOfAMacUnpairedWhileAwayKeepsTrying() async throws {
        let harness = try await EndToEndHarness(dataHub: makeHub())
        try harness.server.unpair(harness.gateway.pin)
        let counter = subscribe(harness, CounterDataService.open(source: "a"))
        for attempt in 0..<3 {
            guard case .interrupted(let interruption)? = await counter.events.next() else {
                Issue.record("expected an interruption")
                await harness.shutdown()
                return
            }
            #expect(interruption.retrying)
            #expect(RemoteTerminalError(interruption.error, operation: .data, serverName: "loopback").kind == .notPaired)
            if attempt == 2 {
                harness.devices.save(PairedDevice(pin: harness.gateway.pin, name: "Batty", pairedAt: Date(), permissions: .standard))
            }
            #expect(await harness.dataClock.waitForSleepers(1))
            #expect(await harness.dataClock.advance(by: .seconds(1 << attempt)) == 1)
        }
        #expect(await counter.events.next() == .opened(Self.opened, epoch: "e1"))
        await harness.shutdown()
    }

    @Test func requestEchoesThroughTheGateway() async throws {
        let harness = try await EndToEndHarness(dataHub: makeHub())
        let subscribed = subscribe(harness, CounterDataService.open(source: "a"))
        #expect(await subscribed.events.next() == .opened(Self.opened, epoch: "e1"))
        let value: JSONValue = .object(["text": .string("hi")])
        #expect(try await subscribed.handle.request(DataRequest(name: "echo", params: value)) == value)
        await harness.shutdown()
    }
}

/// `host/1` with one fixed snapshot, counting the opens Belfry is asked for.
private nonisolated final class FakeHostDataService: DataService, @unchecked Sendable {
    let name = "host"
    let version = HostService.version
    private let lock = NSLock()
    private var subscribes = 0

    var subscribeCount: Int { lock.withLock { subscribes } }

    func subscribe(_ open: DataOpen, for caller: Caller) async throws(DataError) -> DataSubscriptionPlan {
        guard open.topic == HostService.topic else { throw DataError(code: .unknownRequest) }
        guard let params = try? (open.params ?? .null).decode(HostParams.self) else { throw DataError(code: .badParams) }
        lock.withLock { subscribes += 1 }
        let snapshot = HostSnapshot(cpu: .init(coreCount: 6), memory: .init(totalBytes: 100, usedBytes: 40),
                                    load: .init(one: 1, five: 1, fifteen: 1), uptimeSeconds: 1,
                                    sampledAt: Date(timeIntervalSince1970: 1_850_000_000))
        return DataSubscriptionPlan(opened: DataOpened(service: name, version: version), source: "host",
                                    interval: .seconds(params.interval ?? HostService.defaultIntervalSeconds)) {
            try BelfryJSON.encoder().encode(snapshot)
        }
    }
}

/// `processes/1 process` following one running process, until
/// `endTerminal()`, after which a sample ends the subscription `targetEnded`.
private nonisolated final class FakeProcessesDataService: DataService, @unchecked Sendable {
    let name = "processes"
    let version = ProcessesService.version
    private let lock = NSLock()
    private var openedTargets: [ProcessTarget] = []
    private var ended = false

    var targets: [ProcessTarget] { lock.withLock { openedTargets } }

    func endTerminal() {
        lock.withLock { ended = true }
    }

    func subscribe(_ open: DataOpen, for caller: Caller) async throws(DataError) -> DataSubscriptionPlan {
        guard open.topic == ProcessesService.processTopic else { throw DataError(code: .unknownRequest) }
        guard let params = try? (open.params ?? .null).decode(ProcessParams.self) else { throw DataError(code: .badParams) }
        lock.withLock { openedTargets.append(params.target) }
        let detail = ProcessDetail(pid: 42, name: "node", startedAt: Date(timeIntervalSince1970: 1_849_000_000),
                                   memoryMetric: .physFootprint)
        let snapshot = BelfryProtocol.ProcessSnapshot(runState: .running, pid: 42, process: detail,
                                       sampledAt: Date(timeIntervalSince1970: 1_850_000_000))
        return DataSubscriptionPlan(opened: DataOpened(service: name, version: version), source: "process",
                                    interval: .seconds(params.interval ?? ProcessesService.defaultIntervalSeconds)) { [self] in
            if lock.withLock({ ended }) { throw DataEnded(reason: .targetEnded, message: "the terminal has ended") }
            return try BelfryJSON.encoder().encode(snapshot)
        }
    }

    func request(_ request: DataRequest, on open: DataOpen, for caller: Caller) async throws(DataError) -> JSONValue {
        do {
            switch request.name {
            case ProcessesService.Request.openFiles:
                return try JSONValue(encoding: ProcessOpenFiles(files: [ProcessOpenFile(fd: 3, kind: .file, path: "/tmp/log")], totalCount: 2))
            case ProcessesService.Request.children:
                return try JSONValue(encoding: ProcessChildren(children: [ProcessChild(pid: 50, name: "npm", startedAt: Date(timeIntervalSince1970: 1_849_000_000))], totalCount: 1))
            default:
                throw DataError(code: .unknownRequest)
            }
        } catch let error as DataError {
            throw error
        } catch {
            throw DataError(code: .badParams)
        }
    }
}

/// `logs/1 stream` that starts, sends two records in one element, then stays open.
private nonisolated final class FakeLogsDataService: DataService {
    let name = "logs"
    let version = LogsService.version
    var dialect: String? { LogDialect.macOS }
    var permissions: DevicePermissions { [.controlOwn, .logs] }

    func subscribe(_ open: DataOpen, for caller: Caller) async throws(DataError) -> DataSubscriptionPlan {
        guard open.topic == LogsService.Topic.stream else { throw DataError(code: .unknownRequest) }
        let records = ["first", "second"].enumerated().map { index, message in
            LogRecord(time: LogTime(microsecondsSince1970: 1_850_000_000_000_000 + Int64(index)), level: .default,
                      subsystem: "t", process: "fake", pid: 7, message: message)
        }
        let encoded = (try? records.map { try BelfryJSON.encoder().encode($0) }) ?? []
        let plan = DataEventsPlan(batchInterval: .milliseconds(100), maxBatchBytes: 65_536, maxRecordsPerSecond: 200,
                                  maxQueuedRecords: 200, readyTimeout: .seconds(10)) {
            AsyncThrowingStream { continuation in
                continuation.yield(DataEvents())
                continuation.yield(DataEvents(records: encoded))
            }
        }
        return DataSubscriptionPlan(opened: DataOpened(service: name, version: version), source: "fake", events: plan)
    }
}

/// A `/usr/bin/log stream` stand-in for Belfry's `LogsDataService`: each `stream` call either
/// prints `log`'s header and the given ndjson lines, then runs until cancelled, or exits at once
/// with a status and stderr, as `log` refusing a predicate does.
private nonisolated final class ScriptedLogCommandRunner: CommandRunner, @unchecked Sendable {
    enum Script {
        case stream([String])
        case refuse(status: Int32, stderr: String)
        /// A `log show` that writes these lines and exits 0.
        case show([String])
    }

    private let script: Script
    private let lock = NSLock()
    private var streams = 0
    private var running: [UUID: CheckedContinuation<Void, Never>] = [:]

    init(_ script: Script) {
        self.script = script
    }

    var streamCount: Int { lock.withLock { streams } }

    private var commands: [[String]] = []
    var arguments: [[String]] { lock.withLock { commands } }

    static func line(message: String) -> String {
        #"{"eventType":"logEvent","messageType":"Default","timestamp":"2026-12-10 07:43:54.000001-0800","subsystem":"com.example.app","category":"general","processImagePath":"/usr/bin/example","processID":42,"eventMessage":"\#(message)"}"#
    }

    func run(_ command: CommandSpec) async throws(CommandError) -> CommandResult {
        throw .invalidCommand("only streams")
    }

    func stream(_ command: CommandSpec, onLine: @escaping @Sendable (CommandOutputLine) -> Void) async throws(CommandError) -> CommandResult {
        lock.withLock {
            streams += 1
            commands.append(command.arguments)
        }
        switch script {
        case .show(let lines):
            for line in lines { onLine(CommandOutputLine(bytes: Data(line.utf8))) }
            return CommandResult(outcome: .exited(0), stderr: Data())
        case .refuse(let status, let stderr):
            return CommandResult(outcome: .exited(status), stderr: Data(stderr.utf8))
        case .stream(let lines):
            onLine(CommandOutputLine(bytes: Data("Filtering the log data using \"subsystem == \\\"x\\\"\"".utf8)))
            for line in lines { onLine(CommandOutputLine(bytes: Data(line.utf8))) }
            let id = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    let cancelled = lock.withLock { () -> Bool in
                        if Task.isCancelled { return true }
                        running[id] = continuation
                        return false
                    }
                    if cancelled { continuation.resume() }
                }
            } onCancel: {
                lock.withLock { running.removeValue(forKey: id) }?.resume()
            }
            return CommandResult(outcome: .interrupted)
        }
    }

    func stop() async {
        let all = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            defer { running.removeAll() }
            return Array(running.values)
        }
        all.forEach { $0.resume() }
    }
}
