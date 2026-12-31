// HostHelperReplacementTests.swift

@testable import BattyHostTerminals
@testable import BattyHostTestSupport
import Darwin
import Foundation
import HostProtocol
import Testing

nonisolated final class FakeTerminator: HostProcessTerminating, @unchecked Sendable {
    private let lock = NSLock()
    private var pids: [pid_t] = []
    private var spared: [pid_t] = []
    var onTerminate: (@Sendable (pid_t) -> Void)?

    /// Pids that were signalled: `stillTarget` said yes.
    var terminated: [pid_t] { lock.withLock { pids } }
    /// Pids handed over but not signalled: `stillTarget` said no.
    var notSignalled: [pid_t] { lock.withLock { spared } }

    func terminate(pid: pid_t, stillTarget: @escaping @Sendable () -> Bool, completion: @escaping @Sendable () -> Void) {
        if stillTarget() {
            lock.withLock { pids.append(pid) }
            onTerminate?(pid)
        } else {
            lock.withLock { spared.append(pid) }
        }
        completion()
    }
}

/// Keeps each termination's completion until the test releases it.
nonisolated final class HeldTerminator: HostProcessTerminating, @unchecked Sendable {
    private let lock = NSLock()
    private var completions: [@Sendable () -> Void] = []
    let held = AsyncMailbox<pid_t>()

    func terminate(pid: pid_t, stillTarget: @escaping @Sendable () -> Bool, completion: @escaping @Sendable () -> Void) {
        lock.withLock { completions.append(completion) }
        held.put(pid)
    }

    func release() {
        let due = lock.withLock { () -> [@Sendable () -> Void] in
            defer { completions.removeAll() }
            return completions
        }
        due.forEach { $0() }
    }
}

/// Hands each request to the test, which asks and completes it.
nonisolated final class CapturingTerminator: HostProcessTerminating, @unchecked Sendable {
    struct Request: Sendable {
        let stillTarget: @Sendable () -> Bool
        let completion: @Sendable () -> Void
    }

    let requests = AsyncMailbox<Request>()

    func terminate(pid: pid_t, stillTarget: @escaping @Sendable () -> Bool, completion: @escaping @Sendable () -> Void) {
        requests.put(Request(stillTarget: stillTarget, completion: completion))
    }
}

/// Processes the test can change while a replacement runs.
nonisolated final class FakePeerCheck: HostPeerChecking, @unchecked Sendable {
    private let lock = NSLock()
    private var paths: [pid_t: String]
    private var starts: [pid_t: UInt64] = [:]
    private var passing: Set<pid_t>
    /// Signed by this app's team, as the kernel sees the running image.
    private let ours: Set<pid_t>
    private let children: [pid_t: Int]

    init(paths: [pid_t: String] = [:], passing: Set<pid_t> = [], ours: Set<pid_t> = [], children: [pid_t: Int] = [:]) {
        self.ours = ours
        self.children = children
        self.paths = paths
        self.passing = passing
    }

    func path(pid: pid_t) -> String? { lock.withLock { paths[pid] } }
    func startTime(pid: pid_t) -> UInt64? { lock.withLock { paths[pid] == nil ? nil : starts[pid, default: 1] } }
    func passesRequirement(pid: pid_t) -> Bool { lock.withLock { passing.contains(pid) } }
    func pids(runningAt path: String) -> [pid_t] { lock.withLock { paths.filter { $0.value == path }.map(\.key).sorted() } }

    func isOurs(pid: pid_t) -> Bool { ours.contains(pid) }
    func childCount(pid: pid_t) -> Int? { children[pid, default: 0] }

    func setPasses(_ pid: pid_t) { lock.withLock { _ = passing.insert(pid) } }
    /// Another process now has this pid.
    func reuse(_ pid: pid_t) { lock.withLock { starts[pid, default: 1] += 1 } }
    func exit(_ pid: pid_t) { lock.withLock { _ = paths.removeValue(forKey: pid) } }
}

@MainActor
struct HostHelperReplacementTests {
    nonisolated static let own = "/Applications/Batty Beta.app/Contents/Resources/bin/BattyHost"
    nonisolated static let stale = "/Users/someone/old/Batty Beta.app/Contents/Resources/bin/BattyHost"

