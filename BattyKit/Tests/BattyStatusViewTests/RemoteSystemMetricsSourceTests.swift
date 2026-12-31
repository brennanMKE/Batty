// RemoteSystemMetricsSourceTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import Testing

@MainActor
struct RemoteSystemMetricsSourceTests {
    private final class Recorder {
        var snapshots: [SystemMetricsSnapshot] = []
        var statuses: [RemoteViewStatus] = []
        var listStatuses: [RemoteProcessListStatus] = []
    }

    private let server = RemoteDataFixtures.server

    private func start(_ data: FakeRemoteData, paused: Bool = false, now: @escaping () -> Date = Date.init,
                       capabilities: [String]? = nil)
        -> (RemoteSystemMetricsSource, Recorder) {
        let recorder = Recorder()
        let source = RemoteSystemMetricsSource(server: server, data: data, now: now, capabilities: { _ in capabilities })
        source.onStatus = { recorder.statuses.append($0) }
        source.onProcessList = { recorder.listStatuses.append($0) }
        source.start(interval: .seconds(1), paused: paused) { recorder.snapshots.append($0) }
        return (source, recorder)
    }

    private func subscription(_ data: FakeRemoteData) throws -> FakeRemoteSubscription {
        try #require(data.subscription(service: "host"))
    }

    private func processes(_ data: FakeRemoteData) throws -> FakeRemoteSubscription {
        try #require(data.subscription(service: "processes"))
    }

    private func sendList(_ data: FakeRemoteData, seq: UInt64 = 1,
                          _ list: ProcessListSnapshot = RemoteDataFixtures.macProcessList) throws {
        try processes(data).send(.snapshot(seq: seq, json: try RemoteDataFixtures.json(list)))
    }

    private func sendSnapshot(_ data: FakeRemoteData, seq: UInt64 = 1,
                              _ snapshot: HostSnapshot = RemoteDataFixtures.macSnapshot) throws {
        try subscription(data).send(.snapshot(seq: seq, json: try RemoteDataFixtures.json(snapshot)))
    }

