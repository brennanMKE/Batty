// ProcessFollowByNameTests.swift

@testable import BattyHostTestSupport
import Foundation
import OSLog
import Security
import Testing
@testable import BattyKit
@testable import BattySystemSupport
@testable import BattyKitTestSupport

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "ProcessFollowByNameTests")

/// Follow-by-name (mode C) of `ProcessStatusPaneContent`, driven through the
/// `nameResolver` and `coreMetricsProvider` seams and a `TestClock`. No
/// real time passes in any test here except the real-process tests, which
/// wait on nothing but process exit they forced themselves. Those are
/// `nonisolated`, so blocking on a child's exit never stalls the main actor.
@Suite(.auditsSignals)
@MainActor
struct ProcessFollowByNameTests {

    /// A scripted process table: which pids are alive (with their cumulative
    /// CPU ticks) and what the name resolver returns.
    final class World {
        var alive: [pid_t: UInt64] = [:]
        var resolves: pid_t?
        /// The process-table walk fails, so the resolver answers `.unknown`.
        var walkFails = false
        var resolverCalls = 0
        var identities: [pid_t: ProcessInspector.ListedIdentity] = [:]
        var resolvedNames: [String] = []
        var denied = false

        func metrics(_ pid: pid_t) -> Result<ProcessInspector.CoreMetrics, ProcessInspector.SampleFailure> {
            guard let ticks = alive[pid] else { return .failure(.processNotFound) }
            return .success(ProcessInspector.CoreMetrics(
                residentBytes: 1_000, physFootprintBytes: 2_000, threadCount: 3, openFileCount: 4,
                cpuTicksUser: ticks, cpuTicksSystem: 0
            ))
        }

        func identity(_ pid: pid_t) -> ProcessInspector.ListedIdentity? { identities[pid] }

        func lookup() -> ProcessInspector.NameLookup {
            walkFails ? .unknown : resolves.map(ProcessInspector.NameLookup.found) ?? .notRunning
        }
    }

    private func makeContent(world: World, name: String = "app", clock: SchedulingClock = TestClock()) -> ProcessStatusPaneContent {
        ProcessStatusPaneContent(
            target: .followingName(name),
            tabLookup: { _ in nil },
            coreMetricsProvider: { world.metrics($0) },
            clock: clock,
            nameResolver: { requested in
                world.resolverCalls += 1
                #expect(requested == name)
                return world.lookup()
            },
            identityReader: { world.identity($0) }
        )
    }

    /// One virtual tick: fires the pending sleeper, then awaits the loop
    /// re-registering, which only happens after `performSample()` returned.
    private func tick(_ clock: TestClock) async {
        await clock.advance(by: .seconds(1))
        #expect(await clock.waitForSleepers(1))
    }

    @Test func noMatchAtSetUpIsWaitingNotNoSelectionAndKeepsSampling() {
        let world = World()
        let content = makeContent(world: world)
        content.setUp(visible: true)
        #expect(content.runState == .waiting)
        #expect(content.hasNoSelection == false)
        #expect(content.isSamplingTaskAlive)
        #expect(content.snapshot == nil)
        #expect(world.resolverCalls == 1)
    }

    @Test func resolvedPidIsSampledAsRunning() {
        let world = World()
        world.alive = [501: 10]
        world.resolves = 501
        let content = makeContent(world: world)
        content.setUp(visible: true)
        #expect(content.runState == .running)
        #expect(content.snapshot?.pid == 501)
        #expect(content.target == .followingName("app"))
        #expect(content.followedPid == 501)
    }

    @Test func lossOfTheFollowedPidWaitsKeepsTheSnapshotAndTheTask() {
        let world = World()
        world.alive = [501: 10]
        world.resolves = 501
        let content = makeContent(world: world)
        content.setUp(visible: true)
        let lastSnapshot = content.snapshot
        #expect(lastSnapshot?.pid == 501)

        world.alive = [:]
        world.resolves = nil
        content.sampleNowForTesting()

        #expect(content.runState == .waiting)
        #expect(content.snapshot == lastSnapshot)
        #expect(content.hasNoSelection == false)
        #expect(content.isSamplingTaskAlive)
        #expect(content.followedPid == nil)
    }

