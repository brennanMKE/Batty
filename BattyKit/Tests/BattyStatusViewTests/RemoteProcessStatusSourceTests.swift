// RemoteProcessStatusSourceTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattySystemSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import Testing

@MainActor
struct RemoteProcessStatusSourceTests {
    private final class Recorder {
        var samples: [ProcessStatusSample] = []
        var statuses: [RemoteViewStatus] = []
        var last: ProcessStatusSample? { samples.last }
    }

    private let server = RemoteDataFixtures.server
    private let tabID = UUID()

    private func remoteModel(terminalID: String? = "term-1", server: RemoteServerRef? = nil) -> RemoteTabModel {
        let model = RemoteTabModel(server: server ?? self.server, clock: TestClock())
        if let terminalID {
            model.apply(RemoteTerminalSnapshot(terminalID: terminalID, connection: .live(.controller)))
        }
        return model
    }

    private func start(_ data: FakeRemoteData, target: ProcessStatusPaneContent.Target?, paused: Bool = false,
                       remoteTab: @escaping @MainActor (UUID) -> RemoteTabModel? = { _ in nil },
                       capabilities: [String]? = nil) -> (RemoteProcessStatusSource, Recorder) {
        let recorder = Recorder()
        let source = RemoteProcessStatusSource(server: server, remoteTab: remoteTab, data: data,
                                               capabilities: { _ in capabilities })
        source.onStatus = { recorder.statuses.append($0) }
        source.start(target: target, interval: .seconds(1), paused: paused) { recorder.samples.append($0) }
        return (source, recorder)
    }

    private func process(_ data: FakeRemoteData) throws -> FakeRemoteSubscription {
        let subscription = try #require(data.subscriptions.last { $0.open.topic == ProcessesService.processTopic })
        return subscription
    }

    private func params(_ data: FakeRemoteData) throws -> ProcessParams {
        try #require(try process(data).open.params?.decode(ProcessParams.self))
    }

    private func send(_ data: FakeRemoteData, seq: UInt64 = 1, _ snapshot: BelfryProtocol.ProcessSnapshot) throws {
        try process(data).send(.snapshot(seq: seq, json: try RemoteDataFixtures.json(encoding: snapshot)))
    }

    private func running(pid: Int32 = 42, name: String = "node", folder: String? = nil) -> BelfryProtocol.ProcessSnapshot {
        RemoteDataFixtures.processSnapshot(.running, pid: pid,
                                           process: RemoteDataFixtures.processDetail(pid: pid, name: name, workingDirectory: folder))
    }

    private func openedWithFolder(_ data: FakeRemoteData) throws {
        try process(data).send(.opened(DataOpened(service: "processes", version: 1,
                                                  groups: [ProcessesService.Group.workingDirectory])))
    }

    // MARK: Opens