    @Test func aSignInBringsBothPartsBack() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data)
        defer { source.stop() }
        let needed = RemoteDataFixtures.error(.signInRequired)
        try subscription(data).send(.needsUser(needed))
        try processes(data).send(.needsUser(needed))
        #expect(recorder.statuses.last == .stopped(needed))
        #expect(data.subscriptions.map(\.cancelCount) == [0, 0])
        try subscription(data).send(.opened(DataOpened(service: "host", version: 1)))
        try processes(data).send(.opened(DataOpened(service: "processes", version: 1)))
        try sendSnapshot(data)
        try sendList(data)
        #expect(recorder.statuses.last == .live)
        #expect(recorder.listStatuses.last == .listed)
        #expect(recorder.snapshots.last?.processes.isEmpty == false)
        #expect(data.subscribes.count == 2)
    }

    @Test func startSubscribesToHostMetricsWithTheIntervalInParams() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data)
        defer { source.stop() }
        let subscribe = try #require(data.subscribes.first)
        #expect(data.subscribes(service: "host").count == 1)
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
        #expect(data.subscribes.map(\.paused) == [true, true])
    }

    @Test func twoSourcesForOneServerOpenIdenticalSubscriptions() {
        let data = FakeRemoteData()
        let (first, _) = start(data)
        let (second, _) = start(data)
        defer { first.stop(); second.stop() }
        #expect(data.subscribes.count == 4)
        let host = data.subscribes(service: "host")
        let processes = data.subscribes(service: "processes")
        #expect(host.count == 2 && host[0] == host[1])
        #expect(processes.count == 2 && processes[0] == processes[1])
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
        #expect(data.subscribes(service: "host").count == 1)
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
        #expect(data.subscribes(service: "host").count == 1)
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

    @Test func startSubscribesToTheProcessListWithTheIntervalInParams() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data)
        defer { source.stop() }
        #expect(data.subscribes.map(\.open.service) == ["host", "processes"])
        let open = try #require(data.subscribes(service: "processes").first).open
        #expect(open.version == ProcessesService.version)
        #expect(open.topic == ProcessesService.listTopic)
        #expect(try open.params?.decode(ProcessListParams.self) == ProcessListParams(interval: 1))
        #expect(recorder.listStatuses == [.waiting])
    }

    @Test func processListOpenClampsTheInterval() throws {
        let fast = RemoteSystemMetricsSource.processListOpen(interval: .milliseconds(200))
        let slow = RemoteSystemMetricsSource.processListOpen(interval: .seconds(120))
        #expect(try fast.params?.decode(ProcessListParams.self) == ProcessListParams(interval: 1))
        #expect(try slow.params?.decode(ProcessListParams.self) == ProcessListParams(interval: 60))
    }

    @Test func closedGateSubscribesNeitherService() {
        let data = FakeRemoteData(gateOpen: false)
        let (source, recorder) = start(data)
        defer { source.stop() }
        #expect(data.subscribes.isEmpty)
        #expect(recorder.statuses == [.gateOff])
        #expect(recorder.listStatuses.isEmpty)
    }

    @Test func processListArrivingBeforeHostIsHeldUntilTheFirstHostSnapshot() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data)
        defer { source.stop() }
        try sendList(data)
        #expect(recorder.snapshots.isEmpty)
        try sendSnapshot(data)
        #expect(recorder.snapshots.count == 1)
        #expect(recorder.snapshots.first?.processes.map(\.pid) == [10, 20, 5])
    }

    @Test func hostThenProcessListDeliversAMergedSnapshot() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data)
        defer { source.stop() }
        try sendSnapshot(data)
        try sendList(data)
        #expect(recorder.snapshots.count == 2)
        let merged = try #require(recorder.snapshots.last)
        #expect(merged.sampledAt == RemoteDataFixtures.macSnapshot.sampledAt)
        #expect(merged.cpu.aggregatePercent == 25)
        #expect(merged.processes == ProcessListMapping.list(from: RemoteDataFixtures.macProcessList).rows)
        #expect(merged.processTotalCount == 3)
        #expect(recorder.listStatuses == [.waiting, .listed])
    }

    @Test func newHostSnapshotKeepsTheLatestProcessList() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data)
        defer { source.stop() }
        try sendSnapshot(data, seq: 1)
        try sendList(data)
        var next = RemoteDataFixtures.macSnapshot
        next.cpu = .init(coreCount: 4, aggregatePercent: 80, perCorePercent: [80, 80, 80, 80])
        try sendSnapshot(data, seq: 2, next)
        #expect(recorder.snapshots.last?.cpu.aggregatePercent == 80)
        #expect(recorder.snapshots.last?.processes.count == 3)
    }

    @Test func newProcessListKeepsTheLatestHostFigures() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data)
        defer { source.stop() }
        try sendSnapshot(data)
        try sendList(data, seq: 1)
        try sendList(data, seq: 2, RemoteDataFixtures.linuxProcessList)
        #expect(recorder.snapshots.last?.cpu.aggregatePercent == 25)
        #expect(recorder.snapshots.last?.processes.map(\.pid) == [300, 12, 77])
    }

    /// After a drop the host can be live again while the list still waits for the server.
    @Test(arguments: [false, true])
    func aWaitingListDropsItsOldRowsOnceTheHostIsLive(hostOpensFirst: Bool) throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data)
        defer { source.stop() }
        let opened = RemoteDataEvent.opened(DataOpened(service: "host", version: 1))
        let lost = RemoteDataEvent.interrupted(RemoteDataFixtures.error(.connectionFailed), attempt: 1, retrying: true)
        let waiting = RemoteDataEvent.interrupted(RemoteDataFixtures.error(.rateLimited, category: .limitReached), attempt: 1, retrying: true)
        try subscription(data).send(opened)
        try sendSnapshot(data)
        try sendList(data)
        try subscription(data).send(lost)
        try processes(data).send(lost)
        #expect(recorder.listStatuses.last == .listed)
        if hostOpensFirst {
            try subscription(data).send(opened)
            #expect(recorder.listStatuses.last == .listed)
            try processes(data).send(waiting)
        } else {
            try processes(data).send(waiting)
            #expect(recorder.listStatuses.last == .listed)
            try subscription(data).send(opened)
        }
        #expect(recorder.listStatuses.last == .waiting)
        #expect(recorder.statuses.last == .live)
        try sendSnapshot(data)
        #expect(recorder.snapshots.last?.processes.isEmpty == true)
        try processes(data).send(.opened(DataOpened(service: "processes", version: 1)))
        try sendList(data)
        #expect(recorder.listStatuses.last == .listed)
        #expect(recorder.snapshots.last?.processes.isEmpty == false)
    }

    @Test func processListMergeKeepsSwapAndUptime() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data)
        defer { source.stop() }
        var host = RemoteDataFixtures.macSnapshot
        host.swap = .init(totalBytes: 4_000, usedBytes: 1_000)
        host.uptimeSeconds = 3_725
        try sendSnapshot(data, host)
        try sendList(data)
        let merged = try #require(recorder.snapshots.last)
        #expect(merged.processes.count == 3)
        #expect(merged.swap == SwapReading(usedBytes: 1_000, totalBytes: 4_000))
        #expect(merged.uptimeSeconds == 3_725)
    }

    private static var sensorHost: HostSnapshot {
        var host = RemoteDataFixtures.macSnapshot
        host.thermal = .init(state: .nominal, cpuTemperatureCelsius: 58.3, fanCount: 1, fanRPM: 1_650)
        return host
    }

    private func openHost(_ data: FakeRemoteData, groups: [String]?) throws {
        try subscription(data).send(.opened(DataOpened(service: "host", version: HostService.version, groups: groups)))
    }

    @Test func openedGroupsDecideTheSensorTiles() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data)
        defer { source.stop() }
        try openHost(data, groups: [HostService.Group.swap, HostService.Group.thermalSensors])
        try sendSnapshot(data, Self.sensorHost)
        let delivered = try #require(recorder.snapshots.last)
        #expect(delivered.showsThermalSensors)
        #expect(delivered.smc.cpuTemperatureCelsius == 58.3)
        #expect(delivered.smc.fanCount == 1)
        #expect(delivered.smc.fanRPM == 1_650)
    }

    @Test func sensorValuesWithoutTheGroupOrCapabilityStayHidden() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data, capabilities: [ServerCapability.logsShowUntil])
        defer { source.stop() }
        try openHost(data, groups: [HostService.Group.swap])
        try sendSnapshot(data, Self.sensorHost)
        let delivered = try #require(recorder.snapshots.last)
        #expect(!delivered.showsThermalSensors)
        #expect(delivered.smc == .unavailable)
    }

    @Test func theCapabilityAloneShowsTheSensorTiles() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data, capabilities: [ServerCapability.logsShowUntil, ServerCapability.hostThermalSensors])
        defer { source.stop() }
        try openHost(data, groups: nil)
        try sendSnapshot(data, Self.sensorHost)
        let delivered = try #require(recorder.snapshots.last)
        #expect(delivered.showsThermalSensors)
        #expect(delivered.smc.cpuTemperatureCelsius == 58.3)
    }

    @Test func reopenedWithoutTheSensorsGroupHidesTheTiles() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data)
        defer { source.stop() }
        try openHost(data, groups: [HostService.Group.thermalSensors])
        try sendSnapshot(data, seq: 1, Self.sensorHost)
        #expect(recorder.snapshots.last?.showsThermalSensors == true)
        try openHost(data, groups: [HostService.Group.swap])
        try sendSnapshot(data, seq: 1, Self.sensorHost)
        let delivered = try #require(recorder.snapshots.last)
        #expect(!delivered.showsThermalSensors)
        #expect(delivered.smc == .unavailable)
    }

    @Test func processListMergeKeepsShowsThermalSensors() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data)
        defer { source.stop() }
        try openHost(data, groups: [HostService.Group.thermalSensors])
        try sendSnapshot(data, Self.sensorHost)
        try sendList(data)
        let merged = try #require(recorder.snapshots.last)
        #expect(merged.processes.count == 3)
        #expect(merged.showsThermalSensors)
        #expect(merged.smc.cpuTemperatureCelsius == 58.3)
    }

    @Test func aRepeatedProcessSeqIsDeliveredOnce() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data)
        defer { source.stop() }
        try sendSnapshot(data)
        try sendList(data, seq: 3)
        try sendList(data, seq: 3)
        #expect(recorder.snapshots.count == 2)
    }

    @Test func processSeqIsTrackedApartFromHostSeq() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data)
        defer { source.stop() }
        try sendSnapshot(data, seq: 5)
        try sendList(data, seq: 1)
        #expect(recorder.snapshots.count == 2)
        #expect(recorder.snapshots.last?.processes.count == 3)
    }

    @Test func undecodableProcessListKeepsTheLastList() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data)
        defer { source.stop() }
        try sendSnapshot(data)
        try sendList(data, seq: 1)
        try processes(data).send(.snapshot(seq: 2, json: Data("{\"nope\":true}".utf8)))
        #expect(recorder.snapshots.count == 2)
        try sendSnapshot(data, seq: 2)
        #expect(recorder.snapshots.last?.processes.count == 3)
    }

    @Test func notPermittedHidesTheListAndHostStaysLive() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data)
        defer { source.stop() }
        try subscription(data).send(.opened(DataOpened(service: "host", version: 1)))
        try sendSnapshot(data, seq: 1)
        try sendList(data)
        try processes(data).send(.ended(RemoteDataFixtures.error(.notPermitted)))
        #expect(recorder.listStatuses.last == .notPermitted)
        #expect(recorder.snapshots.last?.processes == [])
        #expect(recorder.snapshots.last?.processTotalCount == nil)
        #expect(recorder.statuses.last == .live)
        var next = RemoteDataFixtures.macSnapshot
        next.cpu = .init(coreCount: 4, aggregatePercent: 70, perCorePercent: [70, 70, 70, 70])
        try sendSnapshot(data, seq: 2, next)
        #expect(recorder.snapshots.last?.cpu.aggregatePercent == 70)
        #expect(try subscription(data).cancelCount == 0)
        #expect(try subscription(data).pausedValues.isEmpty)
        #expect(data.subscribes.count == 2)
    }

    @Test func processListNotPermittedRecoversOnOpened() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data)
        defer { source.stop() }
        try subscription(data).send(.opened(DataOpened(service: "host", version: 1)))
        try sendSnapshot(data, seq: 1)
        try sendList(data, seq: 5)
        try processes(data).send(.notPermitted(RemoteDataFixtures.error(.notPermitted)))
        #expect(recorder.listStatuses.last == .notPermitted)
        #expect(recorder.snapshots.last?.processes == [])
        #expect(try processes(data).cancelCount == 0)
        try processes(data).send(.opened(DataOpened(service: "processes", version: ProcessesService.version)))
        try sendList(data, seq: 1)
        #expect(recorder.listStatuses.last == .listed)
        #expect(recorder.snapshots.last?.processes.isEmpty == false)
        #expect(data.subscribes.count == 2)
    }

    @Test func hostNotPermittedStopsThenGoesLiveOnOpened() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data)
        defer { source.stop() }
        let error = RemoteDataFixtures.error(.notPermitted)
        try subscription(data).send(.notPermitted(error))
        #expect(recorder.statuses.last == .stopped(error))
        #expect(try subscription(data).cancelCount == 0)
        #expect(try processes(data).cancelCount == 0)
        try subscription(data).send(.opened(DataOpened(service: "host", version: 1)))
        #expect(recorder.statuses.last == .live)
        try sendSnapshot(data, seq: 1)
        #expect(recorder.snapshots.count == 1)
        #expect(data.subscribes.count == 2)
    }

    @Test func oldServerWithoutProcessesReportsUnsupported() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data)
        defer { source.stop() }
        try processes(data).send(.ended(RemoteDataFixtures.error(.unsupportedService)))
        #expect(recorder.listStatuses.last == .unsupported)
        try sendSnapshot(data)
        #expect(recorder.snapshots.count == 1)
        #expect(recorder.statuses.last == .live)
    }

    @Test func otherProcessListEndReportsUnavailable() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data)
        defer { source.stop() }
        let error = RemoteDataFixtures.error(.serverError)
        try processes(data).send(.ended(error))
        #expect(recorder.listStatuses.last == .unavailable(error))
    }

    @Test func processInterruptionDoesNotChangeTheViewStatus() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data)
        defer { source.stop() }
        try sendSnapshot(data)
        try sendList(data)
        let statuses = recorder.statuses
        try processes(data).send(.interrupted(RemoteDataFixtures.error(.unreachable), attempt: 1, retrying: true))
        #expect(recorder.statuses == statuses)
        #expect(recorder.snapshots.last?.processes.count == 3)
        #expect(recorder.listStatuses.last == .listed)
    }

    @Test func setPausedPausesAndResumesBothSubscriptions() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data)
        defer { source.stop() }
        source.setPaused(true)
        source.setPaused(false)
        #expect(try subscription(data).pausedValues == [true, false])
        #expect(try processes(data).pausedValues == [true, false])
        try sendSnapshot(data, seq: 1)
        try sendList(data, seq: 1)
        #expect(recorder.snapshots.count == 2)
    }

    @Test func hostEndedAlsoCancelsTheProcessList() throws {
        let data = FakeRemoteData()
        let (source, _) = start(data)
        defer { source.stop() }
        try subscription(data).send(.ended(RemoteDataFixtures.error(.notPaired)))
        #expect(try processes(data).cancelCount == 1)
    }

    @Test func stopCancelsBothAndDeliversNothingAfter() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data)
        let host = try subscription(data)
        let list = try processes(data)
        source.stop()
        #expect(host.cancelCount == 1)
        #expect(list.cancelCount == 1)
        source.handle(.snapshot(seq: 1, json: try RemoteDataFixtures.json(RemoteDataFixtures.macSnapshot)))
        source.handleProcesses(.snapshot(seq: 1, json: try RemoteDataFixtures.json(RemoteDataFixtures.macProcessList)))
        source.handleProcesses(.ended(RemoteDataFixtures.error(.notPermitted)))
        #expect(recorder.snapshots.isEmpty)
        #expect(recorder.statuses == [.connecting])
        #expect(recorder.listStatuses == [.waiting])
    }
}

