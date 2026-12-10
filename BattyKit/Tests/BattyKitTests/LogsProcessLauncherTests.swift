// LogsProcessLauncherTests.swift

import Darwin
import Foundation
import Testing
@testable import BattyKit

/// The production launcher against real `/bin/sh` children (never `/usr/bin/log`). Readiness is
/// the child's first stdout line, received as an event; each child holds a stdin pipe and lives
/// until it is killed.
@Suite(.auditsSignals)
nonisolated struct LogsProcessLauncherTests {
    private struct Launched {
        let child: FoundationLogsChild
        let lines: AsyncMailbox<Data>
        let exits: AsyncMailbox<(Int32, String)>
    }

    private func launch(_ script: String, registry: PendingTeardownReapRegistry, clock: TestClock) throws -> Launched {
        let launcher = FoundationLogsProcessLauncher(holdsStandardInput: true, reapRegistry: registry, reapClock: clock, reapBound: 1)
        let lines = AsyncMailbox<Data>()
        let exits = AsyncMailbox<(Int32, String)>()
        let child = try launcher.launch(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", script],
            onStdout: { lines.put($0) },
            onExit: { exits.put(($0, $1)) }
        )
        let foundationChild = try #require(child as? FoundationLogsChild)
        return Launched(child: foundationChild, lines: lines, exits: exits)
    }

    @Test func terminateKillsAndReapsTheChild() async throws {
        let registry = PendingTeardownReapRegistry()
        let launched = try launch("echo Filtering; \(ChildLifetime.holdCommand)", registry: registry, clock: TestClock())
        defer { await ChildProcessFixture.killAndAwaitExit(launched.child.processForTesting) }
        #expect(await launched.lines.next() != nil)
        let pid = launched.child.processIdentifier

        launched.child.stopAndReap()
        #expect(registry.pendingCountForTesting == 1)
        #expect(await awaitBounded { await launched.child.awaitReapForTesting() })
        #expect(registry.pendingCountForTesting == 0)
        let probe = kill(pid, 0)
        let probeErrno = errno
        #expect(probe != 0 && probeErrno == ESRCH)
        let exit = await launched.exits.next()
        #expect(exit?.0 == SIGTERM)
    }

    @Test func registryDrainReapsATermIgnoringChild() async throws {
        let registry = PendingTeardownReapRegistry()
        let clock = TestClock()
        let launched = try launch("trap '' TERM; echo Filtering; \(ChildLifetime.holdCommand)", registry: registry, clock: clock)
        defer { await ChildProcessFixture.killAndAwaitExit(launched.child.processForTesting) }
        #expect(await launched.lines.next() != nil)
        let pid = launched.child.processIdentifier

        launched.child.stopAndReap()
        #expect(launched.child.processForTesting.isRunning)
        let driver = Task.detached {
            guard await clock.waitForSleepers(2) else { return false }
            return await clock.advance(by: .seconds(1)) == 2
        }
        registry.drainSynchronously()
        #expect(await driver.value)
        #expect(!launched.child.processForTesting.isRunning)
        #expect(await awaitBounded { await launched.child.awaitReapForTesting() })
        #expect(registry.pendingCountForTesting == 0)
        #expect(kill(pid, 0) != 0)
        let exit = await launched.exits.next()
        #expect(exit?.0 == SIGKILL)
    }

    @Test func nonZeroExitReportsStatusAndStderr() async throws {
        let registry = PendingTeardownReapRegistry()
        let launched = try launch("echo bad predicate >&2; exit 64", registry: registry, clock: TestClock())
        let exit = await launched.exits.next()
        #expect(exit?.0 == 64)
        #expect(exit?.1 == "bad predicate\n")
        #expect(registry.pendingCountForTesting == 0)
    }
}