    private func replacement(agent: FakeHostAgent, terminator: any HostProcessTerminating = FakeTerminator(), peers: FakePeerCheck = FakePeerCheck(paths: [82523: stale]), launchProblem: String? = nil, job: LaunchdJob.State = .notRunning, anotherCopyRuns: Bool = false, endedRecord: HostEndedRecord? = nil) -> HostHelperReplacement {
        HostHelperReplacement(makeAgent: { agent }, terminator: terminator, peers: peers, ownHelperPath: Self.own, launchProblem: { launchProblem }, job: { job }, anotherCopyRuns: { anotherCopyRuns }, endedRecord: endedRecord)
    }

    /// Records each rejecting pid's identity through the replacement, as the
    /// client does at rejection, then recovers.
    private func recover(_ replacement: HostHelperReplacement, kind: HostConnectFailure.Kind = .rejected, peers: Set<pid_t> = [82523], cancellation: HostRecoveryCancellation = HostRecoveryCancellation(), scheduler: ProgressGuardScheduler = .live) async -> Bool? {
        var identities: [pid_t: HostPeerRecord] = [:]
        for pid in peers {
            identities[pid] = replacement.identify(pid)
        }
        let result = AsyncMailbox<Bool>(progressGuard: scheduler)
        replacement.recover(HostConnectFailure(kind: kind, rejectedPeers: peers, rejectedIdentities: identities, lastReason: "x"), cancellation: cancellation) { result.put($0) }
        return await result.next()
    }

    private func enabledAgent() -> FakeHostAgent {
        let agent = FakeHostAgent()
        agent.state = .enabled
        return agent
    }

    @Test func replacesARejectedPeerThenReregisters() async {
        let agent = enabledAgent()
        let terminator = FakeTerminator()
        let seen = AsyncMailbox<String>()
        agent.onUnregister = { seen.put("unregister") }
        terminator.onTerminate = { seen.put("terminate \($0)") }
        #expect(await recover(replacement(agent: agent, terminator: terminator)) == true)
        #expect(await seen.next() == "unregister")
        #expect(await seen.next() == "terminate 82523")
        #expect(agent.unregisterCount == 1)
        #expect(agent.registerCount == 1)
    }

    @Test func aRecoverySlowerThanManyIntervalsStillReportsItsResult() async throws {
        let agent = enabledAgent()
        let terminator = HeldTerminator()
        let manual = ManualProgressGuardScheduler()
        let r = replacement(agent: agent, terminator: terminator)
        let result = Task { await recover(r, scheduler: manual.scheduler) }
        try #require(await terminator.held.next() == 82523)
        #expect(agent.unregisterCount == 1)
        await manual.waitForPendingTimer()
        for _ in 0..<10 { manual.fireTimers() }
        #expect(manual.pendingTimerCount == 1)
        terminator.release()
        #expect(await result.value == true)
        #expect(agent.registerCount == 1)
    }

    @Test func aRecoveryThatNeverCompletesFailsTheWait() async throws {
        let agent = enabledAgent()
        let terminator = HeldTerminator()
        let manual = ManualProgressGuardScheduler()
        let r = replacement(agent: agent, terminator: terminator)
        let result = Task { await recover(r, scheduler: manual.scheduler) }
        try #require(await terminator.held.next() == 82523)
        await manual.waitForPendingTimer()
        for _ in 0..<2 {
            manual.runMainBlocks()
            manual.fireTimers()
        }
        #expect(await result.value == nil)
        #expect(agent.registerCount == 0)
        terminator.release()
    }

    @Test func aPeerThatPassesAtRecoveryIsNeitherBootedOutNorSignalled() async {
        let agent = enabledAgent()
        let terminator = FakeTerminator()
        let peers = FakePeerCheck(paths: [82523: Self.stale], passing: [82523])
        #expect(await recover(replacement(agent: agent, terminator: terminator, peers: peers)) == true)
        #expect(terminator.terminated.isEmpty)
        #expect(agent.unregisterCount == 0)
        #expect(agent.registerCount == 0)
    }

    /// The #0716 case: the helper at this app's own path re-execs late in
    /// the budget. `exec` keeps the pid and start time, and it now passes.
    @Test func anOwnPathHelperThatBecameValidIsNotStopped() async {
        let agent = enabledAgent()
        let terminator = FakeTerminator()
        let peers = FakePeerCheck(paths: [82523: Self.own])
        let r = replacement(agent: agent, terminator: terminator, peers: peers)
        let identity = r.identify(82523)
        peers.setPasses(82523)
        let result = AsyncMailbox<Bool>()
        r.recover(HostConnectFailure(kind: .rejected, rejectedPeers: [82523], rejectedIdentities: identity.map { [82523: $0] } ?? [:], lastReason: "x"), cancellation: HostRecoveryCancellation()) { result.put($0) }
        #expect(await result.next() == true)
        #expect(agent.unregisterCount == 0)
        #expect(terminator.terminated.isEmpty)
        #expect(terminator.notSignalled.isEmpty)
    }