nonisolated struct ProcessListMappingTests {
    @Test func macRowMapsEveryField() {
        let row = ProcessListMapping.row(from: RemoteDataFixtures.macProcessList.processes[0])
        #expect(row == ProcessRow(pid: 10, name: "Xcode", path: "/Applications/Xcode.app/Contents/MacOS/Xcode",
                                  cpuPercent: 12.5, physFootprintBytes: 2_000))
    }

    @Test func absentFieldsStayNil() {
        let rows = ProcessListMapping.list(from: RemoteDataFixtures.macProcessList).rows
        #expect(rows[1].cpuPercent == nil)
        #expect(rows[1].physFootprintBytes == 500)
        #expect(rows[2].path == nil && rows[2].cpuPercent == nil && rows[2].physFootprintBytes == nil)
    }

    @Test func linuxRowsWithoutCPUOrMemoryMap() {
        let rows = ProcessListMapping.list(from: RemoteDataFixtures.linuxProcessList).rows
        #expect(rows.count == 3)
        #expect(rows.allSatisfy { $0.cpuPercent == nil && $0.physFootprintBytes == nil })
        #expect(rows[0].path == "/proc/300/exe")
    }

    @Test func totalCountIsNeverBelowTheRowsReceived() {
        #expect(ProcessListMapping.list(from: RemoteDataFixtures.cappedProcessList(shown: 10, total: 3)).totalCount == 10)
        #expect(ProcessListMapping.list(from: RemoteDataFixtures.cappedProcessList(shown: 10, total: 50)).totalCount == 50)
    }

    @Test func rowsKeepServerOrder() {
        #expect(ProcessListMapping.list(from: RemoteDataFixtures.linuxProcessList).rows.map(\.pid) == [300, 12, 77])
    }
}