    @Test func aSignInBringsTheProcessBack() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data, target: .followingName("node"))
        defer { source.stop() }
        let needed = RemoteDataFixtures.error(.signInRequired)
        try process(data).send(.needsUser(needed))
        #expect(recorder.statuses.last == .stopped(needed))
        try process(data).send(.opened(DataOpened(service: "processes", version: 1)))
        try send(data, running())
        #expect(recorder.statuses.last == .live)
        #expect(recorder.last?.snapshot?.pid == 42)
        #expect(data.subscriptions.count == 1)
    }

    @Test func pinnedOpensAPidTarget() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data, target: .pinned(42))
        defer { source.stop() }
        let open = try process(data).open
        #expect(open.service == "processes")
        #expect(open.version == 1)
        #expect(open.topic == "process")
        #expect(try params(data) == ProcessParams(target: .pid(42), interval: 1))
        #expect(data.subscribes.first?.server == server)
        #expect(data.subscribes.first?.paused == false)
        #expect(recorder.statuses == [.connecting])
        #expect(recorder.samples.isEmpty)
    }

    @Test func followingNameOpensANameTarget() throws {
        let data = FakeRemoteData()
        let (source, _) = start(data, target: .followingName("node"))
        defer { source.stop() }
        #expect(try params(data) == ProcessParams(target: .name("node"), interval: 1))
    }

    @Test func followingARemoteTabOpensItsTerminalTarget() throws {
        let data = FakeRemoteData()
        let model = remoteModel()
        let (source, _) = start(data, target: .followingTab(tabID), remoteTab: { _ in model })
        defer { source.stop() }
        #expect(try params(data) == ProcessParams(target: .terminal(id: "term-1"), interval: 1))
        #expect(source.followedTerminalID == "term-1")
    }

    @Test func twoSourcesForOneTargetOpenIdenticalSubscriptions() {
        let data = FakeRemoteData()
        let (first, _) = start(data, target: .pinned(42))
        let (second, _) = start(data, target: .pinned(42))
        defer { first.stop(); second.stop() }
        #expect(data.subscribes.count == 2)
        #expect(data.subscribes[0] == data.subscribes[1])
    }

    @Test func openClampsTheInterval() throws {
        let fast = RemoteProcessStatusSource.open(target: .pid(1), interval: .milliseconds(200))
        let slow = RemoteProcessStatusSource.open(target: .pid(1), interval: .seconds(120))
        #expect(try fast.params?.decode(ProcessParams.self).interval == 1)
        #expect(try slow.params?.decode(ProcessParams.self).interval == 60)
    }

    // MARK: Tab resolution

    @Test func followingALocalTabOrAnotherServersTabHasNoSelection() {
        let data = FakeRemoteData()
        let other = remoteModel(server: RemoteServerRef(pin: "ff00ff00", name: "gordon"))
        let (local, localRecorder) = start(data, target: .followingTab(tabID), remoteTab: { _ in nil })
        let (foreign, foreignRecorder) = start(data, target: .followingTab(tabID), remoteTab: { _ in other })
        defer { local.stop(); foreign.stop() }
        #expect(data.subscribes.isEmpty)
        #expect(localRecorder.last?.hasNoSelection == true)
        #expect(foreignRecorder.last?.hasNoSelection == true)
    }

    @Test func followingATabWithoutATerminalIDWaitsThenSubscribes() throws {
        let data = FakeRemoteData()
        let model = remoteModel(terminalID: nil)
        let (source, recorder) = start(data, target: .followingTab(tabID), remoteTab: { _ in model })
        defer { source.stop() }
        #expect(data.subscribes.isEmpty)
        #expect(recorder.last?.runState == .waiting)
        #expect(recorder.last?.hasNoSelection == false)
        #expect(recorder.statuses == [.connecting])
        model.apply(RemoteTerminalSnapshot(terminalID: "term-7", connection: .live(.controller)))
        #expect(try params(data).target == .terminal(id: "term-7"))
    }

    @Test func followingATabThatEndsBeforeItHasAnIDTombstones() {
        let data = FakeRemoteData()
        let model = remoteModel(terminalID: nil)
        let (source, recorder) = start(data, target: .followingTab(tabID), remoteTab: { _ in model })
        defer { source.stop() }
        model.apply(RemoteTerminalSnapshot(terminalID: nil, connection: .stopped(.gone)))
        #expect(data.subscribes.isEmpty)
        #expect(recorder.last?.runState == .exited)
        #expect(recorder.last?.hasNoSelection == false)
    }

    @Test(arguments: [false, true])
    func aProcessStatusFollowsTheTabAfterTryAgain(stoppedFirst: Bool) throws {
        let data = FakeRemoteData()
        let model = remoteModel(terminalID: nil)
        let limit = RemoteTerminalSnapshot(terminalID: nil, connection: .stopped(.createFailed(.belfry(.limit(.atCapacity)))))
        if stoppedFirst { model.apply(limit) }
        let (source, recorder) = start(data, target: .followingTab(tabID), remoteTab: { _ in model })
        defer { source.stop() }
        if !stoppedFirst { model.apply(limit) }
        #expect(recorder.last?.runState == .waiting)
        model.apply(RemoteTerminalSnapshot(terminalID: "term-7", connection: .connecting))
        #expect(try params(data).target == .terminal(id: "term-7"))
    }

    @Test func followingKeepsTheTerminalAfterTheTabIsGone() throws {
        let data = FakeRemoteData()
        final class Lookup { var model: RemoteTabModel? }
        let lookup = Lookup()
        lookup.model = remoteModel()
        let (source, recorder) = start(data, target: .followingTab(tabID), remoteTab: { _ in lookup.model })
        defer { source.stop() }
        lookup.model = nil
        try send(data, running())
        try send(data, seq: 2, running(pid: 43, name: "npm"))
        #expect(data.subscribes.count == 1)
        #expect(recorder.last?.snapshot?.pid == 43)
        #expect(recorder.last?.runState == .running)
    }

    @Test func foregroundChangesDeliverTheNewPid() throws {
        let data = FakeRemoteData()
        let model = remoteModel()
        let (source, recorder) = start(data, target: .followingTab(tabID), remoteTab: { _ in model })
        defer { source.stop() }
        try send(data, running(pid: 42, name: "zsh"))
        try send(data, seq: 2, running(pid: 50, name: "npm"))
        #expect(recorder.samples.compactMap { $0.snapshot?.pid } == [42, 50])
        #expect(recorder.last?.snapshot?.name == "npm")
    }

    // MARK: Run states

    @Test func exitedKeepsTheLastReading() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data, target: .followingName("node"))
        defer { source.stop() }
        try send(data, running())
        let seenAt = Date(timeIntervalSince1970: 1_850_000_050)
        try send(data, seq: 2, RemoteDataFixtures.processSnapshot(.exited, process: nil, lastSeenAt: seenAt))
        #expect(recorder.last?.runState == .exited)
        #expect(recorder.last?.snapshot?.name == "node")
        #expect(recorder.last?.lastSeenAt == seenAt)
    }

    @Test func exitedPinnedCancelsTheSubscription() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data, target: .pinned(42))
        defer { source.stop() }
        try send(data, running())
        try send(data, seq: 2, RemoteDataFixtures.processSnapshot(.exited, process: RemoteDataFixtures.processDetail()))
        #expect(recorder.last?.runState == .exited)
        #expect(try process(data).cancelCount == 1)
    }

    @Test func noForegroundWaitsAndKeepsTheSnapshot() throws {
        let data = FakeRemoteData()
        let model = remoteModel()
        let (source, recorder) = start(data, target: .followingTab(tabID), remoteTab: { _ in model })
        defer { source.stop() }
        try send(data, running())
        try send(data, seq: 2, RemoteDataFixtures.processSnapshot(.noForeground, pid: nil))
        try send(data, seq: 3, RemoteDataFixtures.processSnapshot(.noForeground, pid: nil,
                                                                  sampledAt: RemoteDataFixtures.processSampledAt.addingTimeInterval(5)))
        #expect(recorder.last?.runState == .waiting)
        #expect(recorder.last?.snapshot?.pid == 42)
        // The last reading's time, not the latest tick's.
        #expect(recorder.last?.lastSeenAt == RemoteDataFixtures.processSampledAt)
        #expect(source.followedPid == nil)
    }

    @Test func permissionDeniedShowsThePidOnly() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data, target: .pinned(1))
        defer { source.stop() }
        try send(data, RemoteDataFixtures.processSnapshot(.permissionDenied, pid: 1))
        let sample = try #require(recorder.last)
        #expect(sample.runState == .permissionDenied)
        #expect(sample.snapshot?.pid == 1)
        #expect(sample.snapshot?.name == "pid 1")
        #expect(sample.snapshot?.cpuPercent == nil)
        #expect(sample.snapshot?.physFootprintBytes == nil)
        #expect(sample.snapshot?.executablePath == nil)
    }

    @Test func unknownRunStateIsUnavailable() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data, target: .pinned(42))
        defer { source.stop() }
        try send(data, running())
        try send(data, seq: 2, RemoteDataFixtures.processSnapshot(ProcessRunState(rawValue: "zombie")))
        #expect(recorder.last?.runState == .unavailable)
        #expect(recorder.last?.snapshot?.pid == 42)
    }

    @Test func followedPidIsTheServersMatchForAName() throws {
        let data = FakeRemoteData()
        let (source, _) = start(data, target: .followingName("node"))
        defer { source.stop() }
        #expect(source.followedPid == nil)
        try send(data, running(pid: 77))
        #expect(source.followedPid == 77)
        #expect(source.pinnedIdentity == nil)
    }

    // MARK: Ends and status

    @Test func terminalTargetEndedTombstonesAsSourceTabGone() throws {
        let data = FakeRemoteData()
        let model = remoteModel()
        let (source, recorder) = start(data, target: .followingTab(tabID), remoteTab: { _ in model })
        defer { source.stop() }
        try send(data, running())
        try process(data).send(.ended(RemoteDataFixtures.error(.gone)))
        let sample = try #require(recorder.last)
        #expect(sample.runState == .exited)
        #expect(sample.hasNoSelection == false)
        #expect(sample.snapshot?.pid == 42)
        #expect(sample.lastSeenAt == RemoteDataFixtures.processSampledAt)
        #expect(recorder.statuses.last == .live)
    }

    @Test func goneForAPinnedTargetIsStopped() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data, target: .pinned(42))
        defer { source.stop() }
        let error = RemoteDataFixtures.error(.gone)
        try process(data).send(.ended(error))
        #expect(recorder.statuses.last == .stopped(error))
        #expect(recorder.samples.isEmpty)
    }

    // MARK: A pin restored after a relaunch (#0880)

    private static let pinnedStart = Date(timeIntervalSince1970: 1_849_000_000)

    private func startRestored(_ data: FakeRemoteData, _ pin: RemotePinnedProcess) -> (RemoteProcessStatusSource, Recorder) {
        let recorder = Recorder()
        let source = RemoteProcessStatusSource(server: server, remoteTab: { _ in nil }, restoredPin: pin, data: data)
        source.onStatus = { recorder.statuses.append($0) }
        source.start(target: .pinned(42), interval: .seconds(1), paused: false) { recorder.samples.append($0) }
        return (source, recorder)
    }

    private func running(name: String = "node", startedAt: Date) -> BelfryProtocol.ProcessSnapshot {
        var detail = RemoteDataFixtures.processDetail(pid: 42, name: name)
        detail.startedAt = startedAt
        return RemoteDataFixtures.processSnapshot(.running, pid: 42, process: detail)
    }

    private func expectGone(_ data: FakeRemoteData, _ recorder: Recorder) throws {
        let sample = try #require(recorder.last)
        #expect(sample.runState == .exited)
        #expect(sample.snapshot == nil)
        let subscription = try process(data)
        #expect(subscription.cancelCount == 1)
    }

    @Test func restoredPinOpensWithItsStartTime() throws {
        let data = FakeRemoteData()
        let (source, _) = startRestored(data, RemotePinnedProcess(name: "node", startedAt: Self.pinnedStart))
        defer { source.stop() }
        #expect(try params(data) == ProcessParams(target: .pid(42), interval: 1, startedAt: Self.pinnedStart))
    }

    @Test func startTimeIsSentOnlyWithAPidTarget() throws {
        for target in [ProcessTarget.terminal(id: "t1"), .name("node")] {
            let open = RemoteProcessStatusSource.open(target: target, interval: .seconds(1), startedAt: Self.pinnedStart)
            let params = try #require(try open.params?.decode(ProcessParams.self))
            #expect(params.startedAt == nil)
        }
    }

    @Test func restoredPinWhoseStartTimeMatchesKeepsFollowing() throws {
        let data = FakeRemoteData()
        // A record holding a sub-second part: matching is to the whole second.
        let (source, recorder) = startRestored(data, RemotePinnedProcess(name: "node", startedAt: Self.pinnedStart.addingTimeInterval(0.4)))
        defer { source.stop() }
        try send(data, running(startedAt: Self.pinnedStart))
        #expect(recorder.last?.runState == .running)
        #expect(recorder.last?.snapshot?.name == "node")
        let subscription = try process(data)
        #expect(subscription.cancelCount == 0)
        #expect(source.pinnedProcess == RemotePinnedProcess(name: "node", startedAt: Self.pinnedStart))
    }

    @Test func restoredPinWhosePidWasReusedShowsExited() throws {
        let data = FakeRemoteData()
        let (source, recorder) = startRestored(data, RemotePinnedProcess(name: "node", startedAt: Self.pinnedStart))
        defer { source.stop() }
        // A server that checks the start time answers exited at once.
        try send(data, RemoteDataFixtures.processSnapshot(.exited, pid: 42, process: nil))
        try expectGone(data, recorder)
    }

    @Test func olderServerRunningAnotherProcessAtThePidShowsExited() throws {
        let data = FakeRemoteData()
        let (source, recorder) = startRestored(data, RemotePinnedProcess(name: "node", startedAt: Self.pinnedStart))
        defer { source.stop() }
        // Same name, started later: only the start time tells them apart.
        try send(data, running(name: "node", startedAt: Self.pinnedStart.addingTimeInterval(60)))
        try expectGone(data, recorder)
        #expect(recorder.samples.allSatisfy { $0.snapshot == nil })
    }

    @Test func legacyRecordWithOnlyANameIsCheckedByName() throws {
        let matching = FakeRemoteData()
        let (kept, keptRecorder) = startRestored(matching, RemotePinnedProcess(name: "node", startedAt: nil))
        defer { kept.stop() }
        try send(matching, running(name: "node", startedAt: Self.pinnedStart))
        #expect(keptRecorder.last?.runState == .running)
        #expect(try params(matching).startedAt == nil)

        let reused = FakeRemoteData()
        let (replaced, replacedRecorder) = startRestored(reused, RemotePinnedProcess(name: "node", startedAt: nil))
        defer { replaced.stop() }
        try send(reused, running(name: "postgres", startedAt: Self.pinnedStart))
        try expectGone(reused, replacedRecorder)
    }

    @Test func restoredPinWhoseProcessIsGoneShowsExited() throws {
        let data = FakeRemoteData()
        let (source, recorder) = startRestored(data, RemotePinnedProcess(name: "node", startedAt: Self.pinnedStart))
        defer { source.stop() }
        try process(data).send(.ended(RemoteDataFixtures.error(.gone)))
        let sample = try #require(recorder.last)
        #expect(sample.runState == .exited)
        #expect(sample.snapshot == nil)
        #expect(recorder.statuses.last == .live)
    }

    @Test func pinnedProcessFollowsTheLatestReadingAndClearsOnRetarget() throws {
        let data = FakeRemoteData()
        let (source, _) = start(data, target: .pinned(42))
        defer { source.stop() }
        #expect(source.pinnedProcess == nil)
        try send(data, running(name: "vite", startedAt: Self.pinnedStart))
        #expect(source.pinnedProcess == RemotePinnedProcess(name: "vite", startedAt: Self.pinnedStart))
        source.retarget(.followingName("vite"), seedPid: nil)
        #expect(source.pinnedProcess == nil)
    }

    // MARK: Watch this instead (#0935)

    private static let child = ProcessInspector.ChildProcess(id: 42, name: "node", startSeconds: 1_849_000_000, startMicroseconds: 0)

    private func startPinningChild(_ data: FakeRemoteData) -> (RemoteProcessStatusSource, Recorder) {
        let (source, recorder) = start(data, target: .pinned(7))
        source.pin(child: Self.child)
        return (source, recorder)
    }

    @Test func pinChildOpensWithTheChildsStartTime() throws {
        let data = FakeRemoteData()
        let (source, _) = startPinningChild(data)
        defer { source.stop() }
        #expect(data.subscribes.count == 2)
        #expect(try params(data) == ProcessParams(target: .pid(42), interval: 1, startedAt: Self.pinnedStart))
    }

    @Test func pinChildWhosePidWasReusedShowsExited() throws {
        let data = FakeRemoteData()
        let (source, recorder) = startPinningChild(data)
        defer { source.stop() }
        try send(data, RemoteDataFixtures.processSnapshot(.exited, pid: 42, process: nil))
        try expectGone(data, recorder)
    }

    @Test func pinChildOnAnOlderServerRunningAnotherProcessShowsExited() throws {
        let data = FakeRemoteData()
        let (source, recorder) = startPinningChild(data)
        defer { source.stop() }
        try send(data, running(name: "node", startedAt: Self.pinnedStart.addingTimeInterval(60)))
        try expectGone(data, recorder)
        #expect(recorder.samples.allSatisfy { $0.snapshot == nil })
    }

    @Test func pinChildWhoseStartTimeMatchesKeepsFollowing() throws {
        let data = FakeRemoteData()
        let (source, recorder) = startPinningChild(data)
        defer { source.stop() }
        #expect(source.pinnedProcess == RemotePinnedProcess(name: "node", startedAt: Self.pinnedStart),
                "a layout saved before the first reading still carries the child's start time")
        try send(data, running(startedAt: Self.pinnedStart))
        #expect(recorder.last?.runState == .running)
        #expect(try process(data).cancelCount == 0)
        #expect(source.pinnedProcess == RemotePinnedProcess(name: "node", startedAt: Self.pinnedStart))
    }

    // MARK: A pid reused after a drop (#1228)

    private static let otherStart = pinnedStart.addingTimeInterval(900)
    private static let picked = ProcessInspector.RunningProcess(id: 42, name: "node", startSeconds: 1_849_000_000, startMicroseconds: 0)

    /// The connection drops and the gateway repeats the open.
    private func dropAndReopen(_ data: FakeRemoteData) throws {
        try process(data).send(.interrupted(RemoteDataFixtures.error(.connectionFailed), attempt: 1, retrying: true))
        try process(data).send(.opened(DataOpened(service: "processes", version: 1)))
    }

    private func expectExitedOverTheLastReading(_ data: FakeRemoteData, _ recorder: Recorder) throws {
        let sample = try #require(recorder.last)
        #expect(sample.runState == .exited)
        #expect(sample.snapshot?.name == "node")
        #expect(sample.snapshot?.cpuPercent == 12.5)
        #expect(sample.lastSeenAt == RemoteDataFixtures.processSampledAt)
        #expect(recorder.statuses.last == .live)
    }

    @Test func aPickedProcessIsNotReplacedByAnotherWithItsNumber() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data, target: .pinned(42))
        defer { source.stop() }
        try send(data, running(startedAt: Self.pinnedStart))
        try dropAndReopen(data)
        try send(data, running(name: "mdworker", startedAt: Self.otherStart))
        try expectExitedOverTheLastReading(data, recorder)
        #expect(recorder.samples.allSatisfy { $0.snapshot?.name != "mdworker" })
        #expect(try process(data).cancelCount == 1)
        #expect(source.pinnedProcess == RemotePinnedProcess(name: "node", startedAt: Self.pinnedStart))
    }

    @Test func anExitedReadingOfAnotherProcessIsNotShown() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data, target: .pinned(42))
        defer { source.stop() }
        try send(data, running(startedAt: Self.pinnedStart))
        try dropAndReopen(data)
        var other = running(name: "mdworker", startedAt: Self.otherStart)
        other.runState = .exited
        try send(data, other)
        try expectExitedOverTheLastReading(data, recorder)
    }

    @Test func aPickSendsItsStartTimeWithTheFirstOpen() throws {
        let data = FakeRemoteData()
        let content = ProcessStatusPaneContent(server: server, target: nil, tabLookup: { _ in nil }, data: data)
        content.setUp(visible: true)
        defer { content.tearDown() }
        content.pin(process: Self.picked)
        #expect(content.target == .pinned(42))
        #expect(try params(data) == ProcessParams(target: .pid(42), interval: 1, startedAt: Self.pinnedStart))
    }

    @Test func aPickWithoutAStartTimeOpensWithTheNumberAlone() throws {
        let data = FakeRemoteData()
        let (source, _) = start(data, target: nil)
        defer { source.stop() }
        source.pin(process: ProcessInspector.RunningProcess(id: 42, name: "node"))
        #expect(try params(data) == ProcessParams(target: .pid(42), interval: 1))
    }

    @Test func aPickThatEndedBeforeItsFirstReadingHasExited() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data, target: nil)
        defer { source.stop() }
        source.pin(process: Self.picked)
        try send(data, running(name: "mdworker", startedAt: Self.otherStart))
        try expectGone(data, recorder)
        #expect(source.pinnedProcess == RemotePinnedProcess(name: "node", startedAt: Self.pinnedStart),
                "a layout saved now must not pin whatever holds the number at the next launch")
    }

    @Test func aNumberThatIsFreeAfterADropHasExited() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data, target: .pinned(42))
        defer { source.stop() }
        try send(data, running(startedAt: Self.pinnedStart))
        try process(data).send(.interrupted(RemoteDataFixtures.error(.connectionFailed), attempt: 1, retrying: true))
        try process(data).send(.ended(RemoteDataFixtures.error(.gone)))
        try expectExitedOverTheLastReading(data, recorder)
    }

    @Test func aNumberThatIsAnotherUsersNowHasExited() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data, target: .pinned(42))
        defer { source.stop() }
        try send(data, running(startedAt: Self.pinnedStart))
        try dropAndReopen(data)
        try send(data, RemoteDataFixtures.processSnapshot(.permissionDenied, pid: 42))
        try expectExitedOverTheLastReading(data, recorder)
        #expect(try process(data).cancelCount == 1)
    }

    @Test func aHiddenPaneShowsTheExitWhenItIsShownAgain() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data, target: .pinned(42))
        defer { source.stop() }
        try send(data, running(startedAt: Self.pinnedStart))
        source.setPaused(true)
        try dropAndReopen(data)
        try send(data, running(name: "mdworker", startedAt: Self.otherStart))
        #expect(recorder.samples.count == 1)
        source.setPaused(false)
        try expectExitedOverTheLastReading(data, recorder)
        #expect(recorder.samples.count == 2)
    }

    @Test func stoppingToFollowByNameKeepsTheStartTime() throws {
        let data = FakeRemoteData()
        let content = ProcessStatusPaneContent(server: server, target: .followingName("node"), tabLookup: { _ in nil }, data: data)
        content.setUp(visible: true)
        defer { content.tearDown() }
        try send(data, running(startedAt: Self.pinnedStart))
        content.stopFollowingName()
        #expect(content.target == .pinned(42))
        #expect(try params(data) == ProcessParams(target: .pid(42), interval: 1, startedAt: Self.pinnedStart))
    }

    @Test func theSameProcessGoesOnAfterADrop() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data, target: .pinned(42))
        defer { source.stop() }
        try send(data, running(startedAt: Self.pinnedStart))
        try dropAndReopen(data)
        try send(data, running(startedAt: Self.pinnedStart.addingTimeInterval(0.4)))
        #expect(recorder.samples.map(\.runState) == [.running, .running])
        #expect(try process(data).cancelCount == 0)
    }

    @Test func aProcessThatChangesItsNameGoesOn() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data, target: nil)
        defer { source.stop() }
        source.pin(process: Self.picked)
        try send(data, running(name: "node-main", startedAt: Self.pinnedStart))
        try send(data, seq: 2, running(name: "server", startedAt: Self.pinnedStart))
        #expect(recorder.last?.runState == .running)
        #expect(recorder.last?.snapshot?.name == "server")
    }

    @Test func aProcessFollowedByNameMovesOn() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data, target: .followingName("node"))
        defer { source.stop() }
        try send(data, running(startedAt: Self.pinnedStart))
        try dropAndReopen(data)
        try send(data, running(startedAt: Self.otherStart))
        #expect(recorder.samples.map(\.runState) == [.running, .running])
        #expect(try process(data).cancelCount == 0)
    }

    @Test func aReadingWithoutAProcessDoesNotEndIt() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data, target: .pinned(42))
        defer { source.stop() }
        try send(data, running(startedAt: Self.pinnedStart))
        try send(data, seq: 2, RemoteDataFixtures.processSnapshot(.running, process: nil))
        #expect(recorder.last?.runState == .running)
        #expect(recorder.last?.snapshot?.name == "node")
        #expect(try process(data).cancelCount == 0)
    }

    @Test func aNewPickForgetsTheOldStartTime() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data, target: .pinned(42))
        defer { source.stop() }
        try send(data, running(startedAt: Self.pinnedStart))
        var next = Self.picked
        next.startSeconds += 900
        source.pin(process: next)
        #expect(try params(data).startedAt == Self.otherStart)
        try send(data, running(name: "vite", startedAt: Self.otherStart))
        #expect(recorder.last?.runState == .running)
        #expect(recorder.last?.snapshot?.name == "vite")
        source.retarget(.pinned(7), seedPid: nil)
        #expect(try params(data) == ProcessParams(target: .pid(7), interval: 1))
        try send(data, running(pid: 7, name: "zsh"))
        #expect(recorder.last?.snapshot?.name == "zsh")
    }

    // MARK: Followed terminal folder (#0935)

    private func terminalModel(folder: String?, foregroundPid: Int32?) -> RemoteTabModel {
        let model = RemoteTabModel(server: server, clock: TestClock())
        model.apply(RemoteTerminalSnapshot(terminalID: "term-1", connection: .live(.controller),
                                           metadata: TerminalMetadata(workingDirectory: folder, foregroundPid: foregroundPid)))
        return model
    }

    @Test func followedTerminalShowsItsWorkingDirectory() throws {
        let data = FakeRemoteData()
        let model = terminalModel(folder: "/srv/app", foregroundPid: 42)
        let (source, recorder) = start(data, target: .followingTab(tabID), remoteTab: { _ in model })
        defer { source.stop() }
        try send(data, running())
        #expect(recorder.last?.snapshot?.workingDirectory == "/srv/app")
        model.apply(RemoteTerminalSnapshot(terminalID: "term-1", connection: .live(.controller),
                                           metadata: TerminalMetadata(workingDirectory: "/srv/other", foregroundPid: 42)))
        try send(data, seq: 2, running())
        #expect(recorder.last?.snapshot?.workingDirectory == "/srv/other")
    }

    @Test func followedTerminalFolderIsDroppedForAnotherForegroundPid() throws {
        let data = FakeRemoteData()
        let model = terminalModel(folder: "/srv/app", foregroundPid: 50)
        let (source, recorder) = start(data, target: .followingTab(tabID), remoteTab: { _ in model })
        defer { source.stop() }
        try send(data, running())
        #expect(recorder.last?.snapshot?.pid == 42)
        #expect(recorder.last?.snapshot?.workingDirectory == nil)
    }

    @Test func olderServerShowsNoFolderForPinnedAndNameTargets() throws {
        let model = terminalModel(folder: "/srv/app", foregroundPid: 42)
        for target in [ProcessStatusPaneContent.Target.pinned(42), .followingName("node")] {
            let data = FakeRemoteData()
            let (source, recorder) = start(data, target: target, remoteTab: { _ in model })
            defer { source.stop() }
            try process(data).send(.opened(DataOpened(service: "processes", version: 1)))
            try send(data, running(folder: "/srv/unoffered"))
            #expect(recorder.last?.snapshot?.pid == 42)
            #expect(recorder.last?.snapshot?.workingDirectory == nil)
        }
    }

    @Test func snapshotMapsTheWorkingDirectory() {
        let detail = RemoteDataFixtures.processDetail(workingDirectory: "/private/var/app")
        #expect(ProcessSnapshotMapping.snapshot(from: detail).workingDirectory == "/private/var/app")
        #expect(ProcessSnapshotMapping.snapshot(from: RemoteDataFixtures.processDetail()).workingDirectory == nil)
    }

    @Test func workingDirectoryIsOfferedByGroupOrCapability() {
        #expect(ProcessSnapshotMapping.offersWorkingDirectory(groups: [ProcessesService.Group.workingDirectory], capabilities: nil))
        #expect(ProcessSnapshotMapping.offersWorkingDirectory(groups: [], capabilities: [ServerCapability.processesWorkingDirectory]))
        #expect(!ProcessSnapshotMapping.offersWorkingDirectory(groups: [], capabilities: nil))
        #expect(!ProcessSnapshotMapping.offersWorkingDirectory(groups: ["other"], capabilities: ["processes/1"]))
    }

    @Test func pinnedTargetShowsTheServersWorkingDirectory() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data, target: .pinned(42))
        defer { source.stop() }
        try openedWithFolder(data)
        try send(data, running(folder: "/srv/app"))
        #expect(recorder.last?.snapshot?.workingDirectory == "/srv/app")
        try send(data, seq: 2, running(folder: "/srv/app/sub"))
        #expect(recorder.last?.snapshot?.workingDirectory == "/srv/app/sub")
    }

    @Test func nameTargetShowsTheServersWorkingDirectoryFromItsCapability() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data, target: .followingName("node"),
                                       capabilities: [ServerCapability.processesWorkingDirectory])
        defer { source.stop() }
        try process(data).send(.opened(DataOpened(service: "processes", version: 1)))
        try send(data, running(folder: "/srv/app"))
        #expect(recorder.last?.snapshot?.workingDirectory == "/srv/app")
    }

    @Test func followedTerminalPrefersTheProcessDetailFolderWhenTheGroupIsOffered() throws {
        let data = FakeRemoteData()
        let model = terminalModel(folder: "/srv/metadata", foregroundPid: 42)
        let (source, recorder) = start(data, target: .followingTab(tabID), remoteTab: { _ in model })
        defer { source.stop() }
        try openedWithFolder(data)
        try send(data, running(folder: "/srv/detail"))
        #expect(recorder.last?.snapshot?.workingDirectory == "/srv/detail")
    }

    @Test func olderServerFallsBackToTerminalMetadataForAFollowedTerminal() throws {
        let data = FakeRemoteData()
        let model = terminalModel(folder: "/srv/metadata", foregroundPid: 42)
        let (source, recorder) = start(data, target: .followingTab(tabID), remoteTab: { _ in model })
        defer { source.stop() }
        try process(data).send(.opened(DataOpened(service: "processes", version: 1)))
        try send(data, running())
        #expect(recorder.last?.snapshot?.workingDirectory == "/srv/metadata")
    }

    @Test func offeredGroupWithAnAbsentFolderShowsNoFolder() throws {
        let data = FakeRemoteData()
        let model = terminalModel(folder: "/srv/metadata", foregroundPid: 42)
        let (source, recorder) = start(data, target: .followingTab(tabID), remoteTab: { _ in model })
        defer { source.stop() }
        try openedWithFolder(data)
        try send(data, running())
        #expect(recorder.last?.snapshot?.pid == 42)
        #expect(recorder.last?.snapshot?.workingDirectory == nil)
    }

    @Test func folderGroupIsReadFromEachOpened() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data, target: .pinned(42))
        defer { source.stop() }
        try openedWithFolder(data)
        try send(data, running(folder: "/srv/app"))
        #expect(recorder.last?.snapshot?.workingDirectory == "/srv/app")
        try process(data).send(.opened(DataOpened(service: "processes", version: 1)))
        try send(data, seq: 1, running(folder: "/srv/app"))
        #expect(recorder.last?.snapshot?.workingDirectory == nil)
    }

    @Test func observerRefusalIsStoppedNotPermitted() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data, target: .followingName("node"))
        defer { source.stop() }
        let error = RemoteDataFixtures.error(.notPermitted)
        try process(data).send(.ended(error))
        #expect(recorder.statuses.last == .stopped(error))
    }

    @Test func notPermittedStopsThenGoesLiveOnOpened() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data, target: .pinned(42))
        defer { source.stop() }
        try send(data, seq: 5, running())
        let error = RemoteDataFixtures.error(.notPermitted)
        try process(data).send(.notPermitted(error))
        #expect(recorder.statuses.last == .stopped(error))
        #expect(try process(data).cancelCount == 0)
        try process(data).send(.opened(DataOpened(service: "processes", version: 1)))
        #expect(recorder.statuses.last == .live)
        try send(data, seq: 1, running())
        #expect(recorder.samples.count == 2)
    }

    @Test func interruptedKeepsTheSampleAndReportsLastUpdated() throws {
        let data = FakeRemoteData()
        let updated = Date(timeIntervalSince1970: 1_900_000_000)
        let recorder = Recorder()
        let source = RemoteProcessStatusSource(server: server, remoteTab: { _ in nil }, data: data, now: { updated })
        source.onStatus = { recorder.statuses.append($0) }
        source.start(target: .pinned(42), interval: .seconds(1), paused: false) { recorder.samples.append($0) }
        defer { source.stop() }
        try send(data, running())
        let error = RemoteDataFixtures.error(.unreachable)
        try process(data).send(.interrupted(error, attempt: 1, retrying: true))
        #expect(recorder.statuses.last == .interrupted(error, lastUpdated: updated))
        #expect(recorder.samples.count == 1)
    }

    @Test func openedAfterAReconnectGoesLive() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data, target: .pinned(42))
        defer { source.stop() }
        try process(data).send(.interrupted(RemoteDataFixtures.error(.unreachable), attempt: 1, retrying: true))
        try process(data).send(.opened(DataOpened(service: "processes", version: 1)))
        #expect(recorder.statuses.last == .live)
    }

    @Test func aRepeatedSeqIsDeliveredOnce() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data, target: .pinned(42))
        defer { source.stop() }
        try send(data, seq: 3, running())
        try send(data, seq: 3, running())
        try send(data, seq: 2, running())
        #expect(recorder.samples.count == 1)
    }

    @Test func closedGateReportsGateOffAndSubscribesNothing() {
        let data = FakeRemoteData(gateOpen: false)
        let (source, recorder) = start(data, target: .pinned(42))
        defer { source.stop() }
        #expect(data.subscribes.isEmpty)
        #expect(recorder.statuses == [.gateOff])
        #expect(recorder.samples.isEmpty)
    }

    // MARK: Lifecycle

    @Test func pauseAndResumePassThrough() throws {
        let data = FakeRemoteData()
        let (source, _) = start(data, target: .pinned(42), paused: true)
        defer { source.stop() }
        #expect(data.subscribes.first?.paused == true)
        source.setPaused(false)
        source.setPaused(true)
        source.setPaused(true)
        #expect(try process(data).pausedValues == [false, true])
    }

    @Test func aTombstoneWhilePausedIsDeliveredOnResume() throws {
        let data = FakeRemoteData()
        let model = remoteModel()
        let (source, recorder) = start(data, target: .followingTab(tabID), paused: true, remoteTab: { _ in model })
        defer { source.stop() }
        try process(data).send(.ended(RemoteDataFixtures.error(.gone)))
        #expect(recorder.samples.isEmpty)
        source.setPaused(false)
        #expect(recorder.last?.runState == .exited)
    }

    @Test func stopCancelsAndDeliversNothingAfter() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data, target: .pinned(42))
        let subscription = try process(data)
        source.stop()
        source.stop()
        #expect(subscription.cancelCount == 1)
        subscription.send(.snapshot(seq: 1, json: try RemoteDataFixtures.json(encoding: running())))
        source.handle(.snapshot(seq: 1, json: try RemoteDataFixtures.json(encoding: running())))
        #expect(recorder.samples.isEmpty)
    }

    @Test func retargetCancelsAndReopensWithTheNewTarget() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data, target: .pinned(42))
        defer { source.stop() }
        let first = try process(data)
        try send(data, running())
        source.retarget(.followingName("python3"), seedPid: 99)
        #expect(first.cancelCount == 1)
        #expect(data.subscribes.count == 2)
        #expect(try params(data).target == .name("python3"))
        #expect(data.subscribes.last?.paused == false)
        // Nothing new until the server answers.
        #expect(recorder.samples.count == 1)
    }

    @Test func retargetWhilePausedOpensPaused() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data, target: .pinned(42), paused: true)
        defer { source.stop() }
        source.retarget(.pinned(7), seedPid: nil)
        #expect(data.subscribes.last?.paused == true)
        #expect(try params(data).target == .pid(7))
        #expect(recorder.samples.isEmpty)
    }

    @Test func retargetToNilHoldsNothing() throws {
        let data = FakeRemoteData()
        let (source, recorder) = start(data, target: .pinned(42))
        defer { source.stop() }
        source.retarget(nil, seedPid: nil)
        #expect(try process(data).cancelCount == 1)
        #expect(data.subscribes.count == 1)
        #expect(recorder.last?.hasNoSelection == true)
    }

    // MARK: Requests

    @Test func openFilesRequestMapsAndCarriesTheTotal() async throws {
        let data = FakeRemoteData()
        let (source, _) = start(data, target: .pinned(42))
        defer { source.stop() }
        try send(data, running())
        let files = (0..<1_000).map { ProcessOpenFile(fd: Int32($0), kind: $0 == 0 ? .file : .socket, path: $0 == 0 ? "/tmp/a" : nil) }
        try process(data).respond = { _ in try! JSONValue(encoding: ProcessOpenFiles(files: files, totalCount: 1_500)) }
        let listing = try #require(await source.openFileListing(pid: 42))
        #expect(try process(data).requests.map(\.name) == [ProcessesService.Request.openFiles])
        #expect(listing.items.count == 1_000)
        #expect(listing.totalCount == 1_500)
        #expect(listing.moreCount == 500)
        #expect(listing.items[0] == ProcessInspector.OpenFileDescriptor(id: 0, kind: .file, path: "/tmp/a"))
        #expect(listing.items[1] == ProcessInspector.OpenFileDescriptor(id: 1, kind: .socket))
        #expect(await source.openFiles(pid: 42)?.count == 1_000)
    }

    @Test func childrenRequestMaps() async throws {
        let data = FakeRemoteData()
        let (source, _) = start(data, target: .pinned(42))
        defer { source.stop() }
        try send(data, running())
        let started = Date(timeIntervalSince1970: 1_849_000_000)
        try process(data).respond = { _ in
            try! JSONValue(encoding: ProcessChildren(children: [ProcessChild(pid: 50, name: "npm", startedAt: started)], totalCount: 1))
        }
        let listing = try #require(await source.childListing(pid: 42))
        #expect(listing.items == [ProcessInspector.ChildProcess(id: 50, name: "npm", startSeconds: 1_849_000_000, startMicroseconds: 0)])
        #expect(listing.moreCount == 0)
        #expect(try process(data).requests.map(\.name) == [ProcessesService.Request.children])
    }

    @Test func aRequestForAnotherPidIsNil() async throws {
        let data = FakeRemoteData()
        let (source, _) = start(data, target: .pinned(42))
        defer { source.stop() }
        try send(data, running())
        #expect(await source.openFileListing(pid: 43) == nil)
        #expect(try process(data).requests.isEmpty)
    }

    @Test func aFailedRequestIsNil() async throws {
        let data = FakeRemoteData()
        let (source, _) = start(data, target: .pinned(42))
        defer { source.stop() }
        try send(data, running())
        try process(data).respond = { _ throws(RemoteTerminalError) in throw RemoteDataFixtures.error(.cancelled) }
        #expect(await source.childListing(pid: 42) == nil)
        try process(data).respond = { _ in .string("not a listing") }
        #expect(await source.openFileListing(pid: 42) == nil)
    }

    // MARK: Picker

    private func listSubscription(_ data: FakeRemoteData) throws -> FakeRemoteSubscription {
        try #require(data.subscriptions.last { $0.open.topic == ProcessesService.listTopic })
    }

    /// The list answers after the subscribe has returned, while the picker waits.
    @Test func runningProcessesOpensAOneShotListAndCancelsAfterTheFirstSnapshot() async throws {
        let data = FakeRemoteData()
        let (source, _) = start(data, target: nil)
        defer { source.stop() }
        let subscribed = AsyncMailbox<Int>(progressGuard: .live)
        data.onSubscribe = { _ in subscribed.put(data.subscriptions.count - 1) }
        let answered = AsyncMailbox<[pid_t]?>(progressGuard: .live)
        Task { answered.put(await source.runningProcesses()?.map(\.id)) }
        let index = try #require(await subscribed.next())
        let list = data.subscriptions[index]
        #expect(list.open == RemoteSystemMetricsSource.processListOpen(interval: .seconds(1)))
        #expect(list.cancelCount == 0)
        list.send(.snapshot(seq: 1, json: try RemoteDataFixtures.json(RemoteDataFixtures.macProcessList)))
        let answer = try #require(await answered.next())
        #expect(answer == [10, 20, 5])
        #expect(list.cancelCount == 1)
    }

    /// The list ends while the subscribe is still returning: the gateway can
    /// answer at once from a list it already holds.
    @Test func runningProcessesIsNilWhenTheListEnds() async throws {
        let data = FakeRemoteData()
        let (source, _) = start(data, target: nil)
        defer { source.stop() }
        data.onSubscribe = { $0.send(.ended(RemoteDataFixtures.error(.notPermitted))) }
        #expect(await source.runningProcesses() == nil)
        #expect(try listSubscription(data).cancelCount == 1)
    }

    @Test func runningProcessesIsNilWithTheGateClosed() async {
        let data = FakeRemoteData(gateOpen: false)
        let (source, _) = start(data, target: nil)
        defer { source.stop() }
        #expect(await source.runningProcesses() == nil)
    }

    @Test func stopAnswersAPendingPickerWithNil() async throws {
        let data = FakeRemoteData()
        let (source, _) = start(data, target: nil)
        data.onSubscribe = { _ in source.stop() }
        #expect(await source.runningProcesses() == nil)
        #expect(try listSubscription(data).cancelCount == 1)
    }

    @Test func aListAnsweredDuringSubscribeIsCancelledAtOnce() async throws {
        let data = FakeRemoteData()
        let (source, _) = start(data, target: nil)
        defer { source.stop() }
        let json = try RemoteDataFixtures.json(RemoteDataFixtures.macProcessList)
        data.onSubscribe = { $0.send(.snapshot(seq: 1, json: json)) }
        let processes = try #require(await source.runningProcesses())
        #expect(processes.count == 3)
        #expect(processes.first?.executablePath == "/Applications/Xcode.app/Contents/MacOS/Xcode")
        #expect(try listSubscription(data).cancelCount == 1)
    }
}

