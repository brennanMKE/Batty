// RemoteSystemMetricsSourceTests.swift

@testable import BattyKit
import BelfryProtocol
import Foundation
import Testing

@MainActor
struct RemoteSystemMetricsSourceTests {
    private final class Recorder {
        var snapshots: [SystemMetricsSnapshot] = []
        var statuses: [RemoteViewStatus] = []
    }

    private let server = RemoteDataFixtures.server

    private func start(_ data: FakeRemoteData, paused: Bool = false, now: @escaping () -> Date = Date.init)
        -> (RemoteSystemMetricsSource, Recorder) {
        let recorder = Recorder()
        let source = RemoteSystemMetricsSource(server: server, data: data, now: now)
        source.onStatus = { recorder.statuses.append($0) }
        source.start(interval: .seconds(1), paused: paused) { recorder.snapshots.append($0) }
        return (source, recorder)
    }

    private func subscription(_ data: FakeRemoteData) throws -> FakeRemoteSubscription {
        try #require(data.subscriptions.last)
    }

    private func sendSnapshot(_ data: FakeRemoteData, seq: UInt64 = 1,
                              _ snapshot: HostSnapshot = RemoteDataFixtures.macSnapshot) throws {
        try subscription(data).send(.snapshot(seq: seq, json: try RemoteDataFixtures.json(snapshot)))
    }

    @Test func startSubscribesToHostMetricsWithTheIntervalInParams() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data)
        defer { source.stop() }
        let subscribe = try #require(data.subscribes.first)
        #expect(data.subscribes.count == 1)
        #expect(subscribe.server == server)
        #expect(subscribe.open.service == "host")
        #expect(subscribe.open.version == 1)
        #expect(subscribe.open.topic == "metrics")
        #expect(try subscribe.open.params?.decode(HostParams.self) == HostParams(interval: 1))
        #expect(!subscribe.paused)
        #expect(recorder.statuses == [.connecting])
    }

    @Test func startPausedSubscribesPaused() throws {
        let data = FakeRemoteData()
        let (source, _) = start(data, paused: true)
        defer { source.stop() }
        #expect(data.subscribes.map(\.paused) == [true])
    }

    @Test func twoSourcesForOneServerOpenIdenticalSubscriptions() {
        let data = FakeRemoteData()
        let (first, _) = start(data)
        let (second, _) = start(data)
        defer { first.stop(); second.stop() }
        #expect(data.subscribes.count == 2)
        #expect(data.subscribes[0] == data.subscribes[1])
    }

    @Test func closedGateReportsGateOffAndSubscribesNothing() {
        let data = FakeRemoteData(gateOpen: false)
        let (source, recorder) = start(data)
        defer { source.stop() }
        #expect(data.subscribes.isEmpty)
        #expect(recorder.statuses == [.gateOff])
        #expect(recorder.snapshots.isEmpty)
    }

    @Test func snapshotIsDecodedMappedAndDelivered() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data)
        defer { source.stop() }
        try subscription(data).send(.opened(DataOpened(service: "host", version: 1)))
        try sendSnapshot(data)
        #expect(recorder.snapshots == [HostSnapshotMapping.snapshot(from: RemoteDataFixtures.macSnapshot)])
        #expect(recorder.snapshots.first?.cpu.aggregatePercent == 25)
        #expect(recorder.statuses == [.connecting, .live, .live])
    }

    @Test func undecodablePayloadIsDroppedAndKeepsTheLastSnapshot() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data)
        defer { source.stop() }
        try sendSnapshot(data, seq: 1)
        try subscription(data).send(.snapshot(seq: 2, json: Data("{\"nope\":true}".utf8)))
        #expect(recorder.snapshots.count == 1)
    }

    @Test func aRepeatedSeqIsDeliveredOnce() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data)
        defer { source.stop() }
        try sendSnapshot(data, seq: 4)
        try sendSnapshot(data, seq: 4)
        try sendSnapshot(data, seq: 5)
        #expect(recorder.snapshots.count == 2)
        try subscription(data).send(.opened(DataOpened(service: "host", version: 1)))
        try sendSnapshot(data, seq: 1)
        #expect(recorder.snapshots.count == 3)
    }

    @Test func setPausedPassesThroughOncePerChange() throws {
        let data = FakeRemoteData()
        let (source, _) = start(data)
        defer { source.stop() }
        source.setPaused(true)
        source.setPaused(false)
        #expect(try subscription(data).pausedValues == [true, false])
    }

    @Test func refreshReturnsWithoutDelivering() async throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data)
        defer { source.stop() }
        await source.refresh()
        #expect(recorder.snapshots.isEmpty)
        #expect(data.subscribes.count == 1)
    }

    @Test func interruptedKeepsTheLastSnapshotAndReportsItsTime() throws {
        let data = FakeRemoteData()
        let arrival = Date(timeIntervalSince1970: 1_900_000_000)
        let (source, recorder) = start(data, now: { arrival })
        defer { source.stop() }
        try sendSnapshot(data)
        let error = RemoteDataFixtures.error(.unreachable)
        try subscription(data).send(.interrupted(error, attempt: 1, retrying: true))
        #expect(recorder.statuses.last == .interrupted(error, lastUpdated: arrival))
        #expect(recorder.snapshots.count == 1)
    }

    @Test func interruptedBeforeAnySnapshotHasNoTime() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data)
        defer { source.stop() }
        let error = RemoteDataFixtures.error(.unreachable)
        try subscription(data).send(.interrupted(error, attempt: 0, retrying: true))
        #expect(recorder.statuses.last == .interrupted(error, lastUpdated: nil))
    }

    @Test func reopenedAfterInterruptionReportsLive() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data)
        defer { source.stop() }
        try subscription(data).send(.interrupted(RemoteDataFixtures.error(.unreachable), attempt: 1, retrying: true))
        try subscription(data).send(.opened(DataOpened(service: "host", version: 1)))
        #expect(recorder.statuses.last == .live)
    }

    @Test(arguments: [RemoteErrorKind.notPaired, .unsupportedService, .notPermitted])
    func endedIsFinal(kind: RemoteErrorKind) throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data)
        defer { source.stop() }
        let error = RemoteDataFixtures.error(kind)
        try subscription(data).send(.ended(error))
        #expect(recorder.statuses.last == .stopped(error))
        source.setPaused(true)
        source.setPaused(false)
        #expect(data.subscribes.count == 1)
        #expect(try subscription(data).pausedValues.isEmpty)
    }

    @Test func stopCancelsAndDeliversNothingAfter() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data)
        let subscription = try subscription(data)
        source.stop()
        source.stop()
        #expect(subscription.cancelCount == 1)
        subscription.send(.snapshot(seq: 1, json: try RemoteDataFixtures.json(RemoteDataFixtures.macSnapshot)))
        source.handle(.snapshot(seq: 2, json: try RemoteDataFixtures.json(RemoteDataFixtures.macSnapshot)))
        #expect(recorder.snapshots.isEmpty)
        #expect(recorder.statuses == [.connecting])
    }
}

