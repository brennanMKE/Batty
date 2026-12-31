// WindowOcclusionRemoteSubscriptionTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BattyGatewayCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

private nonisolated final class OcclusionChangeFlag: @unchecked Sendable {
    var fired = false
}

/// Window occlusion (`WindowRuntime.setWindowVisible`) reaching remote view
/// subscriptions: first against `FakeRemoteData`, then through the real
/// gateway to the Belfry-side pause.
@MainActor
struct WindowOcclusionRemoteSubscriptionTests {
    // MARK: - FakeRemoteData

    private struct Fixture {
        var window: WindowRuntime
        var background: SessionRuntime
        var metrics: SystemMetricsPaneContent
        var host: FakeRemoteSubscription
        var processes: FakeRemoteSubscription
        var git: FakeRemoteSubscription
        var hidden: FakeRemoteSubscription
        var backgroundHost: FakeRemoteSubscription
        /// `pausedValues.count` of each subscription after setup.
        var baseline: [ObjectIdentifier: Int]

        func pausedSinceBaseline(_ subscription: FakeRemoteSubscription) -> [Bool] {
            Array(subscription.pausedValues.dropFirst(baseline[ObjectIdentifier(subscription)] ?? 0))
        }
    }

    private func makeFixture() throws -> Fixture {
        let metricsData = FakeRemoteData()
        let gitData = FakeRemoteData()
        let hiddenData = FakeRemoteData()
        let backgroundData = FakeRemoteData()
        let server = RemoteDataFixtures.server
        var metrics: SystemMetricsPaneContent?
        let metricsPane = PaneRuntime(kind: .systemMetrics, contentFactory: { _ in
            let content = SystemMetricsPaneContent(server: server, data: metricsData)
            metrics = content
            return content
        })
        let gitPane = PaneRuntime(kind: .gitStatus, contentFactory: { _ in
            GitStatusPaneContent(directoryPath: "/srv/repo", server: server, data: gitData)
        })
        let hiddenPane = PaneRuntime(kind: .systemMetrics, contentFactory: { _ in
            SystemMetricsPaneContent(server: server, data: hiddenData)
        })
        let selected = SessionRuntime(tree: SplitTree(root: .split(
            id: UUID(), direction: .horizontal, ratio: SplitRatio(0.5),
            left: .leaf(metricsPane),
            right: .split(id: UUID(), direction: .vertical, ratio: SplitRatio(0.5), left: .leaf(gitPane), right: .leaf(hiddenPane))
        )))
        let backgroundPane = PaneRuntime(kind: .systemMetrics, isSessionSelected: false, contentFactory: { _ in
            SystemMetricsPaneContent(server: server, data: backgroundData)
        })
        let background = SessionRuntime(tree: SplitTree(root: .leaf(backgroundPane)))
        let window = WindowRuntime(sessions: [selected, background], bellFeed: BellFeedStore(), nameCache: SessionNameCache())
        window.hidePane(id: hiddenPane.id)
        let subscriptions = [
            try #require(metricsData.subscription(service: "host")),
            try #require(metricsData.subscription(service: "processes")),
            try #require(gitData.subscription(service: "git")),
            try #require(hiddenData.subscription(service: "host")),
            try #require(backgroundData.subscription(service: "host")),
        ]
        var baseline: [ObjectIdentifier: Int] = [:]
        for subscription in subscriptions {
            baseline[ObjectIdentifier(subscription)] = subscription.pausedValues.count
        }
        return Fixture(
            window: window, background: background, metrics: try #require(metrics),
            host: subscriptions[0], processes: subscriptions[1], git: subscriptions[2],
            hidden: subscriptions[3], backgroundHost: subscriptions[4], baseline: baseline
        )
    }

    @Test func occludingTheWindowPausesTheSelectedSessionsRemoteSubscriptions() throws {
        let fixture = try makeFixture()
        defer { fixture.window.tearDownAllPaneContent() }

        fixture.window.setWindowVisible(false)

        #expect(fixture.pausedSinceBaseline(fixture.host) == [true])
        #expect(fixture.pausedSinceBaseline(fixture.processes) == [true])
        #expect(fixture.pausedSinceBaseline(fixture.git) == [true])
    }