    @Test func successiveReplacementsAreEachPickedUp() {
        let world = World()
        world.alive = [501: 10]
        world.resolves = 501
        let content = makeContent(world: world)
        content.setUp(visible: true)

        world.alive = [:]
        content.sampleNowForTesting()
        #expect(content.runState == .waiting)

        world.alive = [502: 20]
        world.resolves = 502
        content.sampleNowForTesting()
        #expect(content.runState == .running)
        #expect(content.snapshot?.pid == 502)
        #expect(content.followedPid == 502)

        world.alive = [:]
        world.resolves = nil
        content.sampleNowForTesting()
        #expect(content.runState == .waiting)
        #expect(content.snapshot?.pid == 502)

        world.alive = [503: 30]
        world.resolves = 503
        content.sampleNowForTesting()
        #expect(content.runState == .running)
        #expect(content.snapshot?.pid == 503)
        #expect(content.isSamplingTaskAlive)
    }

    @Test func aReplacementResetsLoadedDisclosures() async {
        let world = World()
        world.alive = [501: 10]
        world.resolves = 501
        let content = makeContent(world: world)
        content.setUp(visible: true)
        #expect(content.openFilesState == .notLoaded)
        await content.loadOpenFiles()
        await content.loadChildProcesses()
        #expect(content.openFilesState != .notLoaded)
        #expect(content.childProcessesState != .notLoaded)

        world.alive = [:]
        content.sampleNowForTesting()
        world.alive = [502: 20]
        world.resolves = 502
        content.sampleNowForTesting()

        #expect(content.snapshot?.pid == 502)
        #expect(content.openFilesState == .notLoaded)
        #expect(content.childProcessesState == .notLoaded)
    }

    @Test func resolverRunsOncePerWaitingTickAndNeverWhileAPidIsHeld() {
        let world = World()
        let content = makeContent(world: world)
        content.setUp(visible: true)
        #expect(world.resolverCalls == 1)
        content.sampleNowForTesting()
        content.sampleNowForTesting()
        #expect(world.resolverCalls == 3)

        world.alive = [501: 10]
        world.resolves = 501
        content.sampleNowForTesting()
        #expect(world.resolverCalls == 4)
        #expect(content.runState == .running)

        for _ in 0..<5 { content.sampleNowForTesting() }
        #expect(world.resolverCalls == 4, "a live followed pid must not trigger enumeration")

        world.alive = [:]
        world.resolves = nil
        content.sampleNowForTesting()
        #expect(world.resolverCalls == 5, "the tick that discovers the loss re-enumerates once")
        content.sampleNowForTesting()
        #expect(world.resolverCalls == 6)
    }

    @Test func theResolverIsDrivenByTheClockTickByTick() async {
        let clock = TestClock()
        let world = World()
        let content = makeContent(world: world, clock: clock)
        content.setUp(visible: true)
        #expect(await clock.waitForSleepers(1))
        #expect(content.runState == .waiting)

        world.alive = [501: 10]
        world.resolves = 501
        await tick(clock)
        #expect(content.runState == .running)
        #expect(content.snapshot?.pid == 501)

        world.alive = [:]
        world.resolves = nil
        await tick(clock)
        #expect(content.runState == .waiting)
        #expect(content.snapshot?.pid == 501)

        world.alive = [502: 20]
        world.resolves = 502
        await tick(clock)
        await tick(clock)
        #expect(content.runState == .running)
        #expect(content.snapshot?.pid == 502)
        content.tearDown()
    }