@MainActor
struct ProcessSnapshotMappingTests {
    private let sampledAt = RemoteDataFixtures.processSampledAt

    @Test func detailMapsEveryField() {
        let snapshot = ProcessSnapshotMapping.snapshot(from: RemoteDataFixtures.processDetail())
        #expect(snapshot.pid == 42)
        #expect(snapshot.name == "node")
        #expect(snapshot.listedName == "node")
        #expect(snapshot.executablePath == "/usr/local/bin/node")
        #expect(snapshot.commandLine == "node server.js")
        #expect(snapshot.commandLineTruncated == false)
        #expect(snapshot.cpuPercent == 12.5)
        #expect(snapshot.physFootprintBytes == 4_000)
        #expect(snapshot.residentBytes == 8_000)
        #expect(snapshot.threadCount == 7)
        #expect(snapshot.openFileCount == 21)
        #expect(snapshot.memoryMetric == .physFootprint)
    }

    @Test func missingFiguresStayNil() {
        let detail = ProcessDetail(pid: 9, name: "x", startedAt: sampledAt, memoryMetric: .physFootprint)
        let snapshot = ProcessSnapshotMapping.snapshot(from: detail)
        #expect(snapshot.executablePath == nil)
        #expect(snapshot.commandLine == nil)
        #expect(snapshot.cpuPercent == nil)
        #expect(snapshot.physFootprintBytes == nil)
        #expect(snapshot.residentBytes == nil)
        #expect(snapshot.threadCount == nil)
        #expect(snapshot.openFileCount == nil)
    }