    @Test func unoccludingResumesThemOnceWithOneSnapshot() throws {
        let fixture = try makeFixture()
        defer { fixture.window.tearDownAllPaneContent() }
        fixture.window.setWindowVisible(false)
        fixture.window.setWindowVisible(false)
        let json = try RemoteDataFixtures.json(RemoteDataFixtures.macSnapshot)
        fixture.host.send(.snapshot(seq: 1, json: json))
        #expect(fixture.metrics.snapshot == .empty)

        fixture.window.setWindowVisible(true)
        fixture.window.setWindowVisible(true)

        #expect(fixture.pausedSinceBaseline(fixture.host) == [true, false])
        #expect(fixture.pausedSinceBaseline(fixture.processes) == [true, false])
        #expect(fixture.pausedSinceBaseline(fixture.git) == [true, false])
        var fresh = RemoteDataFixtures.macSnapshot
        fresh.sampledAt = Date(timeIntervalSince1970: 1_850_000_060)
        let changes = OcclusionChangeFlag()
        withObservationTracking {
            _ = fixture.metrics.snapshot
        } onChange: {
            changes.fired = true
        }
        fixture.host.send(.snapshot(seq: 2, json: try RemoteDataFixtures.json(fresh)))
        #expect(changes.fired)
        #expect(fixture.metrics.snapshot == HostSnapshotMapping.snapshot(from: fresh))
    }

    @Test func occlusionLeavesHiddenAndBackgroundRemotePanesPaused() throws {
        let fixture = try makeFixture()
        defer { fixture.window.tearDownAllPaneContent() }

        fixture.window.setWindowVisible(false)
        fixture.window.setWindowVisible(true)

        #expect(!fixture.pausedSinceBaseline(fixture.hidden).contains(false))
        #expect(!fixture.pausedSinceBaseline(fixture.backgroundHost).contains(false))
        #expect(fixture.hidden.pausedValues.last ?? true)
        #expect(fixture.backgroundHost.pausedValues.last ?? true)
    }

    @Test func selectingARemoteSessionWhileOccludedKeepsItPaused() throws {
        let fixture = try makeFixture()
        defer { fixture.window.tearDownAllPaneContent() }
        fixture.window.setWindowVisible(false)

        fixture.window.setSelectedSession(id: fixture.background.id)

        #expect(!fixture.pausedSinceBaseline(fixture.backgroundHost).contains(false))

        fixture.window.setWindowVisible(true)

        #expect(fixture.pausedSinceBaseline(fixture.backgroundHost).last == false)
    }

    @Test func pausingARemoteViewOnOcclusionWritesNoObservedState() throws {
        let fixture = try makeFixture()
        defer { fixture.window.tearDownAllPaneContent() }
        let changed = OcclusionChangeFlag()
        withObservationTracking {
            _ = fixture.metrics.snapshot
            _ = fixture.metrics.sortedProcesses
            _ = fixture.metrics.remoteStatus
            _ = fixture.metrics.remoteProcessList
        } onChange: {
            changed.fired = true
        }

        fixture.window.setWindowVisible(false)

        #expect(fixture.pausedSinceBaseline(fixture.host) == [true])
        #expect(!changed.fired)
    }

    // MARK: - Real gateway

    private static let server = RemoteServerRef(pin: RelayHarness.serverPin.hex, name: "mini")

    private func remoteMetricsWindow(_ data: GatewayRemoteData, panes: Int = 1) -> (WindowRuntime, [PaneRuntime], [SystemMetricsPaneContent]) {
        var contents: [SystemMetricsPaneContent] = []
        let runtimes = (0..<panes).map { _ in
            PaneRuntime(kind: .systemMetrics, contentFactory: { _ in
                let content = SystemMetricsPaneContent(server: Self.server, data: data)
                contents.append(content)
                return content
            })
        }
        let root: SplitTreeNode = runtimes.count == 1
            ? .leaf(runtimes[0])
            : .split(id: UUID(), direction: .horizontal, ratio: SplitRatio(0.5), left: .leaf(runtimes[0]), right: .leaf(runtimes[1]))
        let window = WindowRuntime(sessions: [SessionRuntime(tree: SplitTree(root: root))], bellFeed: BellFeedStore(), nameCache: SessionNameCache())
        return (window, runtimes, contents)
    }