    @Test func theCPUBaselineIsResetWhenTheFollowedProcessIsLost() async {
        let clock = TestClock()
        let world = World()
        world.alive = [501: 1_000_000_000]
        world.resolves = 501
        let content = makeContent(world: world, clock: clock)
        content.setUp(visible: true)
        #expect(await clock.waitForSleepers(1))
        #expect(content.snapshot?.cpuPercent == nil, "first sample has no baseline")

        world.alive = [501: 5_000_000_000]
        await tick(clock)
        #expect(content.snapshot?.cpuPercent != nil, "second sample deltas against the first")

        world.alive = [:]
        world.resolves = nil
        await tick(clock)
        #expect(content.runState == .waiting)

        world.alive = [501: 9_000_000_000]
        world.resolves = 501
        await tick(clock)
        #expect(content.runState == .running)
        #expect(content.snapshot?.cpuPercent == nil, "a reconnect starts a fresh baseline")
        content.tearDown()
    }

    @Test func aHiddenWaitingPaneDoesNoPeriodicWorkAndResumesOnShow() async {
        let clock = TestClock()
        let world = World()
        let content = makeContent(world: world, clock: clock)
        content.setUp(visible: true)
        #expect(await clock.waitForSleepers(1))
        #expect(content.runState == .waiting)
        let callsBeforeHide = world.resolverCalls

        content.setVisible(false)
        #expect(clock.pendingCount == 0)
        #expect(content.isSamplingTaskAlive == false)
        await clock.advance(by: .seconds(30))
        #expect(world.resolverCalls == callsBeforeHide)
        #expect(content.target == .followingName("app"))

        world.alive = [501: 10]
        world.resolves = 501
        content.setVisible(true)
        #expect(content.runState == .running)
        #expect(content.snapshot?.pid == 501)
        #expect(content.isSamplingTaskAlive)
        content.tearDown()
    }

    @Test func stopFollowingWithAResolvedPidPinsIt() {
        let world = World()
        world.alive = [501: 10]
        world.resolves = 501
        let content = makeContent(world: world)
        content.setUp(visible: true)

        content.stopFollowingName()

        #expect(content.target == .pinned(501))
        #expect(content.followedPid == nil)
        #expect(content.snapshot?.pid == 501)
        #expect(content.runState == .running)
    }

    @Test func stopFollowingWhileWaitingClearsTheTarget() {
        let world = World()
        let content = makeContent(world: world)
        content.setUp(visible: true)

        content.stopFollowingName()

        #expect(content.target == nil)
        #expect(content.hasNoSelection)
    }

    @Test func stopFollowingIsANoOpForOtherTargets() {
        let content = ProcessStatusPaneContent(target: .pinned(getpid()), tabLookup: { _ in nil }, clock: TestClock())
        content.setUp(visible: true)
        content.stopFollowingName()
        #expect(content.target == .pinned(getpid()))
        content.tearDown()
    }

    @Test func retargetingAwayClearsTheFollowedPid() {
        let world = World()
        world.alive = [501: 10, 777: 10]
        world.resolves = 501
        let content = makeContent(world: world)
        content.setUp(visible: true)
        #expect(content.followedPid == 501)

        content.retarget(to: .pinned(777))

        #expect(content.followedPid == nil)
        #expect(content.snapshot?.pid == 777)
        #expect(content.target == .pinned(777))
    }

    @Test func aPinnedTargetStillTombstonesWithTheNameResolverPresent() {
        let world = World()
        world.resolves = 999
        let content = ProcessStatusPaneContent(
            target: .pinned(501),
            tabLookup: { _ in nil },
            coreMetricsProvider: { world.metrics($0) },
            clock: TestClock(),
            nameResolver: { _ in world.resolverCalls += 1; return world.lookup() },
            identityReader: { world.identity($0) }
        )
        content.setUp(visible: true)
        #expect(content.runState == .exited)
        #expect(content.isSamplingTaskAlive == false)
        #expect(world.resolverCalls == 0)
        content.tearDown()
    }

