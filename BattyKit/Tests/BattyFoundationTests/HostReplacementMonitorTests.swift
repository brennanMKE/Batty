// HostReplacementMonitorTests.swift

@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BattyHostCore
import Foundation
import HostProtocol
import Testing

nonisolated final class FakeReplacement: ReplacementInspecting, CandidateRequirementChecking, HandoffProbing, ReplacementWatching, @unchecked Sendable {
    private let lock = NSLock()
    var inspection: ReplacementInspection = .unchanged
    /// For one place only, before `inspection`.
    var inspectionsByPath: [String: ReplacementInspection] = [:]
    /// Where the helper's own file is now.
    var currentPath: String?
    var requirementStatus: OSStatus = 0
    /// Answers for the next checks, in order, before `requirementStatus`.
    var requirementSequence: [OSStatus] = []
    var readiness = HostSupervisor.HandoffReadiness(helloClients: false, isEmpty: false)
    private(set) var inspections = 0
    private(set) var checks = 0
    private(set) var probes: [@Sendable (HandoffProbeResult) -> Void] = []
    private(set) var probedPaths: [String] = []
    private(set) var probeTimeouts: [TimeInterval] = []
    private(set) var rearms = 0
    private(set) var follows: [String] = []
    private var onEvent: (@Sendable () -> Void)?

    func inspect(_ identity: HostExecutableIdentity) -> ReplacementInspection {
        lock.withLock {
            inspections += 1
            return inspectionsByPath[identity.path] ?? inspection
        }
    }

    func currentPath(_ identity: HostExecutableIdentity) -> String? {
        lock.withLock { currentPath }
    }

    func follow(path: String) {
        lock.withLock { follows.append(path) }
    }

    func check(path: String, requirement: String) -> OSStatus {
        lock.withLock {
            checks += 1
            return requirementSequence.isEmpty ? requirementStatus : requirementSequence.removeFirst()
        }
    }

    func probe(path: String, timeout: TimeInterval, completion: @escaping @Sendable (HandoffProbeResult) -> Void) {
        lock.withLock {
            probes.append(completion)
            probedPaths.append(path)
            probeTimeouts.append(timeout)
        }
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

    static let incompatible = HandoffProbeResult.reply(HostHandoffProbeReply(handoffReadable: [HostHandoffVersion.current + 1], handoffCurrent: HostHandoffVersion.current + 1, protocolVersion: 1, helperVersion: "x"))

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
        rig.fake.answerProbe(Self.incompatible)
        #expect(await rig.decisions.next() == .endTerminals(.incompatible(old: HostHandoffVersion.current, new: [HostHandoffVersion.current + 1])))
    }

    /// Going back to an older version: that ends every terminal, but never
    /// while they are in use.
    @Test func anIncompatibleCandidateWaitsForTheClientToLeave() {
        let rig = Rig()
        rig.fake.inspection = .replaced(cdhash: Data([2]))
        rig.fake.readiness = .init(helloClients: true, isEmpty: false)
        rig.check()
        rig.fake.answerProbe(Self.incompatible)
        rig.flush()
        #expect(rig.decisions.buffered.isEmpty)
        #expect(rig.scheduler.pendingCount == 0)
        rig.fake.readiness = .init(helloClients: false, isEmpty: false)
        rig.queue.sync { rig.monitor.clientClosed() }
        rig.scheduler.advance(by: 0)
        rig.flush()
        #expect(rig.fake.probeCount == 2)
        rig.fake.answerProbe(Self.incompatible)
        rig.flush()
        #expect(rig.decisions.buffered == [.endTerminals(.incompatible(old: HostHandoffVersion.current, new: [HostHandoffVersion.current + 1]))])
    }

    @Test func aCandidateThatDoesNotAnswerIsAskedAgainWithMoreTime() async {
        let rig = Rig()
        rig.fake.inspection = .replaced(cdhash: Data([2]))
        rig.check()
        for (asked, delay) in [1.0, 5, 30, 60].enumerated() {
            #expect(rig.fake.probeCount == asked + 1)
            rig.fake.answerProbe(.noAnswer("timed out"))
            rig.flush()
            rig.scheduler.advance(by: delay - 0.5)
            rig.flush()
            #expect(rig.fake.probeCount == asked + 1)
            rig.scheduler.advance(by: 0.5)
            rig.flush()
        }
        #expect(rig.fake.probeTimeouts == [5, 15, 30, 60, 60])
        rig.fake.answerProbe(Self.compatible)
        #expect(await rig.decisions.next() == .exec(path: Self.hostPath))
    }

    @Test func anotherCandidateIsAskedWithTheFirstTimeout() {
        let rig = Rig()
        rig.fake.inspection = .replaced(cdhash: Data([2]))
        rig.check()
        rig.fake.answerProbe(.noAnswer("timed out"))
        rig.flush()
        rig.fake.inspection = .replaced(cdhash: Data([3]))
        rig.check()
        #expect(rig.fake.probeTimeouts == [5, 5])
    }

    /// Connected or not, for as long as it takes.
    @Test(arguments: [true, false])
    func noAnswerNeverEndsATerminal(helloClients: Bool) {
        let rig = Rig()
        rig.fake.inspection = .replaced(cdhash: Data([2]))
        rig.fake.readiness = .init(helloClients: helloClients, isEmpty: false)
        rig.check()
        for asked in 1...100 {
            #expect(rig.fake.probeCount == asked)
            rig.fake.answerProbe(.noAnswer("unparseable output (0 bytes)"))
            rig.flush()
            rig.scheduler.advance(by: 60)
            rig.flush()
        }
        #expect(rig.decisions.buffered.isEmpty)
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

    /// After the look that `check` makes, the app is missing for an hour:
    /// once a second at first, then every 30 s.
    @Test func aRemovedAppEndsTheTerminalsAfterAnHour() {
        let rig = Rig()
        rig.fake.inspection = .missing
        rig.check()
        look(rig, times: 30)
        lookSlowly(rig, times: 118)
        #expect(rig.decisions.buffered.isEmpty)
        lookSlowly(rig, times: 1)
        #expect(rig.decisions.buffered == [.endTerminals(.appRemoved)])
        #expect(rig.scheduler.uptime == .seconds(3601))
        #expect(rig.scheduler.pendingCount == 0)
    }

    @Test func aMissingAppEndsNothingWhileAClientIsConnected() {
        let rig = Rig()
        rig.fake.inspection = .missing
        rig.fake.readiness = .init(helloClients: true, isEmpty: false)
        rig.check()
        look(rig, times: 30)
        lookSlowly(rig, times: 500)
        #expect(rig.decisions.buffered.isEmpty)
        #expect(rig.scheduler.pendingCount == 1)
    }

    @Test func theHourStartsWhenTheClientLeaves() {
        let rig = Rig()
        rig.fake.inspection = .missing
        rig.fake.readiness = .init(helloClients: true, isEmpty: false)
        rig.check()
        look(rig, times: 30)
        lookSlowly(rig, times: 200)
        rig.scheduler.advance(by: 29)
        rig.fake.readiness = .init(helloClients: false, isEmpty: false)
        rig.queue.sync { rig.monitor.clientClosed() }
        rig.scheduler.advance(by: 0)
        rig.flush()
        lookSlowly(rig, times: 119)
        #expect(rig.decisions.buffered.isEmpty)
        lookSlowly(rig, times: 1)
        #expect(rig.decisions.buffered == [.endTerminals(.appRemoved)])
    }

    private static let movedPath = "/Users/me/Apps/Batty Beta.app/Contents/Resources/bin/BattyHost"

    /// The app was moved while the helper ran, and the helper noticed.
    private func movedRig() async -> Rig {
        let rig = Rig()
        rig.fake.inspectionsByPath = [Self.hostPath: .missing, Self.movedPath: .unchanged]
        rig.fake.currentPath = Self.movedPath
        rig.check()
        look(rig, times: 29)
        #expect(rig.fake.follows.isEmpty)
        look(rig, times: 1)
        #expect(rig.fake.follows == [Self.movedPath])
        #expect(await rig.decisions.next() == .keepRunning(.unchanged))
        return rig
    }

    @Test func aMovedAppIsFollowed() async {
        let rig = await movedRig()
        #expect(rig.scheduler.pendingCount == 0)
        rig.check()
        #expect(await rig.decisions.next() == .keepRunning(.unchanged))
        #expect(rig.scheduler.pendingCount == 0)
        #expect(rig.fake.probeCount == 0)
    }

    @Test func anUpdateInTheNewPlaceIsTakenOver() async {
        let rig = await movedRig()
        rig.fake.inspectionsByPath[Self.movedPath] = .replaced(cdhash: Data([2]))
        rig.check()
        #expect(rig.fake.probedPaths == [Self.movedPath])
        rig.fake.answerProbe(Self.compatible)
        #expect(await rig.decisions.next() == .exec(path: Self.movedPath))
    }

    @Test func anAppBackAtItsOldPathComesFirst() async {
        let rig = await movedRig()
        rig.fake.inspectionsByPath = [Self.hostPath: .replaced(cdhash: Data([3])), Self.movedPath: .replaced(cdhash: Data([2]))]
        rig.check()
        #expect(rig.fake.probedPaths == [Self.hostPath])
        rig.fake.answerProbe(Self.compatible)
        #expect(await rig.decisions.next() == .exec(path: Self.hostPath))
    }

    @Test(arguments: ["/Users/me/.Trash/Batty Beta.app/Contents/Resources/bin/BattyHost", "/Volumes/Disk/.Trashes/501/Batty Beta.app/Contents/Resources/bin/BattyHost"])
    func anAppInTheTrashCountsAsRemoved(path: String) {
        let rig = Rig()
        rig.fake.inspection = .missing
        rig.fake.currentPath = path
        rig.check()
        look(rig, times: 30)
        lookSlowly(rig, times: 119)
        #expect(rig.fake.follows.isEmpty)
        #expect(rig.decisions.buffered == [.endTerminals(.appRemoved)])
    }

    @Test func anAppTakenOutOfTheTrashIsKept() async {
        let rig = Rig()
        rig.fake.inspection = .missing
        rig.fake.currentPath = "/Users/me/.Trash/Batty Beta.app/Contents/Resources/bin/BattyHost"
        rig.check()
        look(rig, times: 30)
        lookSlowly(rig, times: 100)
        rig.fake.inspection = .unchanged
        lookSlowly(rig, times: 1)
        #expect(await rig.decisions.next() == .keepRunning(.unchanged))
        #expect(rig.scheduler.pendingCount == 0)
        // Gone again: a new hour.
        rig.fake.inspection = .missing
        rig.check()
        look(rig, times: 30)
        lookSlowly(rig, times: 118)
        #expect(rig.decisions.buffered.isEmpty)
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

    private func lookSlowly(_ rig: Rig, times: Int) {
        for _ in 0..<times {
            rig.scheduler.advance(by: 30)
            rig.flush()
        }
    }

    /// The app is missing for 5 s, then `disturb` runs: the grace still ends
    /// after an hour awake, no sooner and no later.
    private func expectFullGrace(_ disturb: (ManualHostScheduler) -> Void) {
        let rig = Rig()
        rig.fake.inspection = .missing
        rig.check()
        look(rig, times: 5)
        disturb(rig.scheduler)
        look(rig, times: 25)
        lookSlowly(rig, times: 118)
        #expect(rig.decisions.buffered.isEmpty)
        lookSlowly(rig, times: 1)
        #expect(rig.decisions.buffered == [.endTerminals(.appRemoved)])
    }

    @Test func sleepDoesNotUseUpTheHour() {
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

nonisolated struct LiveReplacementInspectorTests {
    /// In a child process: the test runner's own file can't be moved.
    @Test func currentPathFollowsARenamedFile() async throws {
        let dir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: "moved-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let original = dir.appending(path: "tool")
        let fixture = ChildProcessFixture()
        defer { fixture.killAndReapAll() }
        // macOS refuses to run a copy that still has Apple's signature.
        try FileManager.default.copyItem(atPath: "/bin/cat", toPath: original.path)
        let signing = Process()
        signing.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        signing.arguments = ["--force", "--sign", "-", original.path]
        signing.standardError = FileHandle.nullDevice
        let signed = ChildProcessFixture.exitEvent(of: signing)
        try fixture.run(signing)
        #expect(await signed())
        try #require(signing.terminationStatus == 0)

        let child = Process()
        child.executableURL = original
        // Ends the child, too, when this process goes away.
        let input = Pipe()
        let output = Pipe()
        child.standardInput = input
        child.standardOutput = output
        try fixture.run(child)
        // macOS kills a program whose file moves while it still starts, so
        // wait until this one answers. A helper runs long before its app moves.
        try input.fileHandleForWriting.write(contentsOf: Data("x".utf8))
        try #require(await ChildProcessReadiness.waitForData(on: output))
        let file = try #require(HostExecutableFileInfo.read(path: original.path))
        func current() -> String? {
            HostExecutableLocation.current(pid: child.processIdentifier, device: file.device, inode: file.inode).map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        }
        #expect(current() == original.path)

        let folder = dir.appending(path: "elsewhere")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let moved = folder.appending(path: "tool")
        try FileManager.default.moveItem(at: original, to: moved)
        #expect(current() == moved.path)
        // Another file at the old place changes nothing.
        try Data("x".utf8).write(to: original)
        #expect(current() == moved.path)
        try FileManager.default.removeItem(at: moved)
        #expect(current() == nil)
    }
}
