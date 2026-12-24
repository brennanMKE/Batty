// ProcessTailscaleCommandRunnerTests.swift

@testable import BattyKit
import Darwin
import Foundation
import Testing

/// Scripts of the installed `tailscale`'s shape: a shell that starts the real
/// program, here another shell that waits on a FIFO the test holds.
@Suite(.auditsSignals)
nonisolated struct ProcessTailscaleCommandRunnerTests {
    private static let limit: Duration = .seconds(20)

    /// Writes the script and the FIFOs. `$1` tells the test the pids, and
    /// reading `$2` waits until the test lets go.
    private struct Hang {
        let folder = TestTemporaryDirectory.directory("tailscale")
        var ready: String { folder.appendingPathComponent("ready").path }
        var hold: String { folder.appendingPathComponent("hold").path }

        init() {
            ChildProcessReadiness.makeFIFO(at: ready)
            ChildProcessReadiness.makeFIFO(at: hold)
        }

        func start(_ script: String, clock: TestClock) -> Task<TailscaleCommandResult, Never> {
            let arguments = ["-c", script, "tailscale", ready, hold]
            return Task {
                await ProcessTailscaleCommandRunner(clock: clock).run(
                    executable: URL(fileURLWithPath: "/bin/sh"), arguments: arguments, timeout: ProcessTailscaleCommandRunnerTests.limit)
            }
        }

        /// The pids the script wrote.
        func pids() async -> [pid_t] {
            let data = await ChildProcessReadiness.readFIFO(at: ready) ?? Data()
            return String(decoding: data, as: UTF8.self).split(whereSeparator: \.isWhitespace).compactMap { pid_t($0) }
        }

        /// Lets every waiting child end by itself, whatever the test found.
        func release() {
            let fd = open(hold, O_RDWR | O_NONBLOCK)
            _ = write(fd, "\n\n\n\n", 4)
            // Closed last: a child that opens the FIFO only now would otherwise wait for good.
            try? FileManager.default.removeItem(at: folder)
            close(fd)
        }
    }

    /// Resolves when `pid`, which needn't be a child, has ended.
    private static func endEvent(of pid: pid_t) -> AsyncMailbox<Bool> {
        let ended = AsyncMailbox<Bool>()
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
        source.setEventHandler {
            ended.put(true)
            source.cancel()
        }
        source.activate()
        return ended
    }

    @Test func capturesStdoutStderrAndExitCode() async {
        let result = await ProcessTailscaleCommandRunner().run(
            executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "echo out; echo err >&2; exit 3"], timeout: .seconds(30))
        #expect(result == TailscaleCommandResult(exitCode: 3, stdout: "out\n", stderr: "err\n", timedOut: false))
    }

    @Test func largeOutputDoesNotBlock() async {
        let clock = TestClock()
        let result = await ProcessTailscaleCommandRunner(clock: clock).run(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "i=0; while [ $i -lt 5000 ]; do echo 0123456789012345678901234567890123456789; i=$((i+1)); done"], timeout: Self.limit)
        #expect(result.stdout.utf8.count == 5000 * 41)
        #expect(!result.timedOut)
        #expect(result.exitCode == 0)
    }

    /// Only the script is Batty's to end. The program behind it goes on, and holds nothing up.
    @Test func aHungChildOfAScriptIsLeftAloneAtTheLimit() async throws {
        let clock = TestClock(), hang = Hang()
        defer { hang.release() }
        let run = hang.start(#"echo begun; /bin/sh -c 'echo "$PPID $$" > "$1"; read x < "$2"; true' sh "$1" "$2"; true"#, clock: clock)
        let pids = await hang.pids()
        try #require(pids.count == 2)
        let script = Self.endEvent(of: pids[0]), child = Self.endEvent(of: pids[1])
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: Self.limit) == 1)
        let result = await awaitBoundedValue { await run.value }
        #expect(result?.timedOut == true)
        #expect(result?.exitCode == SIGTERM)
        #expect(result?.stdout == "begun\n")
        #expect(await script.next() == true)
        #expect(kill(pids[1], 0) == 0)
        hang.release()
        #expect(await child.next() == true)
    }

    @Test func aScriptThatEndsWhileItsChildHoldsTheOutputTimesOut() async throws {
        let clock = TestClock(), hang = Hang()
        defer { hang.release() }
        let run = hang.start(#"/bin/sh -c 'echo "$0 $$" > "$1"; read x < "$2"; true' $$ "$1" "$2" & true"#, clock: clock)
        let pids = await hang.pids()
        try #require(pids.count == 2)
        let child = Self.endEvent(of: pids[1])
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: Self.limit) == 1)
        let result = await awaitBoundedValue { await run.value }
        #expect(result?.timedOut == true)
        #expect(kill(pids[1], 0) == 0)
        hang.release()
        #expect(await child.next() == true)
    }

    @Test func aChildThatIgnoresSIGTERMIsKilled() async throws {
        let clock = TestClock(), hang = Hang()
        defer { hang.release() }
        let run = hang.start(#"trap '' TERM; echo $$ > "$1"; while :; do read x < "$2" && exit 0; done"#, clock: clock)
        let pids = await hang.pids()
        try #require(pids.count == 1)
        let child = Self.endEvent(of: pids[0])
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: Self.limit) == 1)
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: ProcessTailscaleCommandRunner.grace) == 1)
        let result = await awaitBoundedValue { await run.value }
        #expect(result?.timedOut == true)
        #expect(result?.exitCode == SIGKILL)
        #expect(await child.next() == true)
    }

    @Test func aCancelledCallEndsTheChild() async throws {
        let clock = TestClock(), hang = Hang()
        defer { hang.release() }
        let run = hang.start(#"echo $$ > "$1"; read x < "$2"; true"#, clock: clock)
        let pids = await hang.pids()
        try #require(pids.count == 1)
        let child = Self.endEvent(of: pids[0])
        run.cancel()
        let result = await awaitBoundedValue { await run.value }
        #expect(result?.timedOut == true)
        #expect(await child.next() == true)
    }

    @Test func aCallCancelledBeforeItStartsRunsNothing() async {
        let clock = TestClock(), hang = Hang()
        defer { hang.release() }
        let (gate, open) = AsyncStream<Void>.makeStream()
        let marker = hang.folder.appendingPathComponent("ran").path
        let run = Task {
            for await _ in gate {}
            return await ProcessTailscaleCommandRunner(clock: clock).run(
                executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", ": > \"$0\"", marker], timeout: Self.limit)
        }
        run.cancel()
        open.finish()
        #expect(await run.value.timedOut)
        #expect(!FileManager.default.fileExists(atPath: marker))
    }
}