    /// The identity at the resolved pid is scripted: an unscripted read hits
    /// the host's real pid 501, which a loaded host may have reused (#0909).
    @Test(arguments: [nil, "app"] as [String?])
    func permissionDeniedKeepsTheFollowedPid(listedName: String?) {
        let world = World()
        world.denied = true
        world.resolves = 501
        world.identities[501] = listedName.map { identity($0) }
        let content = makePermissionDeniedContent(world: world)
        world.alive = [501: 10]
        content.setUp(visible: true)
        #expect(content.runState == .permissionDenied)
        #expect(content.followedPid == 501)

        world.denied = false
        content.sampleNowForTesting()
        #expect(content.runState == .running)
        #expect(world.resolverCalls == 1)
        content.tearDown()
    }

    @Test func permissionDeniedWithTheResolvedPidListedUnderAnotherNameWaits() {
        let world = World()
        world.denied = true
        world.resolves = 501
        world.identities[501] = identity("other")
        let content = makePermissionDeniedContent(world: world)
        world.alive = [501: 10]
        content.setUp(visible: true)
        #expect(content.runState == .waiting)
        #expect(content.followedPid == nil)

        world.denied = false
        content.sampleNowForTesting()
        #expect(content.runState == .waiting)
        #expect(world.resolverCalls == 2)
        content.tearDown()
    }

    private func makePermissionDeniedContent(world: World) -> ProcessStatusPaneContent {
        ProcessStatusPaneContent(
            target: .followingName("app"),
            tabLookup: { _ in nil },
            coreMetricsProvider: { pid in world.denied ? .failure(.permissionDenied) : world.metrics(pid) },
            clock: TestClock(),
            nameResolver: { _ in world.resolverCalls += 1; return world.lookup() },
            identityReader: { world.identity($0) }
        )
    }

    // MARK: - #0498

    private func identity(_ name: String = "app", start: UInt64 = 100) -> ProcessInspector.ListedIdentity {
        ProcessInspector.ListedIdentity(name: name, startSeconds: start, startMicroseconds: 7)
    }

    @Test func listedNameSurvivesExitAndRetargetingFromExitedResumesSampling() {
        let world = World()
        world.alive = [601: 10]
        world.identities = [601: identity("Zed")]
        world.resolves = 602
        let content = ProcessStatusPaneContent(
            target: .pinned(601),
            tabLookup: { _ in nil },
            coreMetricsProvider: { world.metrics($0) },
            nameResolver: { _ in world.resolverCalls += 1; return world.lookup() },
            identityReader: { world.identity($0) }
        )
        content.setUp(visible: true)
        #expect(content.snapshot?.listedName == "Zed")

        world.alive = [:]
        content.sampleNowForTesting()
        #expect(content.runState == .exited)
        #expect(content.isSamplingTaskAlive == false)
        #expect(content.snapshot?.listedName == "Zed")

        world.alive = [602: 5]
        world.identities[602] = identity("Zed", start: 200)
        content.retarget(to: .followingName("Zed"))
        #expect(content.isSamplingTaskAlive)
        #expect(content.runState == .running)
        #expect(content.snapshot?.pid == 602)
        #expect(content.snapshot?.listedName == "Zed")
        content.tearDown()
    }

    @Test func aSuccessorThatAlreadyExistsIsShownInTheSameTickWithoutWaiting() {
        final class Box { var content: ProcessStatusPaneContent?; var states: [ProcessStatusPaneContent.RunState] = [] }
        let box = Box()
        let world = World()
        world.alive = [501: 10]
        world.resolves = 501
        let content = ProcessStatusPaneContent(
            target: .followingName("app"),
            tabLookup: { _ in nil },
            coreMetricsProvider: { pid in
                if let state = box.content?.runState { box.states.append(state) }
                return world.metrics(pid)
            },
            nameResolver: { _ in
                if let state = box.content?.runState { box.states.append(state) }
                world.resolverCalls += 1
                return world.lookup()
            },
            identityReader: { world.identity($0) }
        )
        box.content = content
        content.setUp(visible: true)
        #expect(world.resolverCalls == 1)
        box.states = []

        world.alive = [502: 20]
        world.resolves = 502
        content.sampleNowForTesting()

        #expect(content.runState == .running)
        #expect(content.snapshot?.pid == 502)
        #expect(content.followedPid == 502)
        #expect(world.resolverCalls == 2)
        #expect(box.states == [.running, .running, .running], "lost sample, resolver and successor sample all saw .running; .waiting was never written first")
    }