nonisolated struct HostSnapshotMappingTests {
    private static let sampledAt = Date(timeIntervalSince1970: 1_850_000_000)

    private func snapshot(cpu: HostSnapshot.CPU = .init(coreCount: 2, aggregatePercent: 50, perCorePercent: [40, 60]),
                          memory: HostSnapshot.Memory, pressure: HostMemoryPressure? = .normal,
                          thermal: HostSnapshot.Thermal? = .init(state: .nominal),
                          swap: HostSnapshot.Swap? = nil, uptimeSeconds: Int = 10) -> HostSnapshot {
        HostSnapshot(cpu: cpu, memory: memory, swap: swap, pressure: pressure, load: .init(one: 1, five: 2, fifteen: 3),
                     thermal: thermal, uptimeSeconds: uptimeSeconds, sampledAt: Self.sampledAt)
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
        #expect(mapped.uptimeSeconds == 3_600)

        var withSwap = RemoteDataFixtures.macSnapshot
        withSwap.swap = .init(totalBytes: 2_048, usedBytes: 512)
        #expect(HostSnapshotMapping.snapshot(from: withSwap).swap == SwapReading(usedBytes: 512, totalBytes: 2_048))
    }

    @Test func absentSwapStaysNil() {
        let mapped = HostSnapshotMapping.snapshot(from: snapshot(memory: .init(totalBytes: 10, usedBytes: 5)))
        #expect(mapped.swap == nil)
        #expect(mapped.visibleSwap == nil)
    }

    @Test func uptimeMaps() {
        let mapped = HostSnapshotMapping.snapshot(from: snapshot(memory: .init(totalBytes: 10, usedBytes: 5), uptimeSeconds: 90_061))
        #expect(mapped.uptimeSeconds == 90_061)
        let negative = HostSnapshotMapping.snapshot(from: snapshot(memory: .init(totalBytes: 10, usedBytes: 5), uptimeSeconds: -1))
        #expect(negative.uptimeSeconds == nil)
    }

    @Test func linuxAvailableMapsIntoItsOwnField() {
        let mapped = HostSnapshotMapping.snapshot(from: snapshot(memory: .init(totalBytes: 100, usedBytes: 40, availableBytes: 55)))
        #expect(mapped.memory.availableBytes == 55)
        #expect(mapped.memory.freeBytes == 55)

        let withFree = HostSnapshotMapping.snapshot(from: snapshot(memory: .init(totalBytes: 100, usedBytes: 40, availableBytes: 55,
                                                                                  freeBytes: 20)))
        #expect(withFree.memory.availableBytes == 55)
        #expect(withFree.memory.freeBytes == 20)
    }

    @Test func macServerHasNoAvailable() {
        #expect(HostSnapshotMapping.snapshot(from: RemoteDataFixtures.macSnapshot).memory.availableBytes == nil)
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
        #expect(!mapped.showsThermalSensors)
        #expect(mapped.processes.isEmpty)
    }

    private static let sensorThermal = HostSnapshot.Thermal(state: .fair, cpuTemperatureCelsius: 72.4, fanCount: 2, fanRPM: 2_400)

    @Test func offersThermalSensorsByGroupOrCapability() {
        #expect(HostSnapshotMapping.offersThermalSensors(groups: [HostService.Group.thermalSensors], capabilities: nil))
        #expect(HostSnapshotMapping.offersThermalSensors(groups: [], capabilities: [ServerCapability.hostThermalSensors]))
        #expect(!HostSnapshotMapping.offersThermalSensors(groups: [HostService.Group.thermal, HostService.Group.swap],
                                                          capabilities: [ServerCapability.logsShowUntil]))
        #expect(!HostSnapshotMapping.offersThermalSensors(groups: [], capabilities: nil))
    }

    @Test func sensorsGroupMapsTemperatureAndFansOntoTheSMCReading() {
        let mapped = HostSnapshotMapping.snapshot(from: snapshot(memory: .init(totalBytes: 10, usedBytes: 5), thermal: Self.sensorThermal),
                                                  showsThermalSensors: true)
        #expect(mapped.showsThermalSensors)
        #expect(mapped.smc == SMCThermalReading(cpuTemperatureCelsius: 72.4, cpuTemperatureKey: nil, fanCount: 2, fanRPM: 2_400,
                                                fanKey: nil))
        #expect(mapped.thermalState == .fair)
    }

    @Test func withoutTheSensorsGroupTheTilesAreHidden() {
        let mapped = HostSnapshotMapping.snapshot(from: snapshot(memory: .init(totalBytes: 10, usedBytes: 5), thermal: Self.sensorThermal))
        #expect(!mapped.showsThermalSensors)
        #expect(mapped.smc == .unavailable)
    }

    @Test func sensorsGroupWithAbsentValuesShowsTilesWithNoValues() {
        let mapped = HostSnapshotMapping.snapshot(from: snapshot(memory: .init(totalBytes: 10, usedBytes: 5), thermal: nil),
                                                  showsThermalSensors: true)
        #expect(mapped.showsThermalSensors)
        #expect(mapped.smc == .unavailable)

        let fanless = HostSnapshotMapping.snapshot(
            from: snapshot(memory: .init(totalBytes: 10, usedBytes: 5), thermal: .init(cpuTemperatureCelsius: 48, fanCount: 0)),
            showsThermalSensors: true)
        #expect(fanless.smc.fanCount == 0)
        #expect(fanless.smc.fanRPM == nil)
    }

    @Test func thermalWithSensorsButNoStateHidesTheThermalChip() {
        let mapped = HostSnapshotMapping.snapshot(
            from: snapshot(memory: .init(totalBytes: 10, usedBytes: 5), thermal: .init(cpuTemperatureCelsius: 50)),
            showsThermalSensors: true)
        #expect(!mapped.hasThermalState)
        #expect(mapped.smc.cpuTemperatureCelsius == 50)
    }

    @Test func decodesAnOlderSnapshotWithoutSensors() throws {
        let older = snapshot(memory: .init(totalBytes: 10, usedBytes: 5), thermal: .init(state: .nominal))
        let json = try RemoteDataFixtures.json(older)
        let text = try #require(String(data: json, encoding: .utf8))
        #expect(!text.contains("cpuTemperatureCelsius") && !text.contains("fanCount"))
        let decoded = try BelfryJSON.decoder().decode(HostSnapshot.self, from: json)
        #expect(decoded.thermal?.cpuTemperatureCelsius == nil)
        let mapped = HostSnapshotMapping.snapshot(from: decoded,
                                                  showsThermalSensors: HostSnapshotMapping.offersThermalSensors(groups: [HostService.Group.thermal],
                                                                                                                capabilities: nil))
        #expect(!mapped.showsThermalSensors)
    }
}