    @Test func commandLineTruncationIsKept() {
        let detail = RemoteDataFixtures.processDetail(commandLine: "node a-very-long", commandLineTruncated: true)
        #expect(ProcessSnapshotMapping.snapshot(from: detail).commandLineTruncated)
    }

    @Test(arguments: [
        (ProcessMemoryMetric.physFootprint, ProcessStatusPaneContent.MemoryMetric.physFootprint),
        (.pss, .pss),
        (.rss, .rss),
        (ProcessMemoryMetric(rawValue: "uss"), .other("uss")),
    ])
    func memoryMetricMaps(metric: ProcessMemoryMetric, expected: ProcessStatusPaneContent.MemoryMetric) {
        #expect(ProcessSnapshotMapping.snapshot(from: RemoteDataFixtures.processDetail(memoryMetric: metric)).memoryMetric == expected)
    }

    @Test func linuxDetailMaps() {
        let snapshot = ProcessSnapshotMapping.snapshot(from: RemoteDataFixtures.linuxProcessDetail)
        #expect(snapshot.memoryMetric == .pss)
        #expect(snapshot.physFootprintBytes == 2_048)
        #expect(snapshot.executablePath == nil)
        #expect(snapshot.threadCount == nil)
        #expect(snapshot.openFileCount == nil)
        #expect(snapshot.cpuPercent == nil)
    }