    @Test func aPeerThatBecomesValidAfterTheBootOutIsNotSignalled() async {
        let agent = enabledAgent()
        let terminator = FakeTerminator()
        let peers = FakePeerCheck(paths: [82523: Self.stale])
        agent.onUnregister = { peers.setPasses(82523) }
        #expect(await recover(replacement(agent: agent, terminator: terminator, peers: peers)) == true)
        #expect(terminator.terminated.isEmpty)
        #expect(terminator.notSignalled == [82523])
        #expect(agent.registerCount == 1)
    }

    @Test func aPidThatChangedIdentityBeforeRecoveryIsLeftAlone() async {
        let agent = enabledAgent()
        let terminator = FakeTerminator()
        let peers = FakePeerCheck(paths: [82523: Self.stale])
        let r = replacement(agent: agent, terminator: terminator, peers: peers)
        let identity = r.identify(82523)
        peers.reuse(82523)
        let result = AsyncMailbox<Bool>()
        r.recover(HostConnectFailure(kind: .rejected, rejectedPeers: [82523], rejectedIdentities: identity.map { [82523: $0] } ?? [:], lastReason: "x"), cancellation: HostRecoveryCancellation()) { result.put($0) }
        #expect(await result.next() == true)
        #expect(agent.unregisterCount == 0)
        #expect(terminator.terminated.isEmpty)
    }

    @Test func aPidReusedBeforeSIGTERMIsNotSignalled() async {
        let agent = enabledAgent()
        let terminator = FakeTerminator()
        let peers = FakePeerCheck(paths: [82523: Self.stale])
        agent.onUnregister = { peers.reuse(82523) }
        #expect(await recover(replacement(agent: agent, terminator: terminator, peers: peers)) == true)
        #expect(terminator.terminated.isEmpty)
        #expect(terminator.notSignalled == [82523])
        #expect(agent.registerCount == 1)
    }

    @Test func aPeerWithNoRecordedIdentityIsNeverSignalled() async {
        let agent = enabledAgent()
        let terminator = FakeTerminator()
        let result = AsyncMailbox<Bool>()
        replacement(agent: agent, terminator: terminator).recover(HostConnectFailure(kind: .rejected, rejectedPeers: [82523], lastReason: "x"), cancellation: HostRecoveryCancellation()) { result.put($0) }
        #expect(await result.next() == true)
        #expect(terminator.terminated.isEmpty)
        #expect(terminator.notSignalled.isEmpty)
    }

    @Test func aCancelledRecoveryNeverBootsOut() async {
        let agent = enabledAgent()
        let terminator = FakeTerminator()
        let cancellation = HostRecoveryCancellation()
        cancellation.cancel()
        #expect(await recover(replacement(agent: agent, terminator: terminator), cancellation: cancellation) == true)
        #expect(agent.unregisterCount == 0)
        #expect(terminator.terminated.isEmpty)
    }

    @Test func aRecoveryCancelledAfterTheBootOutSignalsNothingButRegistersAgain() async {
        let agent = enabledAgent()
        let terminator = FakeTerminator()
        let cancellation = HostRecoveryCancellation()
        agent.onUnregister = { cancellation.cancel() }
        #expect(await recover(replacement(agent: agent, terminator: terminator), cancellation: cancellation) == true)
        #expect(terminator.terminated.isEmpty)
        #expect(agent.registerCount == 1)
    }

    @Test func aVersionMismatchNeverBootsOutOrSignals() async {
        let agent = enabledAgent()
        let terminator = FakeTerminator()
        let peers = FakePeerCheck(paths: [82523: Self.stale, 90000: Self.own], passing: [90000])
        #expect(await recover(replacement(agent: agent, terminator: terminator, peers: peers), kind: .versionMismatch) == false)
        #expect(agent.unregisterCount == 0)
        #expect(agent.registerCount == 0)
        #expect(terminator.terminated.isEmpty)
    }

    @Test func unreachableWithAPassingOwnHelperRunningDoesNotBootOut() async {
        let agent = enabledAgent()
        let peers = FakePeerCheck(paths: [90000: Self.own], passing: [90000])
        #expect(await recover(replacement(agent: agent, peers: peers), kind: .unreachable, peers: []) == true)
        #expect(agent.unregisterCount == 0)
    }