    @Test func aReusedPidSuccessorIsSampledWithoutAnotherEnumeration() {
        let world = World()
        world.alive = [501: 10, 502: 20]
        world.identities = [501: identity(start: 100), 502: identity(start: 300)]
        world.resolves = 501
        let content = makeContent(world: world)
        content.setUp(visible: true)

        world.identities[501] = identity(start: 999)
        world.alive = [:]
        world.resolves = 502
        content.sampleNowForTesting()
        #expect(world.resolverCalls == 2, "the successor's own loss must not enumerate again in the same tick")
        #expect(content.runState == .waiting)
    }

    @Test func anUnreadableIdentityForTheHeldPidSkipsTheCheckAndKeepsSampling() {
        let world = World()
        world.alive = [501: 10]
        world.identities = [501: identity()]
        world.resolves = 501
        let content = makeContent(world: world)
        content.setUp(visible: true)

        world.identities[501] = nil
        content.sampleNowForTesting()
        content.sampleNowForTesting()
        #expect(world.resolverCalls == 1)
        #expect(content.runState == .running)
        #expect(content.snapshot?.pid == 501)
    }

    @Test func aResolvedPidListedUnderAnotherNameIsAMiss() {
        let world = World()
        world.alive = [501: 10]
        world.identities = [501: identity("different")]
        world.resolves = 501
        let content = makeContent(world: world)
        content.setUp(visible: true)
        #expect(content.runState == .waiting)
        #expect(content.followedPid == nil)
    }

    @Test func aResolvedSuccessorThatIsAlreadyGoneEndsWaitingWithoutLooping() {
        let world = World()
        world.alive = [501: 10]
        world.resolves = 501
        let content = makeContent(world: world)
        content.setUp(visible: true)

        world.alive = [:]
        world.resolves = 502
        content.sampleNowForTesting()

        #expect(content.runState == .waiting)
        #expect(content.followedPid == nil)
        #expect(world.resolverCalls == 2)
    }

    @Test func lossWithNoSuccessorWaitsAndEnumeratesOnceOnLossThenOncePerTick() {
        let world = World()
        world.alive = [501: 10]
        world.resolves = 501
        let content = makeContent(world: world)
        content.setUp(visible: true)

        world.alive = [:]
        world.resolves = nil
        content.sampleNowForTesting()
        #expect(content.runState == .waiting)
        #expect(world.resolverCalls == 2)
        content.sampleNowForTesting()
        content.sampleNowForTesting()
        #expect(world.resolverCalls == 4)
    }

    @Test func aReusedPidIsTreatedAsALossAndReResolved() {
        let world = World()
        world.alive = [501: 10, 502: 20]
        world.identities = [501: identity(start: 100), 502: identity(start: 300)]
        world.resolves = 501
        let content = makeContent(world: world)
        content.setUp(visible: true)
        #expect(world.resolverCalls == 1)

        world.identities[501] = identity(start: 999)
        world.resolves = 502
        content.sampleNowForTesting()

        #expect(world.resolverCalls == 2)
        #expect(content.snapshot?.pid == 502)
        #expect(content.followedPid == 502)
    }

    @Test func aReusedPidWithNoSuccessorWaits() {
        let world = World()
        world.alive = [501: 10]
        world.identities = [501: identity()]
        world.resolves = 501
        let content = makeContent(world: world)
        content.setUp(visible: true)

        world.identities[501] = identity("other")
        world.resolves = 501
        content.sampleNowForTesting()
        #expect(content.runState == .waiting)
        #expect(content.followedPid == nil)
    }

    @Test func anUnchangedStartTimeDoesNotEnumerate() {
        let world = World()
        world.alive = [501: 10]
        world.identities = [501: identity()]
        world.resolves = 501
        let content = makeContent(world: world)
        content.setUp(visible: true)
        for _ in 0..<4 { content.sampleNowForTesting() }
        #expect(world.resolverCalls == 1)
        #expect(content.snapshot?.pid == 501)
    }