    /// The two Belfry subscriptions a System Metrics Pane opens, by service.
    private func awaitMetricsOpens(_ harness: RelayHarness) async throws -> (FakeBelfryDataLink, [String: FakeBelfryDataSubscription]) {
        let link = try #require(await harness.fake.dataLinks.next())
        var byService: [String: FakeBelfryDataSubscription] = [:]
        for _ in 0..<2 {
            let belfry = try #require(await link.opens.next())
            byService[belfry.open.service] = belfry
        }
        #expect(Set(byService.keys) == ["host", "processes"])
        return (link, byService)
    }

    /// Belfry calls on a connection go out in order: once an unrelated open
    /// reaches Belfry and answers, every pause sent before it has arrived.
    private func barrier(_ harness: RelayHarness, _ link: FakeBelfryDataLink, source: String) async throws {
        let events = AsyncMailbox<GatewayDataEvent>()
        _ = harness.client.openData(target: RelayHarness.target, open: CounterDataService.open(source: source), paused: false) { events.put($0) }
        _ = try #require(await link.opens.next())
        #expect(await events.next() == .opened(DataOpened(service: "counter", version: 1), epoch: link.epoch))
    }

    @Test func aSubscriptionSharedByAVisibleAndAnOccludedWindowStaysLive() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let data = GatewayRemoteData(client: harness.client, isEnabled: { true })
        let (windowA, _, _) = remoteMetricsWindow(data)
        let (link, belfry) = try await awaitMetricsOpens(harness)
        let (windowB, _, _) = remoteMetricsWindow(data)

        windowA.setWindowVisible(false)
        try await barrier(harness, link, source: "b")

        #expect(belfry["host"]?.pauseCount == 0)
        #expect(belfry["processes"]?.pauseCount == 0)
        #expect(link.openedCount == 3)
        windowA.tearDownAllPaneContent()
        windowB.tearDownAllPaneContent()
        harness.client.stop()
    }

    @Test func aSubscriptionSharedAcrossTwoWindowsPausesBelfryOnlyWhenBothAreOccluded() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let data = GatewayRemoteData(client: harness.client, isEnabled: { true })
        let (windowA, _, contentsA) = remoteMetricsWindow(data)
        let (link, belfry) = try await awaitMetricsOpens(harness)
        let (windowB, _, _) = remoteMetricsWindow(data)
        windowA.setWindowVisible(false)
        try await barrier(harness, link, source: "b")
        #expect(belfry["host"]?.pauseCount == 0)

        windowB.setWindowVisible(false)

        #expect(await belfry["host"]?.pauses.next() == 1)
        #expect(await belfry["processes"]?.pauses.next() == 1)

        windowA.setWindowVisible(true)

        #expect(await belfry["host"]?.resumes.next() == 1)
        #expect(await belfry["processes"]?.resumes.next() == 1)
        let content = try #require(contentsA.first)
        let json = try RemoteDataFixtures.json(RemoteDataFixtures.macSnapshot)
        let changed = AsyncMailbox<Bool>()
        withObservationTracking {
            _ = content.snapshot
        } onChange: {
            changed.put(true)
        }
        belfry["host"]?.snapshot(seq: 1, data: json)
        #expect(await changed.next() == true)
        #expect(content.snapshot == HostSnapshotMapping.snapshot(from: RemoteDataFixtures.macSnapshot))
        windowA.tearDownAllPaneContent()
        windowB.tearDownAllPaneContent()
        harness.client.stop()
    }

    @Test func aSubscriptionSharedByAVisibleAndAHiddenPaneStaysLive() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let data = GatewayRemoteData(client: harness.client, isEnabled: { true })
        let (window, panes, _) = remoteMetricsWindow(data, panes: 2)
        let (link, belfry) = try await awaitMetricsOpens(harness)

        window.hidePane(id: panes[1].id)
        try await barrier(harness, link, source: "b")

        #expect(belfry["host"]?.pauseCount == 0)
        #expect(belfry["processes"]?.pauseCount == 0)

        window.setWindowVisible(false)

        #expect(await belfry["host"]?.pauses.next() == 1)
        #expect(await belfry["processes"]?.pauses.next() == 1)
        window.tearDownAllPaneContent()
        harness.client.stop()
    }
}