    @Test func unreachableWithNoPassingHelperReregisters() async {
        let agent = enabledAgent()
        let peers = FakePeerCheck(paths: [90000: Self.own])
        #expect(await recover(replacement(agent: agent, peers: peers), kind: .unreachable, peers: []) == true)
        #expect(agent.unregisterCount == 1)
        #expect(agent.registerCount == 1)
    }

    /// It may still hold every program (#1110). Not being able to ask
    /// launchd isn't a reason to end them either.
    @Test(arguments: [LaunchdJob.State.running(82523), .unknown])
    func anUnresponsiveRunningHelperIsNeitherBootedOutNorSignalled(job: LaunchdJob.State) async {
        let agent = enabledAgent()
        let terminator = FakeTerminator()
        // Its file was replaced by an update, so it fails the check too.
        let peers = FakePeerCheck(paths: [82523: Self.own])
        #expect(await recover(replacement(agent: agent, terminator: terminator, peers: peers, job: job), kind: .unresponsive, peers: []) == false)
        #expect(agent.unregisterCount == 0)
        #expect(agent.registerCount == 0)
        #expect(terminator.terminated.isEmpty)
        #expect(terminator.notSignalled.isEmpty)
    }

    @Test func aHelperRunningOutsideItsJobIsNotReplacedForSilence() async {
        let agent = enabledAgent()
        let peers = FakePeerCheck(paths: [82523: Self.own])
        #expect(await recover(replacement(agent: agent, peers: peers, job: .notRunning), kind: .unresponsive, peers: []) == false)
        #expect(agent.unregisterCount == 0)
    }

    @Test func anUnresponsiveServiceWithNoProcessIsRegisteredAgain() async {
        let agent = enabledAgent()
        let terminator = FakeTerminator()
        #expect(await recover(replacement(agent: agent, terminator: terminator, peers: FakePeerCheck(), job: .notRunning), kind: .unresponsive, peers: []) == true)
        #expect(agent.registerCount == 1)
        #expect(terminator.terminated.isEmpty)
    }

    // MARK: - Batty's own helper with programs in it (#1122)

    @Test(arguments: [Self.own, Self.stale])
    func ourHelperWithProgramsIsNeverEnded(path: String) async {
        let agent = enabledAgent()
        let terminator = FakeTerminator()
        let peers = FakePeerCheck(paths: [82523: path], ours: [82523], children: [82523: 3])
        let r = replacement(agent: agent, terminator: terminator, peers: peers, job: .running(82523))
        #expect(await recover(r) == false)
        #expect(agent.unregisterCount == 0)
        #expect(agent.registerCount == 0)
        #expect(terminator.terminated.isEmpty)
        #expect(terminator.notSignalled.isEmpty)
        #expect(!r.replacesAtOnce(HostConnectFailure(kind: .rejected, rejectedPeers: [82523], lastReason: "x")))
    }

    /// A build without a team can't tell its own by the signature, but there
    /// every helper passes.
    @Test func aPassingJobWithProgramsIsNotBootedOut() async {
        let agent = enabledAgent()
        let peers = FakePeerCheck(paths: [90000: "/elsewhere/BattyHost"], passing: [90000], children: [90000: 2])
        #expect(await recover(replacement(agent: agent, peers: peers, job: .running(90000)), kind: .unreachable, peers: []) == false)
        #expect(agent.unregisterCount == 0)
    }

    @Test func ourHelperWithoutProgramsIsReplaced() async {
        let agent = enabledAgent()
        let terminator = FakeTerminator()
        let peers = FakePeerCheck(paths: [82523: Self.stale], ours: [82523])
        let r = replacement(agent: agent, terminator: terminator, peers: peers, job: .running(82523))
        #expect(r.replacesAtOnce(HostConnectFailure(kind: .rejected, rejectedPeers: [82523], lastReason: "x")))
        #expect(await recover(r) == true)
        #expect(terminator.terminated == [82523])
        #expect(agent.registerCount == 1)
    }

