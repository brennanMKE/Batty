// LogsProcessLauncherTests.swift

@testable import BattyHostTestSupport
import Darwin
import Foundation
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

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

    /// In a child process, because leaving a `DispatchGroup` once too often ends the process.
    /// Letting go of one that is still entered doesn't: an entered group keeps itself. The second
    /// program passes `Process`'s own check and only fails in `posix_spawn`, like a full process
    /// table does.
    @Test func aLogThatCannotStartDoesNotEndBatty() async {
        await #expect(processExitsWith: .success) {
            let unrunnable = try Self.makeUnrunnableProgram()
            defer { try? FileManager.default.removeItem(at: unrunnable) }
            for program in [URL(fileURLWithPath: "/nonexistent/log"), unrunnable] {
                for _ in 0..<200 {
                    autoreleasepool {
                        _ = #expect(throws: (any Error).self) {
                            try FoundationLogsProcessLauncher().launch(
                                executable: program, arguments: [], label: "test", onStdout: { _ in }, onExit: { _, _ in })
                        }
                    }
                }
            }
        }
    }

    /// A pipe's handler and a failed start may leave the same entry at the same moment. In a child
    /// process, because without the guard the second `leave()` ends it.
    @Test func anEntryLeavesItsGroupOnlyOnce() async {
        await #expect(processExitsWith: .success) {
            Self.leaveFromManyThreads()
        }
    }

    private static func leaveFromManyThreads() {
        for _ in 0..<200 {
            let group = DispatchGroup()
            let first = LeaveOnce(group)
            let second = LeaveOnce(group)
            DispatchQueue.concurrentPerform(iterations: 8) { _ in first.leave() }
            #expect(group.wait(timeout: .now()) == .timedOut, "the other entry was left too")
            DispatchQueue.concurrentPerform(iterations: 8) { _ in second.leave() }
            #expect(group.wait(timeout: .now()) == .success)
        }
    }

    /// Once the callbacks are released nothing can call them any more, so what they reported by
    /// then is final.
    @Test(arguments: [false, true])
    func aFailedStartThrowsAndReleasesItsCallbacks(passesTheFirstCheck: Bool) async throws {
        let program = passesTheFirstCheck ? try Self.makeUnrunnableProgram() : URL(fileURLWithPath: "/nonexistent/log")
        defer { if passesTheFirstCheck { try? FileManager.default.removeItem(at: program) } }
        let calls = AsyncMailbox<String>()
        let released = AsyncMailbox<String>()
        func start(_ onStdoutToken: ReleaseToken, _ onExitToken: ReleaseToken) throws {
            _ = try FoundationLogsProcessLauncher().launch(
                executable: program, arguments: [], label: "test",
                onStdout: { _ in withExtendedLifetime(onStdoutToken) { calls.put("stdout") } },
                onExit: { _, _ in withExtendedLifetime(onExitToken) { calls.put("exit") } })
        }
        #expect(throws: (any Error).self) {
            try start(ReleaseToken { released.put("stdout") }, ReleaseToken { released.put("exit") })
        }
        #expect(Set([await released.next(), await released.next()]) == ["stdout", "exit"])
        #expect(calls.buffered.isEmpty)
    }

    /// An entered group keeps itself, so one that isn't left as often as it was entered stays for good.
    @Test(arguments: [false, true])
    func aFailedStartLeavesNoGroupBehind(passesTheFirstCheck: Bool) async throws {
        let program = passesTheFirstCheck ? try Self.makeUnrunnableProgram() : URL(fileURLWithPath: "/nonexistent/log")
        defer { if passesTheFirstCheck { try? FileManager.default.removeItem(at: program) } }
        let released = AsyncMailbox<Void>()
        func start() {
            let launcher = FoundationLogsProcessLauncher(
                holdsStandardInput: false, reapRegistry: PendingTeardownReapRegistry(), reapClock: TestClock(), reapBound: 1, makeGroup: {
                let group = DispatchGroup()
                objc_setAssociatedObject(group, releaseTokenKey, ReleaseToken { released.put(()) }, .OBJC_ASSOCIATION_RETAIN)
                return group
            })
            #expect(throws: (any Error).self) {
                try launcher.launch(executable: program, arguments: [], label: "test", onStdout: { _ in }, onExit: { _, _ in })
            }
        }
        start()
        #expect(await released.next() != nil, "the group was never released")
    }

    @Test func aProgramThatEndsAtOnceReportsOneExit() async throws {
        let exits = AsyncMailbox<Int32>()
        let released = AsyncMailbox<Void>()
        func start(_ token: ReleaseToken) throws -> any LogsChildProcess {
            try FoundationLogsProcessLauncher().launch(
                executable: URL(fileURLWithPath: "/usr/bin/true"), arguments: [], label: "test",
                onStdout: { _ in }, onExit: { status, _ in withExtendedLifetime(token) { exits.put(status) } })
        }
        let child = try start(ReleaseToken { released.put(()) })
        #expect(await released.next() != nil)
        #expect(exits.buffered == [0])
        withExtendedLifetime(child) {}
    }

    /// Executable by its mode, but nothing the system can run.
    private static func makeUnrunnableProgram() throws -> URL {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("batty-unrunnable-\(UUID().uuidString)")
        try Data([0x00, 0x01, 0x02, 0x03]).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        return file
    }
}

nonisolated(unsafe) private let releaseTokenKey = UnsafeRawPointer(UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1))

private nonisolated final class ReleaseToken: Sendable {
    private let onRelease: @Sendable () -> Void

    init(onRelease: @escaping @Sendable () -> Void) {
        self.onRelease = onRelease
    }

    deinit { onRelease() }
}