    @Test func aSeedPidIsFollowedFirstAndTheResolverIsNotCalledWhileItLives() {
        let world = World()
        world.alive = [701: 1, 702: 2]
        world.identities = [701: identity(start: 100), 702: identity(start: 200)]
        let content = makeContent(world: world)
        content.setUp(visible: true)
        world.resolverCalls = 0
        world.resolves = 701

        content.retarget(to: .followingName("app"), seedPid: 702)
        #expect(content.snapshot?.pid == 702)
        content.sampleNowForTesting()
        content.sampleNowForTesting()
        #expect(content.snapshot?.pid == 702)
        #expect(world.resolverCalls == 0)
        content.tearDown()
    }

    @Test func aDeadOrDifferentlyNamedSeedFallsBackToTheResolver() {
        let world = World()
        world.alive = [701: 1, 703: 3]
        world.identities = [701: identity(), 703: identity("other")]
        let content = makeContent(world: world)
        content.setUp(visible: true)
        world.resolverCalls = 0
        world.resolves = 701

        content.retarget(to: .followingName("app"), seedPid: 799)
        #expect(content.snapshot?.pid == 701)
        #expect(world.resolverCalls == 1)

        content.retarget(to: .followingName("app"), seedPid: 703)
        #expect(content.snapshot?.pid == 701)
        #expect(world.resolverCalls == 2)
        content.tearDown()
    }

    @Test nonisolated func aSeededFollowOfTheSecondRealProcessShowsThatProcess() async throws {
        let executable = try Self.uniqueCatCopy()
        defer { try? FileManager.default.removeItem(at: executable.deletingLastPathComponent()) }
        let name = executable.lastPathComponent
        let fixture = ChildProcessFixture()
        defer { fixture.killAndReapAll() }

        var processes: [Process] = []
        for _ in 0..<2 {
            let process = Process()
            process.executableURL = executable
            ChildLifetime.hold(process)
            try fixture.run(process)
            processes.append(process)
        }
        let secondProcess = processes[1]
        let second = secondProcess.processIdentifier
        try await MainActor.run {
            try #require(secondProcess.isRunning, Self.walkDiagnostic(secondProcess))

            let content = ProcessStatusPaneContent(target: nil, tabLookup: { _ in nil }, clock: TestClock())
            content.setUp(visible: true)
            content.retarget(to: .followingName(name), seedPid: second)
            #expect(content.runState == .running, Self.walkDiagnostic(secondProcess, content: content))
            #expect(content.snapshot?.pid == second, Self.walkDiagnostic(secondProcess, content: content))
            #expect(content.snapshot?.listedName == name, Self.walkDiagnostic(secondProcess, content: content))
            content.tearDown()
        }
    }

    // MARK: - Failed walk

    @Test func aFailedWalkWhileWaitingKeepsWaitingAndKeepsSampling() async {
        let world = World()
        let clock = TestClock()
        let content = makeContent(world: world, clock: clock)
        content.setUp(visible: true)
        #expect(content.runState == .waiting)
        #expect(await clock.waitForSleepers(1))

        world.walkFails = true
        let callsBefore = world.resolverCalls
        await tick(clock)
        #expect(content.runState == .waiting)
        #expect(world.resolverCalls == callsBefore + 1)
        #expect(content.isSamplingTaskAlive)

        world.walkFails = false
        world.alive = [501: 10]
        world.resolves = 501
        await tick(clock)
        #expect(content.runState == .running)
        #expect(content.snapshot?.pid == 501)
        content.tearDown()
    }