    @Test func aForeignHelperWithProgramsIsEndedAndRecorded() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "ended-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let record = HostEndedRecord(directory: folder)
        let agent = enabledAgent()
        let recordedFirst = AsyncMailbox<Bool>()
        agent.onUnregister = { recordedFirst.put(FileManager.default.fileExists(atPath: record.url.path)) }
        let terminator = FakeTerminator()
        let peers = FakePeerCheck(paths: [82523: Self.stale], children: [82523: 3])
        #expect(await recover(replacement(agent: agent, terminator: terminator, peers: peers, job: .running(82523), endedRecord: record)) == true)
        #expect(terminator.terminated == [82523])
        #expect(await recordedFirst.next() == true)
        let entries = record.take()
        #expect(entries.map(\.reason) == [.untrusted])
        #expect(entries.map(\.terminals) == [3])
    }

    /// Unregistering ends the running job as well, whoever was rejected.
    @Test func theRunningJobIsNotBootedOutWhileItHoldsPrograms() async {
        let agent = enabledAgent()
        let terminator = FakeTerminator()
        let peers = FakePeerCheck(paths: [82523: Self.stale, 90000: "/moved/BattyHost"], ours: [90000], children: [90000: 1])
        let r = replacement(agent: agent, terminator: terminator, peers: peers, job: .running(90000))
        #expect(await recover(r) == false)
        #expect(await recover(r, kind: .unreachable, peers: []) == false)
        #expect(agent.unregisterCount == 0)
        #expect(terminator.terminated.isEmpty)
    }

    @Test func aJobThatCannotBeLookedUpIsNotBootedOut() async {
        let agent = enabledAgent()
        #expect(await recover(replacement(agent: agent, job: .unknown)) == false)
        #expect(agent.unregisterCount == 0)
    }

    private func patience(peers: FakePeerCheck, kind: HostConnectFailure.Kind = .rejected, anotherCopyRuns: Bool = false, launchProblem: String? = nil) -> TimeInterval {
        replacement(agent: enabledAgent(), peers: peers, launchProblem: launchProblem, anotherCopyRuns: anotherCopyRuns)
            .patience(for: HostConnectFailure(kind: kind, rejectedPeers: [82523], lastReason: "x"))
    }

    private static let waitingToSwitch = FakePeerCheck(paths: [82523: own], ours: [82523], children: [82523: 1])

    @Test func ourHelperWithProgramsGetsExtraPatience() {
        #expect(patience(peers: Self.waitingToSwitch) == 40)
        #expect(patience(peers: Self.waitingToSwitch, kind: .unresponsive) == 0)
        #expect(patience(peers: FakePeerCheck(paths: [82523: Self.own], ours: [82523])) == 0)
        #expect(patience(peers: FakePeerCheck(paths: [82523: Self.own], children: [82523: 1])) == 0)
    }

    @Test func noExtraPatienceWithAnotherCopyOpen() {
        #expect(patience(peers: Self.waitingToSwitch, anotherCopyRuns: true) == 0)
    }

    @Test func noExtraPatienceWhenOurHelperCannotStart() {
        #expect(patience(peers: Self.waitingToSwitch, launchProblem: "missing") == 0)
    }

    private func endForUser(_ replacement: HostHelperReplacement) async {
        let done = AsyncMailbox<Bool>()
        replacement.endForUser { done.put(true) }
        #expect(await done.next() == true)
    }

    /// Also Batty's own, with programs in it: the user has just said so.
    @Test func endForUserSignalsOnlyTheJob() async {
        let agent = enabledAgent()
        let terminator = FakeTerminator()
        let peers = FakePeerCheck(paths: [82523: Self.stale, 90000: Self.own], ours: [90000], children: [90000: 5])
        await endForUser(replacement(agent: agent, terminator: terminator, peers: peers, job: .running(90000)))
        #expect(terminator.terminated == [90000])
        #expect(agent.registerCount == 1)
        #expect(agent.unregisterCount == 0)
        let others = FakeTerminator()
        await endForUser(replacement(agent: agent, terminator: others, peers: FakePeerCheck(paths: [90000: "/usr/bin/other"]), job: .running(90000)))
        await endForUser(replacement(agent: agent, terminator: others, peers: peers, job: .unknown))
        #expect(others.terminated.isEmpty)
        #expect(others.notSignalled.isEmpty)
    }

    @Test func endForUserSkipsAReusedPid() async throws {
        let agent = enabledAgent()
        let terminator = CapturingTerminator()
        let peers = FakePeerCheck(paths: [90000: Self.own])
        let done = AsyncMailbox<Bool>()
        replacement(agent: agent, terminator: terminator, peers: peers, job: .running(90000)).endForUser { done.put(true) }
        let request = try #require(await terminator.requests.next())
        #expect(request.stillTarget())
        peers.reuse(90000)
        #expect(!request.stillTarget())
        request.completion()
        #expect(await done.next() == true)
    }

    /// This process isn't Batty, so the live one must not find the helper
    /// that the user's terminals run in.
    @Test func aTestRunnerNeverFindsARealHelper() {
        #expect(HostHelperReplacement.live().locateRejectingHelper() == nil)
        #expect(HostHelperReplacement.live().jobHoldsPrograms())
        #expect(HostHelperReplacement.live().runningJob == .unknown)
    }

    @Test func programsInTheJobAreSeenFromOutside() {
        let agent = enabledAgent()
        let peers = FakePeerCheck(paths: [1: Self.own, 2: Self.own], children: [1: 1])
        func holds(_ job: LaunchdJob.State) -> Bool { replacement(agent: agent, peers: peers, job: job).jobHoldsPrograms() }
        #expect(holds(.running(1)))
        #expect(!holds(.running(2)))
        #expect(!holds(.notRunning))
        #expect(holds(.unknown))
    }

    @Test func needsApprovalDoesNotReplace() async {
        let agent = FakeHostAgent()
        agent.state = .requiresApproval
        let terminator = FakeTerminator()
        #expect(await recover(replacement(agent: agent, terminator: terminator)) == false)
        #expect(agent.unregisterCount == 0)
        #expect(terminator.terminated.isEmpty)
    }

    @Test func unlaunchableOwnHelperDoesNotReplace() async {
        let agent = enabledAgent()
        let terminator = FakeTerminator()
        #expect(await recover(replacement(agent: agent, terminator: terminator, launchProblem: "not executable")) == false)
        #expect(agent.unregisterCount == 0)
        #expect(agent.registerCount == 0)
        #expect(terminator.terminated.isEmpty)
    }

    @Test func onlyBattyHostProcessesAreSignalled() async {
        let agent = enabledAgent()
        let terminator = FakeTerminator()
        let peers = FakePeerCheck(paths: [82523: "/usr/bin/somethingElse", 82524: Self.stale])
        #expect(await recover(replacement(agent: agent, terminator: terminator, peers: peers), peers: [82523, 82524]) == true)
        #expect(terminator.terminated == [82524])
    }

    @Test func noAgentInTheBundleDoesNotReplace() async {
        let agent = enabledAgent()
        agent.isEmbedded = false
        #expect(await recover(replacement(agent: agent)) == false)
        #expect(agent.unregisterCount == 0)
    }

    @Test func onlyAForeignBattyHostIsReplacedAtOnce() {
        let agent = enabledAgent()
        let peers = FakePeerCheck(paths: [1: Self.own, 2: Self.stale])
        let r = replacement(agent: agent, peers: peers)
        func failure(_ kind: HostConnectFailure.Kind, _ pids: Set<pid_t>) -> HostConnectFailure {
            HostConnectFailure(kind: kind, rejectedPeers: pids, lastReason: "x")
        }
        #expect(r.replacesAtOnce(failure(.rejected, [2])))
        // This app's own helper path: a #0716 re-exec may still be under way.
        #expect(!r.replacesAtOnce(failure(.rejected, [1])))
        #expect(!r.replacesAtOnce(failure(.rejected, [1, 2])))
        #expect(!r.replacesAtOnce(failure(.rejected, [3])))
        #expect(!r.replacesAtOnce(failure(.rejected, [])))
        #expect(!r.replacesAtOnce(failure(.unreachable, [])))
    }

    @Test func locatesOnlyAFailingBattyHost() {
        let agent = enabledAgent()
        let peers = FakePeerCheck(paths: [1: Self.stale, 2: "/usr/bin/other", 3: Self.own], passing: [3])
        func locate(_ pid: pid_t?) -> pid_t? {
            HostHelperReplacement(makeAgent: { agent }, terminator: FakeTerminator(), peers: peers, ownHelperPath: Self.own, launchProblem: { nil }, job: { pid.map { .running($0) } ?? .notRunning }).locateRejectingHelper()
        }
        #expect(locate(1) == 1)
        #expect(locate(2) == nil)
        #expect(locate(3) == nil)
        #expect(locate(nil) == nil)
        #expect(locate(99) == nil)
    }

    @Test func launchProblemNamesAMissingHelper() {
        #expect(HostHelperReplacement.launchProblem(path: "/nonexistent/BattyHost", requirement: nil) != nil)
        #expect(HostHelperReplacement.launchProblem(path: "/bin/ls", requirement: nil) == nil)
        #expect(HostHelperReplacement.launchProblem(path: "/bin/ls", requirement: "anchor apple generic and certificate leaf[subject.OU] = \"XXXXXXXXXX\"") != nil)
    }
}

