// ProcessTailscaleCommandRunnerTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
@testable import BattyServe
import Darwin
import Foundation
import Testing

/// Scripts of the installed `tailscale`'s shape: a shell that starts the real
/// program, here another shell that waits on a lifeline the test holds.
@Suite(.auditsSignals)
nonisolated struct ProcessTailscaleCommandRunnerTests {
    private static let limit: Duration = .seconds(20)

    /// The scripts that hang. `$1` tells the test the pids, and `$2` is the
    /// lifeline, which an inner shell inherits.
    enum HungScript: String, CaseIterable {
        case childOfAScript, childHoldingTheOutput, ignoringSIGTERM, plain

        var text: String {
            let attach = ChildLifeline.attach(#""$2""#)
            func announce(_ pids: String) -> String { ChildProcessReadiness.announce(pids, to: #""$1""#) }
            return switch self {
            case .childOfAScript:
                #"\#(attach); echo begun; /bin/sh -c '\#(announce(#""$PPID $$""#)); read x <&4; true' sh "$1"; true"#
            case .childHoldingTheOutput:
                #"\#(attach); /bin/sh -c '\#(announce(#""$0 $$""#)); read x <&4; true' $$ "$1" & true"#
            case .ignoringSIGTERM:
                "trap '' TERM; \(attach); \(announce("$$")); read x <&4; exit 0"
            case .plain:
                "\(attach); \(announce("$$")); read x <&4; true"
            }
        }
    }

    /// Makes the FIFOs and starts a script.
    private struct Hang {
        let folder = TestTemporaryDirectory.directory("tailscale")
        var ready: String { folder.appendingPathComponent("ready").path }
        let lifeline: ChildLifeline

        init() {
            lifeline = ChildLifeline(at: folder.appendingPathComponent("hold").path)
            ChildProcessReadiness.makeFIFO(at: ready)
        }

        func start(_ script: HungScript, clock: TestClock) -> Task<TailscaleCommandResult, Never> {
            let arguments = ["-c", script.text, "tailscale", ready, lifeline.path]
            return Task {
                await ProcessTailscaleCommandRunner(clock: clock).run(
                    executable: URL(fileURLWithPath: "/bin/sh"), arguments: arguments, timeout: ProcessTailscaleCommandRunnerTests.limit)
            }
        }

        /// The pids the script wrote.
        func pids() async -> [pid_t] { await Self.pids(from: ready) }

        static func pids(from ready: String) async -> [pid_t] {
            let data = await ChildProcessReadiness.readFIFO(at: ready) ?? Data()
            return String(decoding: data, as: UTF8.self).split(whereSeparator: \.isWhitespace).compactMap { pid_t($0) }
        }

        /// Lets every waiting child end by itself, whatever the test found.
        func release() {
            lifeline.release()
            try? FileManager.default.removeItem(at: folder)
        }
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
        let run = hang.start(.childOfAScript, clock: clock)
        let pids = await hang.pids()
        try #require(pids.count == 2)
        let script = ExitWatch(pids[0]), child = ExitWatch(pids[1])
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: Self.limit) == 1)
        let result = await awaitBoundedValue { await run.value }
        #expect(result?.timedOut == true)
        #expect(result?.exitCode == SIGTERM)
        #expect(result?.stdout == "begun\n")
        #expect(await script.hasEnded())
        #expect(kill(pids[1], 0) == 0)
        hang.release()
        #expect(await child.hasEnded())
    }

    @Test func aScriptThatEndsWhileItsChildHoldsTheOutputTimesOut() async throws {
        let clock = TestClock(), hang = Hang()
        defer { hang.release() }
        let run = hang.start(.childHoldingTheOutput, clock: clock)
        let pids = await hang.pids()
        try #require(pids.count == 2)
        let child = ExitWatch(pids[1])
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: Self.limit) == 1)
        let result = await awaitBoundedValue { await run.value }
        #expect(result?.timedOut == true)
        #expect(kill(pids[1], 0) == 0)
        hang.release()
        #expect(await child.hasEnded())
    }

    @Test func aChildThatIgnoresSIGTERMIsKilled() async throws {
        let clock = TestClock(), hang = Hang()
        defer { hang.release() }
        let run = hang.start(.ignoringSIGTERM, clock: clock)
        let pids = await hang.pids()
        try #require(pids.count == 1)
        let child = ExitWatch(pids[0])
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: Self.limit) == 1)
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: ProcessTailscaleCommandRunner.grace) == 1)
        let result = await awaitBoundedValue { await run.value }
        #expect(result?.timedOut == true)
        #expect(result?.exitCode == SIGKILL)
        #expect(await child.hasEnded())
    }

    @Test func aCancelledCallEndsTheChild() async throws {
        let clock = TestClock(), hang = Hang()
        defer { hang.release() }
        let run = hang.start(.plain, clock: clock)
        let pids = await hang.pids()
        try #require(pids.count == 1)
        let child = ExitWatch(pids[0])
        run.cancel()
        let result = await awaitBoundedValue { await run.value }
        #expect(result?.timedOut == true)
        #expect(await child.hasEnded())
    }

    @Test(arguments: HungScript.allCases)
    func everyHungScriptEndsWithItsParent(script: HungScript) async throws {
        let folder = TestTemporaryDirectory.directory("tailscale-parent")
        defer { try? FileManager.default.removeItem(at: folder) }
        let ready = folder.appendingPathComponent("ready").path, life = folder.appendingPathComponent("life").path
        ChildProcessReadiness.makeFIFO(at: ready)
        let parent = try await StandInParent(running: script.text, arguments: [ready, life], life: life)
        defer { await parent.finish() }
        let pids = await Hang.pids(from: ready)
        #expect(pids.first == parent.child.pid)
        let watches = pids.dropFirst().map { parent.watch($0) }
        parent.die()
        #expect(await parent.child.hasEnded())
        for watch in watches { #expect(await watch.hasEnded()) }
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