    @Test func aFailedWalkAtSetUpDoesNotReportWaiting() async {
        final class Box { var content: ProcessStatusPaneContent?; var states: [ProcessStatusPaneContent.RunState] = [] }
        let box = Box()
        let world = World()
        world.walkFails = true
        let clock = TestClock()
        let content = ProcessStatusPaneContent(
            target: .followingName("app"),
            tabLookup: { _ in nil },
            coreMetricsProvider: { world.metrics($0) },
            clock: clock,
            nameResolver: { _ in
                if let state = box.content?.runState { box.states.append(state) }
                world.resolverCalls += 1
                return world.lookup()
            },
            identityReader: { world.identity($0) }
        )
        box.content = content
        content.setUp(visible: true)
        #expect(content.runState == .running)
        #expect(content.snapshot == nil)
        #expect(content.hasNoSelection == false)
        #expect(content.followedPid == nil)
        #expect(content.isSamplingTaskAlive)
        #expect(await clock.waitForSleepers(1))

        world.walkFails = false
        world.alive = [501: 10]
        world.resolves = 501
        await tick(clock)
        #expect(content.runState == .running)
        #expect(content.snapshot?.pid == 501)
        #expect(!box.states.contains(.waiting), "a failed walk must never surface as Waiting")
        content.tearDown()
    }

    @Test func aFailedWalkAfterTheFollowedProcessExitsReportsWaiting() {
        let world = World()
        world.alive = [501: 10]
        world.resolves = 501
        let content = makeContent(world: world)
        content.setUp(visible: true)
        #expect(content.followedPid == 501)

        world.alive = [:]
        world.walkFails = true
        content.sampleNowForTesting()
        #expect(content.runState == .waiting)
        #expect(content.followedPid == nil)

        world.walkFails = false
        world.alive = [502: 20]
        world.resolves = 502
        content.sampleNowForTesting()
        #expect(content.runState == .running)
        #expect(content.snapshot?.pid == 502)
        content.tearDown()
    }

    @Test func aFailedWalkAfterPidReuseDropsTheRecycledPid() {
        let world = World()
        world.alive = [501: 10]
        world.identities = [501: identity(start: 100)]
        world.resolves = 501
        let content = makeContent(world: world)
        content.setUp(visible: true)
        #expect(content.followedPid == 501)

        world.identities[501] = identity(start: 300)
        world.walkFails = true
        content.sampleNowForTesting()
        #expect(content.runState == .waiting)
        #expect(content.followedPid == nil)
        content.tearDown()
    }

    // MARK: - Real enumerator

    private nonisolated static func uniqueCatCopy() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("batty-0486-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let name = "bt0486-" + UUID().uuidString.prefix(6).lowercased()
        let url = directory.appendingPathComponent(name)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/cat"), to: url)
        try adHocSign(url)
        return url
    }

    /// A copy of an Apple platform binary still carries its platform
    /// signature, and the kernel SIGKILLs it ("Code Signature Invalid") moments
    /// after exec from a path outside the system volume. Whether the test sees
    /// the child alive first is a race it loses under load. Re-signing ad hoc
    /// makes the copy an ordinary non-platform binary that runs from anywhere.
    private nonisolated static func adHocSign(_ url: URL) throws {
        let codesign = Process()
        codesign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        codesign.arguments = ["--force", "--sign", "-", url.path]
        codesign.standardOutput = FileHandle.nullDevice
        codesign.standardError = FileHandle.nullDevice
        try codesign.run()
        codesign.waitUntilExit()
        guard codesign.terminationStatus == 0 else {
            throw CocoaError(.executableLoad, userInfo: [NSFilePathErrorKey: url.path])
        }
    }