nonisolated struct HostPeerIdentityTests {
    @Test func describesThisProcess() {
        let path = HostPeerIdentity.path(pid: getpid())
        #expect(path.map { FileManager.default.fileExists(atPath: $0) } == true)
        let line = HostPeerIdentity.describe(pid: getpid())
        #expect(line.hasPrefix("pid=\(getpid()) path=\(path ?? "")"))
    }

    @Test func liveCheckRecordsThisProcessWithAStartTime() {
        let check = LiveHostPeerCheck(requirement: nil)
        let record = check.record(pid: getpid())
        #expect(record?.path == HostPeerIdentity.path(pid: getpid()))
        #expect((record?.startTime ?? 0) > 0)
        #expect(check.record(pid: getpid()) == record)
        let running = check.pids(runningAt: record?.path ?? "/nonexistent")
        #expect(running.contains(getpid()))
    }

    @Test func liveCheckCountsChildren() throws {
        let fixture = ChildProcessFixture()
        defer { fixture.killAndReapAll() }
        let check = LiveHostPeerCheck(requirement: nil)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/cat")
        ChildLifetime.hold(process)
        try fixture.run(process)
        #expect(check.childCount(pid: process.processIdentifier) == 0)
        #expect(!check.holdsPrograms(pid: process.processIdentifier))
        #expect(check.holdsPrograms(pid: getpid()))
    }

    /// A helper whose children can't be listed may hold programs.
    @Test func aFailedChildListCountsAsHoldingPrograms() {
        let failing = LiveHostPeerCheck(requirement: nil) { _, _, _ in
            errno = ENOMEM
            return 0
        }
        #expect(failing.childCount(pid: getpid()) == nil)
        #expect(failing.isProtected(pid: getpid()))
        // What libproc itself does with a buffer it can't fill.
        let tooSmall = LiveHostPeerCheck(requirement: nil) { pid, buffer, _ in proc_listchildpids(pid, buffer, 2) }
        #expect(tooSmall.childCount(pid: getpid()) == nil)
    }

    /// Apple's own programs have no team.
    @Test func aProgramWithoutATeamIsNotOurs() throws {
        let fixture = ChildProcessFixture()
        defer { fixture.killAndReapAll() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/cat")
        ChildLifetime.hold(process)
        try fixture.run(process)
        for team in ["TEAM123456", "", nil] {
            #expect(!LiveHostPeerCheck(requirement: nil, team: team).isOurs(pid: process.processIdentifier))
        }
    }
}

/// Records each signal and forwards it to the real process.
nonisolated final class SignalLog: @unchecked Sendable {
    private let lock = NSLock()
    private var sent: [Int32] = []

    var signals: [Int32] { lock.withLock { sent } }

    func send(_ pid: pid_t, _ signal: Int32) -> Int32 {
        lock.withLock { sent.append(signal) }
        return HostProcessTerminator.send(pid, signal)
    }
}

nonisolated final class AnswerSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [Bool]

    init(_ answers: [Bool]) {
        self.answers = answers
    }

    func next() -> Bool {
        lock.withLock { answers.count > 1 ? answers.removeFirst() : answers[0] }
    }
}

