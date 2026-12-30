// SubprocessToolRunnerTests.swift

import Foundation
import Testing
@testable import batty

nonisolated struct SubprocessToolRunnerTests {
    private let shell = URL(filePath: "/bin/sh")

    @Test func capturesStdoutStderrAndExitCode() async throws {
        let runner = SubprocessToolRunner(executableURL: shell)
        let result = try #require(await awaitBoundedValue { await runner.run(["-c", "printf out; printf err >&2; exit 3"]) },
                                  "runner.run did not return within TestBounds.hangGuard")
        #expect(result == MCPToolRunResult(exitCode: 3, stdout: "out", stderr: "err"))
    }

    @Test func largeOutputDoesNotDeadlock() async throws {
        let runner = SubprocessToolRunner(executableURL: shell)
        let result = try #require(await awaitBoundedValue { await runner.run(["-c", "yes | head -c 200000; yes | head -c 200000 >&2"]) },
                                  "runner.run did not return within TestBounds.hangGuard")
        #expect(result.exitCode == 0)
        #expect(result.stdout.utf8.count == 200_000)
        #expect(result.stderr.utf8.count == 200_000)
    }

    @Test func childInheritsTheGivenEnvironment() async throws {
        let runner = SubprocessToolRunner(executableURL: URL(filePath: "/usr/bin/env"), environment: ["BATTY_PANE_ID": "PANE-1"])
        let result = try #require(await awaitBoundedValue { await runner.run([]) },
                                  "runner.run did not return within TestBounds.hangGuard")
        #expect(result.stdout.contains("BATTY_PANE_ID=PANE-1"))
    }

    @Test func cancellationTerminatesTheChild() async throws {
        let (launched, launchedContinuation) = AsyncStream<Void>.makeStream()
        let runner = SubprocessToolRunner(executableURL: shell, onLaunch: { launchedContinuation.yield() })
        let folder = TestTemporaryDirectory.directory("tool-runner")
        let lifeline = ChildLifeline(at: folder.appending(path: "lifeline").path)
        defer {
            lifeline.release()
            try? FileManager.default.removeItem(at: folder)
        }
        // `hold` is an `exec`, so the signal reaches the long-running child itself.
        let script = "\(lifeline.attach); \(ChildLifeline.hold)"
        let call = Task { await runner.run(["-c", script]) }
        let didLaunch = await awaitBoundedValue { () -> Bool in
            for await _ in launched { return true }
            return false
        }
        guard didLaunch == true else {
            Issue.record("onLaunch did not fire within TestBounds.hangGuard")
            call.cancel()
            return
        }
        call.cancel()
        let result = try #require(await awaitBoundedValue { await call.value },
                                  "the cancelled run did not return within TestBounds.hangGuard")
        #expect(result.signal == SIGTERM)
        #expect(result.exitCode == 128 + SIGTERM)
    }
}
