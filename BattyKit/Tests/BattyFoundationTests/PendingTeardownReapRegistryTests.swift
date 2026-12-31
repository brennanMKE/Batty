// PendingTeardownReapRegistryTests.swift

@testable import BattyHostTestSupport
import Darwin
import Foundation
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

/// Covers `PendingTeardownReapRegistry` in isolation — #0425's process-wide
/// drain point for a subprocess reap left behind by content already outside
/// the model tree. `LMStudioDashboardWiringTests` and
/// `ProcessGitStatusScannerTests` cover the two production conformers
/// actually registering into it; these tests exercise the registry's own
/// register/deregister/drain contract against a real subprocess so a
/// mistake here can't hide behind either conformer's own bookkeeping.
///
/// Every test constructs its own `PendingTeardownReapRegistry()` instance
/// rather than touching `.shared` — the singleton is process-wide, and
/// Swift Testing can run these in parallel with unrelated suites that also
/// touch `.shared` (the real conformers' default).
@Suite(.auditsSignals)
struct PendingTeardownReapRegistryTests {

    // MARK: - Fixture

    /// A single-process (no forked grandchild — `exec` replaces the shell)
    /// child that ignores `SIGTERM` once it has actually installed the
    /// trap. `echo ready` before the `exec`, with stdout on a `Pipe` the
    /// caller blocks on, closes the race #0424 describes: without it, a
    /// test could send `SIGTERM` before `sh` finished parsing
    /// `trap '' TERM`, in which case the child dies on the plain signal and
    /// every assertion about ignoring `SIGTERM` passes vacuously.
    private static func makeStubbornProcess() -> (process: Process, readyPipe: Pipe) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "trap '' TERM; echo ready; \(ChildLifetime.holdCommand)"]
        ChildLifetime.hold(process)
        let readyPipe = Pipe()
        process.standardOutput = readyPipe
        process.standardError = Pipe()
        return (process, readyPipe)
    }

    // MARK: - register / deregister

    @Test func registerThenDeregisterLeavesNothingPending() async throws {
        let registry = PendingTeardownReapRegistry()
        let fixture = ChildProcessFixture()
        defer { await fixture.killAndAwaitAll() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/cat")
        ChildLifetime.hold(process)
        try fixture.run(process)

        let token = registry.register(process: process, label: "test", bound: 5)
        #expect(registry.pendingCountForTesting == 1)

        registry.deregister(token)
        #expect(registry.pendingCountForTesting == 0)

        ProcessSignal.send(SIGTERM, to: process)
    }

    @Test func deregisteringAnUnknownTokenIsANoOp() {
        let registry = PendingTeardownReapRegistry()
        registry.deregister(UUID())
        #expect(registry.pendingCountForTesting == 0)
    }

    @Test func drainSynchronouslyIsANoOpWhenNothingIsPending() {
        let registry = PendingTeardownReapRegistry()
        registry.drainSynchronously()
        #expect(registry.pendingCountForTesting == 0)
    }

    // MARK: - drainSynchronously actually reaps

    /// The core #0425 guarantee, at the registry's own level: a process
    /// registered but never reaped by anything else is still dead, and
    /// removed from the registry, once `drainSynchronously()` returns —
    /// `SIGTERM` alone does not kill this fixture; only the `SIGKILL`
    /// escalation `drainSynchronously()` runs internally does.
    @Test func drainSynchronouslyKillsAndReapsARegisteredSigtermIgnoringProcess() async throws {
        let registry = PendingTeardownReapRegistry()
        let fixture = ChildProcessFixture()
        defer { await fixture.killAndAwaitAll() }
        let (process, readyPipe) = Self.makeStubbornProcess()
        try fixture.run(process)
        guard await ChildProcessReadiness.waitForData(on: readyPipe) else {
            Issue.record("child never signaled readiness")
            return
        }
        let pid = process.processIdentifier

        ProcessSignal.send(SIGTERM, to: process)
        #expect(process.isRunning, "sanity check: the child must still be alive immediately after SIGTERM, or this isn't exercising the ignore-SIGTERM path")

        let graceClock = TestClock()
        registry.register(process: process, label: "stubborn", bound: 0.2, clock: graceClock)
        let driver = Task.detached {
            guard await graceClock.waitForSleepers(1) else { return false }
            return await graceClock.advance(by: .milliseconds(200)) == 1
        }
        registry.drainSynchronously()
        #expect(await driver.value)

        #expect(!process.isRunning, "drainSynchronously() must SIGKILL a process that ignored SIGTERM")
        #expect(registry.pendingCountForTesting == 0)

        // No orphan: confirm the OS has actually reaped the pid, not just
        // that `Process.isRunning` (a Foundation-side flag) flipped. A
        // single check is sufficient: `Process.isRunning` only reports
        // `false` after the kernel has reaped the child, so `kill(pid, 0)`
        // agrees with no extra wait.
        #expect(kill(pid, 0) != 0, "pid \(pid) must not still be signalable after drainSynchronously() — orphaned process")
    }

    @Test func drainSynchronouslyReapsEveryRegisteredEntryIndependently() async throws {
        let registry = PendingTeardownReapRegistry()
        let fixture = ChildProcessFixture()
        defer { await fixture.killAndAwaitAll() }
        let fixtures = [Self.makeStubbornProcess(), Self.makeStubbornProcess()]
        for (process, readyPipe) in fixtures {
            // Tracked by `fixture` before `run()` — if a later fixture's
            // `run()` throws, every earlier fixture already tracked here
            // still gets killed and reaped by the `defer` above (#0441).
            try fixture.run(process)
            guard await ChildProcessReadiness.waitForData(on: readyPipe) else {
                Issue.record("child never signaled readiness")
                return
            }
        }

        let graceClock = TestClock()
        for (index, entry) in fixtures.enumerated() {
            ProcessSignal.send(SIGTERM, to: entry.process)
            registry.register(process: entry.process, label: "stubborn-\(index)", bound: 0.2, clock: graceClock)
        }
        #expect(registry.pendingCountForTesting == 2)

        // The drain is sequential: exactly one sleeper at a time.
        let driver = Task.detached {
            for _ in 0..<2 {
                guard await graceClock.waitForSleepers(1) else { return false }
                guard await graceClock.advance(by: .milliseconds(200)) == 1 else { return false }
            }
            return true
        }
        registry.drainSynchronously()
        #expect(await driver.value)

        for (process, _) in fixtures {
            #expect(!process.isRunning)
        }
        #expect(registry.pendingCountForTesting == 0)
    }
}