nonisolated struct HostProcessTerminatorTests {
    private func spawn(_ script: String, fixture: ChildProcessFixture) throws -> (Process, AsyncMailbox<Int32>, Pipe) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "\(script); \(ChildLifetime.holdCommand)"]
        ChildLifetime.hold(process)
        let ready = Pipe()
        process.standardOutput = ready
        let exits = AsyncMailbox<Int32>()
        process.terminationHandler = { exits.put($0.terminationStatus) }
        try fixture.run(process)
        return (process, exits, ready)
    }

    @Test func sigtermThatEndsTheProcessCompletesWithoutKill() async throws {
        let fixture = ChildProcessFixture()
        defer { fixture.killAndReapAll() }
        let (process, exits, ready) = try spawn("echo ready", fixture: fixture)
        #expect(await ChildProcessReadiness.waitForData(on: ready))
        let clock = TestClock()
        let done = AsyncMailbox<Bool>()
        HostProcessTerminator(clock: clock).terminate(pid: process.processIdentifier, stillTarget: { true }) { done.put(true) }
        #expect(await done.next() == true)
        #expect(await exits.next() == SIGTERM)
    }

    @Test func sigkillAfterTheGraceWhenSIGTERMIsIgnored() async throws {
        let fixture = ChildProcessFixture()
        defer { fixture.killAndReapAll() }
        let (process, exits, ready) = try spawn("trap '' TERM; echo ready", fixture: fixture)
        #expect(await ChildProcessReadiness.waitForData(on: ready))
        let clock = TestClock()
        let done = AsyncMailbox<Bool>()
        HostProcessTerminator(clock: clock).terminate(pid: process.processIdentifier, stillTarget: { true }) { done.put(true) }
        #expect(await clock.waitForSleepers(1))
        #expect(done.buffered.isEmpty)
        #expect(await clock.advance(by: .seconds(3)) == 1)
        #expect(await done.next() == true)
        #expect(await exits.next() == SIGKILL)
    }

    @Test func notSignalledWhenNoLongerTheTargetBeforeSIGTERM() async throws {
        let fixture = ChildProcessFixture()
        defer { fixture.killAndReapAll() }
        let (process, _, ready) = try spawn("echo ready", fixture: fixture)
        #expect(await ChildProcessReadiness.waitForData(on: ready))
        let log = SignalLog()
        let done = AsyncMailbox<Bool>()
        HostProcessTerminator(clock: TestClock(), signal: { log.send($0, $1) }).terminate(pid: process.processIdentifier, stillTarget: { false }) { done.put(true) }
        #expect(await done.next() == true)
        #expect(log.signals == [0])
        #expect(process.isRunning)
    }

    @Test func notKilledWhenNoLongerTheTargetBeforeSIGKILL() async throws {
        let fixture = ChildProcessFixture()
        defer { fixture.killAndReapAll() }
        let (process, _, ready) = try spawn("trap '' TERM; echo ready", fixture: fixture)
        #expect(await ChildProcessReadiness.waitForData(on: ready))
        let clock = TestClock()
        let log = SignalLog()
        let answers = AnswerSequence([true, false])
        let done = AsyncMailbox<Bool>()
        HostProcessTerminator(clock: clock, signal: { log.send($0, $1) }).terminate(pid: process.processIdentifier, stillTarget: { answers.next() }) { done.put(true) }
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: .seconds(3)) == 1)
        #expect(await done.next() == true)
        #expect(log.signals == [0, SIGTERM, 0])
        #expect(process.isRunning)
    }
}