    @Test nonisolated func theRealEnumeratorFindsAUniquelyNamedProcessAndItsReplacement() async throws {
        let executable = try Self.uniqueCatCopy()
        defer { try? FileManager.default.removeItem(at: executable.deletingLastPathComponent()) }
        let name = executable.lastPathComponent
        #expect(name.count <= 15)
        let fixture = ChildProcessFixture()
        defer { fixture.killAndReapAll() }

        await MainActor.run {
            #expect(ProcessInspector.firstSameUserProcess(named: name) == .notRunning)
        }

        func launch() throws -> Process {
            let process = Process()
            process.executableURL = executable
            ChildLifetime.hold(process)
            try fixture.run(process)
            return process
        }

        let first = try launch()
        let content = try await MainActor.run {
            try #require(first.isRunning, Self.walkDiagnostic(first))
            #expect(
                ProcessInspector.firstSameUserProcess(named: name) == .found(first.processIdentifier),
                Self.walkDiagnostic(first)
            )
            #expect(ProcessInspector.listedName(pid: first.processIdentifier) == name, Self.walkDiagnostic(first))

            let content = ProcessStatusPaneContent(target: .followingName(name), tabLookup: { _ in nil }, clock: TestClock())
            content.setUp(visible: true)
            #expect(content.runState == .running, Self.walkDiagnostic(first, content: content))
            #expect(content.snapshot?.pid == first.processIdentifier, Self.walkDiagnostic(first, content: content))
            return content
        }

        ChildProcessFixture.killAndReap(first)
        await MainActor.run {
            content.sampleNowForTesting()
            #expect(content.runState == .waiting, Self.walkDiagnostic(first, content: content))
            content.sampleNowForTesting()
            #expect(content.runState == .waiting, Self.walkDiagnostic(first, content: content, note: "nothing with that name is running"))
        }

        let second = try launch()
        try await MainActor.run {
            try #require(second.isRunning, Self.walkDiagnostic(second))
            content.sampleNowForTesting()
            #expect(content.runState == .running, Self.walkDiagnostic(second, content: content))
            #expect(content.snapshot?.pid == second.processIdentifier, Self.walkDiagnostic(second, content: content))
            content.tearDown()
        }
    }

    /// Whether the copied executable still exists, its size against
    /// `/bin/cat`, and an in-process static code-signing check of it.
    private static func executableReport(_ url: URL) -> String {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int).map(String.init) ?? "missing"
        let original = (try? FileManager.default.attributesOfItem(atPath: "/bin/cat")[.size] as? Int).map(String.init) ?? "?"
        var code: SecStaticCode?
        var status = SecStaticCodeCreateWithPath(url as CFURL, [], &code)
        if status == errSecSuccess, let code {
            status = SecStaticCodeCheckValidity(code, [], nil)
        }
        return "executable size=\(size) (/bin/cat \(original)) codesign=\(status)"
    }

    /// Evaluated only on failure. Per owned child: whether it is still
    /// running and signalable (`kill0` `ESRCH` means it exited), and the raw
    /// `proc_pidinfo` result with `errno` (signalable but a short `rc` means a
    /// per-pid read failed). A failed whole walk is logged by `allPids`.
    /// With `content`, also its run state and followed pid.
    private static func walkDiagnostic(
        _ processes: Process...,
        content: ProcessStatusPaneContent? = nil,
        note: String? = nil
    ) -> Comment {
        var prefix: [String] = []
        if let note { prefix.append(note) }
        if let content {
            prefix.append("runState=\(content.runState) followedPid=\(content.followedPid.map(String.init) ?? "nil")")
        }
        return Comment(rawValue: (prefix + processes.map { process in
            let pid = process.processIdentifier
            let running = process.isRunning
            errno = 0
            let killRC = kill(pid, 0)
            let killErrno = errno
            let read = ProcessInspector.bsdInfoResult(pid: pid)
            var line = "pid \(pid): isRunning=\(running) kill0=\(killRC)/errno \(killErrno) bsdinfo rc=\(read.returnValue)/errno \(read.errnoValue)"
            if read.info != nil, let identity = ProcessInspector.listedIdentity(pid: pid) {
                line += " identity=\(identity)"
            }
            line += "; " + DeathRecords.report(ObjectIdentifier(process))
            if let url = process.executableURL {
                line += "; " + executableReport(url)
            }
            let when = Date().formatted(.iso8601.time(includingFractionalSeconds: true))
            line += "; failed at \(when)"
            logger.error("follow-test child pid \(pid, privacy: .public) check failed at \(when, privacy: .public)")
            return line
        }).joined(separator: "; "))
    }
}