    @Test(arguments: [
        ("running", ProcessStatusPaneContent.RunState.running),
        ("exited", .exited),
        ("noForeground", .waiting),
        ("waiting", .waiting),
        ("permissionDenied", .permissionDenied),
        ("somethingNew", .unavailable),
    ])
    func runStateMapping(raw: String, expected: ProcessStatusPaneContent.RunState) {
        let snapshot = RemoteDataFixtures.processSnapshot(ProcessRunState(rawValue: raw), process: RemoteDataFixtures.processDetail())
        let sample = ProcessSnapshotMapping.sample(from: snapshot, previous: nil)
        #expect(sample.runState == expected)
        #expect(sample.hasNoSelection == false)
    }

    @Test func openFileKindsMapIncludingAnUnknownKind() {
        let answer = ProcessOpenFiles(files: [
            ProcessOpenFile(fd: 0, kind: .file, path: "/tmp/a"),
            ProcessOpenFile(fd: 1, kind: .socket),
            ProcessOpenFile(fd: 2, kind: .pipe),
            ProcessOpenFile(fd: 3, kind: .other),
            ProcessOpenFile(fd: 4, kind: ProcessOpenFileKind(rawValue: "eventfd"), path: "anon_inode:[eventfd]"),
        ], totalCount: 5)
        let items = ProcessSnapshotMapping.listing(from: answer).items
        #expect(items.map(\.kind) == [.file, .socket, .pipe, .other, .other])
        #expect(items[4].path == "anon_inode:[eventfd]")
    }

    @Test func childStartTimeRoundTripsThroughItsComponents() {
        let date = Date(timeIntervalSince1970: 1_849_000_000.5)
        let start = ProcessSnapshotMapping.startComponents(date)
        #expect(start.seconds == 1_849_000_000)
        #expect(start.microseconds == 500_000)
        #expect(ProcessSnapshotMapping.startDate(seconds: start.seconds, microseconds: start.microseconds) == date)
    }

    @Test func listRowStartTimeOrdersThePicker() {
        let older = ProcessListRow(pid: 9, name: "node", startedAt: Date(timeIntervalSince1970: 1_000.25))
        let newer = ProcessListRow(pid: 3, name: "node", startedAt: Date(timeIntervalSince1970: 1_000.5))
        let mapped = [newer, older].map(ProcessSnapshotMapping.runningProcess(from:))
        #expect(mapped[1].startSeconds == 1_000)
        #expect(mapped[1].startMicroseconds == 250_000)
        #expect(ProcessInspector.firstProcess(named: "node", in: mapped) == 9)
    }
}