nonisolated struct LaunchdJobTests {
    private static let running = """
    gui/501/co.sstools.Batty.beta.host = {
    \tactive count = 1
    \tpath = /Applications/Batty Beta.app/Contents/Library/LaunchAgents/co.sstools.Batty.beta.host.plist
    \tstate = running
    \tprogram = /Applications/Batty Beta.app/Contents/Resources/bin/BattyHost
    \tendpoints = {
    \t\t"co.sstools.Batty.beta.host.xpc" = {
    \t\t\tport = 0x1234
    \t\t\tpid = 999
    \t\t}
    \t}
    \tspawn type = interactive (4)
    \tpid = 82523
    \timmediate reason = ipc (mach)
    }
    """

    @Test func parsesTheTopLevelPid() {
        #expect(LaunchdJob.pid(fromPrint: Self.running) == 82523)
    }

    @Test func noPidWhenTheJobIsNotRunning() {
        let stopped = Self.running.replacingOccurrences(of: "\tpid = 82523\n", with: "")
        #expect(LaunchdJob.pid(fromPrint: stopped) == nil)
    }

    @Test func ignoresIndentedPidLines() {
        #expect(LaunchdJob.pid(fromPrint: "job = {\n\t\tpid = 5\n\t\t\tpid = 6\n}\n") == nil)
    }

    @Test func notRunningOnlyWhenLaunchdSaysSo() {
        #expect(LaunchdJob.state(fromPrint: Self.running, exitStatus: 0) == .running(82523))
        let stopped = Self.running.replacingOccurrences(of: "\tpid = 82523\n", with: "").replacingOccurrences(of: "state = running", with: "state = not running")
        #expect(LaunchdJob.state(fromPrint: stopped, exitStatus: 0) == .notRunning)
        #expect(LaunchdJob.state(fromPrint: "", exitStatus: 113) == .notRunning)
        #expect(LaunchdJob.state(fromPrint: "", exitStatus: 0) == .unknown)
        #expect(LaunchdJob.state(fromPrint: "", exitStatus: 1) == .unknown)
        #expect(LaunchdJob.state(fromPrint: stopped, exitStatus: 15) == .unknown)
    }

    @Test func nilForEmptyOrErrorOutput() {
        #expect(LaunchdJob.pid(fromPrint: "") == nil)
        #expect(LaunchdJob.pid(fromPrint: "Could not find service \"co.sstools.Batty.beta.host\" in domain for user gui: 501\n") == nil)
    }
}