nonisolated struct HostSnapshotMappingTests {
    private static let sampledAt = Date(timeIntervalSince1970: 1_850_000_000)

    private func snapshot(cpu: HostSnapshot.CPU = .init(coreCount: 2, aggregatePercent: 50, perCorePercent: [40, 60]),
                          memory: HostSnapshot.Memory, pressure: HostMemoryPressure? = .normal,
                          thermal: HostSnapshot.Thermal? = .init(state: .nominal)) -> HostSnapshot {
        HostSnapshot(cpu: cpu, memory: memory, pressure: pressure, load: .init(one: 1, five: 2, fifteen: 3),
                     thermal: thermal, uptimeSeconds: 10, sampledAt: Self.sampledAt)
    }

    @Test func macServerMapsEveryField() {
        let mapped = HostSnapshotMapping.snapshot(from: RemoteDataFixtures.macSnapshot)
        #expect(mapped.cpu == CPUReading(aggregatePercent: 25, perCorePercent: [10, 20, 30, 40], coreCount: 4))
        #expect(mapped.memory == MemoryReading(totalBytes: 16_000, usedBytes: 9_000, freeBytes: 7_000, activeBytes: 4_000,
                                               wiredBytes: 3_000, compressedBytes: 2_000, pressureLevel: .warn))
        #expect(mapped.memory.hasBreakdown)
        #expect(mapped.thermalState == .fair)
        #expect(mapped.hasThermalState)
        #expect(mapped.loadAverage == LoadAverage(oneMinute: 1.5, fiveMinute: 1.25, fifteenMinute: 1))
        #expect(mapped.sampledAt == RemoteDataFixtures.macSnapshot.sampledAt)
    }

    @Test func firstSnapshotWithoutCPUPercentagesStaysNil() {
        let mapped = HostSnapshotMapping.snapshot(from: snapshot(cpu: .init(coreCount: 8), memory: .init(totalBytes: 10, usedBytes: 5)))
        #expect(mapped.cpu.aggregatePercent == nil)
        #expect(mapped.cpu.perCorePercent == nil)
        #expect(mapped.cpu.coreCount == 8)
    }

    @Test func linuxServerHasNoBreakdownAndFreeFallsBackToAvailable() {
        let mapped = HostSnapshotMapping.snapshot(from: snapshot(memory: .init(totalBytes: 100, usedBytes: 40, availableBytes: 55,
                                                                                cachedBytes: 10, buffersBytes: 5)))
        #expect(!mapped.memory.hasBreakdown)
        #expect(mapped.memory.freeBytes == 55)
        #expect(mapped.memory.activeBytes == 0 && mapped.memory.wiredBytes == 0 && mapped.memory.compressedBytes == 0)
    }

    @Test func missingFreeAndAvailableUsesTotalMinusUsed() {
        #expect(HostSnapshotMapping.snapshot(from: snapshot(memory: .init(totalBytes: 100, usedBytes: 30))).memory.freeBytes == 70)
        #expect(HostSnapshotMapping.snapshot(from: snapshot(memory: .init(totalBytes: 10, usedBytes: 30))).memory.freeBytes == 0)
    }

    @Test(arguments: [HostSnapshot.Thermal?.none, .init(state: nil), .init(state: .other("toasty"))])
    func unknownOrAbsentThermalHidesTheThermalState(thermal: HostSnapshot.Thermal?) {
        let mapped = HostSnapshotMapping.snapshot(from: snapshot(memory: .init(totalBytes: 10, usedBytes: 5), thermal: thermal))
        #expect(!mapped.hasThermalState)
        #expect(mapped.thermalState == .nominal)
    }

    @Test(arguments: [HostMemoryPressure?.none, .other("severe")])
    func unknownOrAbsentPressureIsUnknown(pressure: HostMemoryPressure?) {
        let mapped = HostSnapshotMapping.snapshot(from: snapshot(memory: .init(totalBytes: 10, usedBytes: 5), pressure: pressure))
        #expect(mapped.memory.pressureLevel == .unknown)
    }

    @Test func smcIsUnavailableAndProcessesAreEmpty() {
        let mapped = HostSnapshotMapping.snapshot(from: RemoteDataFixtures.macSnapshot)
        #expect(mapped.smc == .unavailable)
        #expect(mapped.processes.isEmpty)
    }
}
