// HostReplacementMonitorTests.swift

import BattyHostCore
import Foundation
import Testing

nonisolated final class FakeReplacement: ReplacementInspecting, CandidateRequirementChecking, HandoffProbing, ReplacementWatching, @unchecked Sendable {
    private let lock = NSLock()
    var inspection: ReplacementInspection = .unchanged
    var requirementStatus: OSStatus = 0
    /// Answers for the next checks, in order, before `requirementStatus`.
    var requirementSequence: [OSStatus] = []
    var readiness = HostSupervisor.HandoffReadiness(helloClients: false, isEmpty: false)
    private(set) var inspections = 0
    private(set) var checks = 0
    private(set) var probes: [@Sendable (HandoffProbeResult) -> Void] = []
    private(set) var rearms = 0
    private var onEvent: (@Sendable () -> Void)?

    func inspect(_ identity: HostExecutableIdentity) -> ReplacementInspection {
        lock.withLock {
            inspections += 1
            return inspection
        }
    }

    func check(path: String, requirement: String) -> OSStatus {
        lock.withLock {
            checks += 1
            return requirementSequence.isEmpty ? requirementStatus : requirementSequence.removeFirst()
        }
    }

    func probe(path: String, timeout: TimeInterval, completion: @escaping @Sendable (HandoffProbeResult) -> Void) {
        lock.withLock { probes.append(completion) }
    }

    func start(onEvent: @escaping @Sendable () -> Void) {
        lock.withLock { self.onEvent = onEvent }
    }

    func rearm() {
        lock.withLock { rearms += 1 }
    }

    func fire() {
        lock.withLock { onEvent }?()
    }

    func answerProbe(_ result: HandoffProbeResult) {
        lock.withLock { probes.last }?(result)
    }

    var probeCount: Int { lock.withLock { probes.count } }
    var inspectionCount: Int { lock.withLock { inspections } }
    var checkCount: Int { lock.withLock { checks } }
    var isWatching: Bool { lock.withLock { onEvent != nil } }
}

nonisolated struct HostReplacementMonitorTests {
    static let compatible = HandoffProbeResult.reply(HostHandoffProbeReply(handoffReadable: [HostHandoffVersion.current], handoffCurrent: HostHandoffVersion.current, protocolVersion: 1, helperVersion: "next"))

    final class Rig: @unchecked Sendable {
        let fake = FakeReplacement()
        let scheduler = ManualHostScheduler()
        let queue = DispatchQueue(label: "HostReplacementMonitorTests")
        let decisions = AsyncMailbox<HostReplacementMonitor.Decision>()
        let monitor: HostReplacementMonitor

        init(team: String? = "TEAM123456") {
            let identity = HostExecutableIdentity(path: "/Applications/Batty Beta.app/Contents/Resources/bin/BattyHost", bundlePath: "/Applications/Batty Beta.app", device: 1, inode: 2, cdhash: Data([1]), teamIdentifier: team, signingIdentifier: "BattyHost")
            let fake = fake
            let decisions = decisions
            monitor = HostReplacementMonitor(identity: identity, queue: queue, scheduler: scheduler, inspector: fake, checker: fake, prober: fake, watcher: fake, readiness: { fake.readiness }, onDecision: { decisions.put($0) })
            monitor.start()
            queue.sync {}
        }

        func flush() { queue.sync {} }

        /// A trigger, then the debounce.
        func check(_ trigger: HostReplacementMonitor.Trigger = .fileEvent) {
            monitor.trigger(trigger)
            flush()
            scheduler.advance(by: 1)
            flush()
        }
    }

    @Test func unchangedInodeDoesNothing() async {
        let rig = Rig()
        rig.check()
        #expect(await rig.decisions.next() == .keepRunning(.unchanged))
        #expect(rig.fake.checkCount == 0)
        #expect(rig.fake.probeCount == 0)
    }

    @Test func sameCDHashIsNotAReplacement() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "monitor-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let original = dir.appending(path: "BattyHost").path
        try FileManager.default.copyItem(atPath: "/bin/echo", toPath: original)
        let identity = HostExecutableIdentity(path: original, bundlePath: nil, device: 0, inode: 0, cdhash: HostStaticCodeSigningInfo.read(path: original)?.cdhash, teamIdentifier: nil, signingIdentifier: nil)
        #expect(identity.cdhash != nil)
        #expect(LiveReplacementInspector().inspect(identity) == .unchanged)
        var other = identity
        other.cdhash = Data([0xFF])
        if case .replaced = LiveReplacementInspector().inspect(other) {} else { Issue.record("a different cdhash should be a replacement") }
        try FileManager.default.removeItem(atPath: original)
        #expect(LiveReplacementInspector().inspect(identity) == .missing)
    }

    @Test func burstOfEventsIsOneCheck() async {
        let rig = Rig()
        for _ in 0..<5 { rig.fake.fire() }
        rig.flush()
        rig.scheduler.advance(by: 1)
        rig.flush()
        #expect(await rig.decisions.next() == .keepRunning(.unchanged))
        #expect(rig.fake.inspectionCount == 1)
    }

    @Test func clientConnectAndNudgeCheckPromptly() async {
        let rig = Rig()
        for trigger in [HostReplacementMonitor.Trigger.clientConnected, .nudge] {
            rig.monitor.trigger(trigger)
            rig.flush()
            rig.scheduler.advance(by: 0)
            rig.flush()
            #expect(await rig.decisions.next() == .keepRunning(.unchanged))
        }
        #expect(rig.fake.inspectionCount == 2)
        #expect(rig.scheduler.pendingCount == 0)
    }

    @Test func laterTriggersDoNotPostponeAPendingCheck() async {
        let rig = Rig()
        rig.fake.fire()
        rig.flush()
        rig.scheduler.advance(by: 0.6)
        rig.flush()
        rig.fake.fire()
        rig.flush()
        #expect(rig.fake.inspectionCount == 0)
        rig.scheduler.advance(by: 0.4)
        rig.flush()
        #expect(await rig.decisions.next() == .keepRunning(.unchanged))
        #expect(rig.fake.inspectionCount == 1)
        #expect(rig.scheduler.pendingCount == 0)
    }

    @Test func nudgeAdvancesAPendingFileEventCheck() async {
        let rig = Rig()
        rig.fake.fire()
        rig.flush()
        rig.scheduler.advance(by: 0.3)
        rig.flush()
        rig.monitor.trigger(.nudge)
        rig.flush()
        rig.scheduler.advance(by: 0)
        rig.flush()
        #expect(await rig.decisions.next() == .keepRunning(.unchanged))
        rig.scheduler.advance(by: 1)
        rig.flush()
        #expect(rig.fake.inspectionCount == 1)
        #expect(rig.scheduler.pendingCount == 0)
    }

    @Test func repeatedAppAttemptsDoNotDelayReplacementDetection() async {
        let rig = Rig()
        rig.fake.inspection = .replaced(cdhash: Data([2]))
        rig.fake.readiness = HostSupervisor.HandoffReadiness(helloClients: false, isEmpty: false)
        rig.fake.fire()
        rig.flush()
        rig.scheduler.advance(by: 0.25)
        rig.flush()
        rig.monitor.trigger(.clientConnected)
        rig.monitor.trigger(.nudge)
        rig.flush()
        rig.scheduler.advance(by: 0)
        rig.flush()
        #expect(rig.fake.probeCount == 1)
        rig.fake.answerProbe(Self.compatible)
        #expect(await rig.decisions.next() == .exec(path: "/Applications/Batty Beta.app/Contents/Resources/bin/BattyHost"))
        #expect(rig.scheduler.now.timeIntervalSince(Date(timeIntervalSince1970: 1_800_000_000)) < 0.3)
        for at in [0.75, 1.75] {
            rig.scheduler.advance(by: at - rig.scheduler.now.timeIntervalSince(Date(timeIntervalSince1970: 1_800_000_000)))
            rig.monitor.trigger(.clientConnected)
            rig.monitor.trigger(.nudge)
            rig.flush()
            rig.scheduler.advance(by: 0)
            rig.flush()
        }
        #expect(rig.fake.probeCount == 1)
    }

    @Test func candidateFailingRequirementIsNotExecuted() async {
        let rig = Rig()
        rig.fake.inspection = .replaced(cdhash: Data([2]))
        rig.fake.requirementStatus = -67050
        rig.check()
        #expect(await rig.decisions.next() == .keepRunning(.requirementFailed(-67050)))
        #expect(rig.fake.probeCount == 0)
    }

    @Test func compatibleCandidateExecs() async {
        let rig = Rig()
        rig.fake.inspection = .replaced(cdhash: Data([2]))
        rig.check()
        #expect(rig.fake.probeCount == 1)
        rig.fake.answerProbe(Self.compatible)
        #expect(await rig.decisions.next() == .exec(path: "/Applications/Batty Beta.app/Contents/Resources/bin/BattyHost"))
    }

    @Test func execWaitsForTheLastHelloClient() async {
        let rig = Rig()
        rig.fake.inspection = .replaced(cdhash: Data([2]))
        rig.fake.readiness = .init(helloClients: true, isEmpty: false)
        rig.check()
        rig.fake.answerProbe(Self.compatible)
        rig.flush()
        #expect(rig.decisions.buffered.isEmpty)
        rig.queue.sync { rig.monitor.clientClosed() }
        #expect(rig.decisions.buffered.isEmpty)
        rig.fake.readiness = .init(helloClients: false, isEmpty: false)
        rig.queue.sync { rig.monitor.clientClosed() }
        #expect(await rig.decisions.next() == .exec(path: "/Applications/Batty Beta.app/Contents/Resources/bin/BattyHost"))
    }

    @Test func deferredExecRechecksTheCandidate() async {
        let rig = Rig()
        rig.fake.inspection = .replaced(cdhash: Data([2]))
        rig.fake.readiness = .init(helloClients: true, isEmpty: false)
        rig.check()
        rig.fake.answerProbe(Self.compatible)
        rig.flush()
        #expect(rig.decisions.buffered.isEmpty)
        rig.fake.inspection = .replaced(cdhash: Data([3]))
        rig.fake.requirementStatus = -67050
        rig.check()
        rig.fake.readiness = .init(helloClients: false, isEmpty: false)
        rig.queue.sync { rig.monitor.clientClosed() }
        rig.scheduler.advance(by: 1)
        rig.flush()
        let decisions = rig.decisions.buffered
        #expect(decisions.contains(.keepRunning(.requirementFailed(-67050))))
        #expect(!decisions.contains { if case .exec = $0 { true } else { false } })
    }

    @Test func execRechecksRequirementAfterProbe() async {
        let rig = Rig()
        rig.fake.inspection = .replaced(cdhash: Data([2]))
        rig.fake.requirementSequence = [0, -67050]
        rig.check()
        #expect(rig.fake.probeCount == 1)
        rig.fake.answerProbe(Self.compatible)
        #expect(await rig.decisions.next() == .keepRunning(.requirementFailed(-67050)))
        rig.flush()
        #expect(!rig.decisions.buffered.contains { if case .exec = $0 { true } else { false } })
    }

    @Test func execRechecksTheCDHashAfterProbe() async {
        let rig = Rig()
        rig.fake.inspection = .replaced(cdhash: Data([2]))
        rig.check()
        rig.fake.inspection = .replaced(cdhash: Data([3]))
        rig.fake.answerProbe(Self.compatible)
        rig.flush()
        #expect(rig.decisions.buffered.isEmpty)
        rig.scheduler.advance(by: 1)
        rig.flush()
        #expect(rig.fake.probeCount == 2)
        rig.fake.answerProbe(Self.compatible)
        #expect(await rig.decisions.next() == .exec(path: "/Applications/Batty Beta.app/Contents/Resources/bin/BattyHost"))
    }

    @Test func incompatibleCandidateShutsDown() async {
        let rig = Rig()
        rig.fake.inspection = .replaced(cdhash: Data([2]))
        rig.check()
        rig.fake.answerProbe(.reply(HostHandoffProbeReply(handoffReadable: [HostHandoffVersion.current + 1], handoffCurrent: HostHandoffVersion.current + 1, protocolVersion: 1, helperVersion: "x")))
        #expect(await rig.decisions.next() == .shutdownIncompatible(old: HostHandoffVersion.current, new: [HostHandoffVersion.current + 1]))
    }

    @Test func signedCandidateWithNoProbeAnswerShutsDown() async {
        let rig = Rig()
        rig.fake.inspection = .replaced(cdhash: Data([2]))
        rig.check()
        rig.fake.answerProbe(.noAnswer("timed out"))
        #expect(await rig.decisions.next() == .shutdownIncompatible(old: HostHandoffVersion.current, new: nil))
    }

    @Test func probeSpawnFailureRetriesNextDebounce() async {
        let rig = Rig()
        rig.fake.inspection = .replaced(cdhash: Data([2]))
        rig.check()
        rig.fake.answerProbe(.spawnFailed(ETXTBSY))
        rig.flush()
        rig.scheduler.advance(by: 1)
        rig.flush()
        #expect(rig.fake.probeCount == 2)
        rig.fake.answerProbe(Self.compatible)
        #expect(await rig.decisions.next() == .exec(path: "/Applications/Batty Beta.app/Contents/Resources/bin/BattyHost"))
    }

    @Test func missingExecutableShutsDownAfterGrace() async {
        let rig = Rig()
        rig.fake.inspection = .missing
        rig.check()
        for _ in 0..<29 {
            rig.scheduler.advance(by: 1)
            rig.flush()
        }
        #expect(rig.decisions.buffered.isEmpty)
        rig.scheduler.advance(by: 1)
        rig.flush()
        #expect(await rig.decisions.next() == .shutdownIncompatible(old: HostHandoffVersion.current, new: nil))
    }

    @Test func executableBackWithinGraceProceeds() async {
        let rig = Rig()
        rig.fake.inspection = .missing
        rig.check()
        rig.scheduler.advance(by: 1)
        rig.flush()
        rig.fake.inspection = .replaced(cdhash: Data([2]))
        rig.scheduler.advance(by: 1)
        rig.flush()
        rig.fake.answerProbe(Self.compatible)
        #expect(await rig.decisions.next() == .exec(path: "/Applications/Batty Beta.app/Contents/Resources/bin/BattyHost"))
    }

    /// Looks once a second; the first `check` is not counted.
    private func look(_ rig: Rig, times: Int) {
        for _ in 0..<times {
            rig.scheduler.advance(by: 1)
            rig.flush()
        }
    }

    /// The app is missing for 5 s, then `disturb` runs: the grace still ends
    /// after 30 s awake, no sooner and no later.
    private func expectFullGrace(_ disturb: (ManualHostScheduler) -> Void) {
        let rig = Rig()
        rig.fake.inspection = .missing
        rig.check()
        look(rig, times: 5)
        disturb(rig.scheduler)
        look(rig, times: 24)
        #expect(rig.decisions.buffered.isEmpty)
        look(rig, times: 1)
        #expect(rig.decisions.buffered == [.shutdownIncompatible(old: HostHandoffVersion.current, new: nil)])
    }

    @Test func sleepWhileTheAppIsMissingDoesNotUseUpTheGrace() {
        expectFullGrace { $0.sleepMac(for: 3600) }
    }

    @Test func aClockSetForwardEndsNothing() {
        expectFullGrace { $0.moveClock(by: 86400) }
    }

    @Test func aClockSetBackDoesNotStopTheGrace() {
        expectFullGrace { $0.moveClock(by: -86400) }
    }

    @Test func anAppThatIsBackAfterTheSleepIsTakenOver() async {
        let rig = Rig()
        rig.fake.inspection = .missing
        rig.check()
        look(rig, times: 5)
        rig.scheduler.sleepMac(for: 3600)
        look(rig, times: 1)
        rig.fake.inspection = .replaced(cdhash: Data([2]))
        look(rig, times: 1)
        #expect(rig.fake.probeCount == 1)
        rig.fake.answerProbe(Self.compatible)
        rig.flush()
        #expect(rig.decisions.buffered == [.exec(path: Self.hostPath)])
    }

    @Test func replacedWithNoSessionsExitsNow() async {
        let rig = Rig()
        rig.fake.inspection = .replaced(cdhash: Data([2]))
        rig.fake.readiness = .init(helloClients: false, isEmpty: true)
        rig.check()
        rig.fake.answerProbe(Self.compatible)
        #expect(await rig.decisions.next() == .exitNow)
    }

    @Test func execFailsThreeTimesThenKeepsRunning() async {
        let rig = Rig()
        rig.fake.inspection = .replaced(cdhash: Data([2]))
        rig.check()
        for attempt in 1...3 {
            rig.fake.answerProbe(Self.compatible)
            #expect(await rig.decisions.next() == .exec(path: "/Applications/Batty Beta.app/Contents/Resources/bin/BattyHost"))
            rig.queue.sync { rig.monitor.execFailed() }
            if attempt < 3 {
                rig.scheduler.advance(by: 1)
                rig.flush()
            }
        }
        #expect(await rig.decisions.next() == .keepRunning(.execFailed))
        rig.check()
        #expect(rig.fake.probeCount == 3)
    }

    private static let hostPath = "/Applications/Batty Beta.app/Contents/Resources/bin/BattyHost"

    /// Three failed execs leave the monitor finished (#0965).
    private func finishByExecFailures(_ rig: Rig) async {
        rig.fake.inspection = .replaced(cdhash: Data([2]))
        rig.check()
        for attempt in 1...3 {
            rig.fake.answerProbe(Self.compatible)
            #expect(await rig.decisions.next() == .exec(path: Self.hostPath))
            rig.queue.sync { rig.monitor.execFailed() }
            if attempt < 3 {
                rig.scheduler.advance(by: 1)
                rig.flush()
            }
        }
        #expect(await rig.decisions.next() == .keepRunning(.execFailed))
    }

    @Test func refusedExitNowIsReconsidered() async {
        let rig = Rig()
        rig.fake.inspection = .replaced(cdhash: Data([2]))
        rig.fake.readiness = .init(helloClients: false, isEmpty: true)
        rig.check()
        rig.fake.answerProbe(Self.compatible)
        #expect(await rig.decisions.next() == .exitNow)
        // A Terminal Session arrived, so the supervisor refused to exit.
        rig.fake.readiness = .init(helloClients: false, isEmpty: false)
        rig.queue.sync { rig.monitor.reconsider() }
        rig.scheduler.advance(by: 1)
        rig.flush()
        #expect(rig.fake.probeCount == 2)
        rig.fake.answerProbe(Self.compatible)
        #expect(await rig.decisions.next() == .exec(path: Self.hostPath))
    }

    @Test func finishedAfterExecFailuresRetriesOnALateClientTrigger() async {
        let rig = Rig()
        await finishByExecFailures(rig)
        rig.scheduler.advance(by: 60)
        rig.flush()
        rig.monitor.trigger(.clientConnected)
        rig.flush()
        #expect(rig.scheduler.pendingCount == 1)
        rig.scheduler.advance(by: 0)
        rig.flush()
        #expect(rig.fake.probeCount == 4)
    }

    @Test func finishedIgnoresAnEarlyClientTrigger() async {
        let rig = Rig()
        await finishByExecFailures(rig)
        rig.scheduler.advance(by: 30)
        rig.flush()
        rig.monitor.trigger(.clientConnected)
        rig.flush()
        #expect(rig.scheduler.pendingCount == 0)
        #expect(rig.fake.probeCount == 3)
    }

    @Test func theRetryAfterFinishingCountsOnlyTimeAwake() async {
        let rig = Rig()
        await finishByExecFailures(rig)
        rig.scheduler.sleepMac(for: 3600)
        rig.monitor.trigger(.clientConnected)
        rig.flush()
        #expect(rig.scheduler.pendingCount == 0)
        rig.scheduler.moveClock(by: -7200)
        rig.scheduler.advance(by: 60)
        rig.flush()
        rig.monitor.trigger(.clientConnected)
        rig.flush()
        #expect(rig.scheduler.pendingCount == 1)
    }

    @Test func fileEventStaysIgnoredOnceFinished() async {
        let rig = Rig()
        await finishByExecFailures(rig)
        rig.scheduler.advance(by: 60)
        rig.flush()
        rig.check(.fileEvent)
        #expect(rig.scheduler.pendingCount == 0)
        #expect(rig.fake.probeCount == 3)
    }

    @Test func stateDescriptionIsFinishedAfterThreeExecFailures() async {
        let rig = Rig()
        #expect(rig.queue.sync { rig.monitor.stateDescription } == "watching")
        await finishByExecFailures(rig)
        let state = rig.queue.sync { rig.monitor.stateDescription }
        #expect(state.hasPrefix("finished ("))
        #expect(state.contains("execFailed"))
        let unarmed = Rig(team: nil)
        #expect(unarmed.queue.sync { unarmed.monitor.stateDescription } == "unarmed")
    }

    @Test func unsignedHostArmsNothing() {
        let rig = Rig(team: nil)
        #expect(!rig.monitor.isArmed)
        #expect(!rig.fake.isWatching)
        rig.check(.nudge)
        #expect(rig.fake.inspectionCount == 0)
    }
}
