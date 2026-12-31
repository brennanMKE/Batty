// LMStudioSIGTERMIgnoringFixture.swift

@testable import BattyHostTerminals
import Foundation

/// Shared by `LMStudioDashboardPaneContentTests` and
/// `LMStudioDashboardWiringTests` (#0424): both suites need a `/bin/sh`
/// child that ignores `SIGTERM` (`trap '' TERM`) to exercise the `SIGKILL`
/// escalation in `TeardownReaper.reap`. Kept in
/// one place so the two suites' fixtures can't drift back into the
/// fixed-sleep race #0424 fixed in one file but not the other.
///
/// A fixed wall-clock sleep after spawn cannot prove the trap is installed:
/// under host load, `sh` may not have parsed `trap '' TERM` yet by the time
/// the sleep elapses, so a `SIGTERM` sent before the trap installs kills the
/// child on the default disposition — the `SIGKILL` branch never runs, and
/// the test passes whether or not escalation actually works (#0422 hit this
/// for real: 20/20 kills on `SIGTERM` with no delay). `makeProcess` instead
/// has the fixture write into a FIFO right after the `trap` builtin
/// returns; `waitForReadyFile` awaits that write as an event, through
/// `ChildProcessReadiness`'s FIFO variant. A stdout `Pipe` won't do this
/// safely for the LM Studio content: `spawnModelStream`/
/// `spawnRuntimeStream` replace the process's own `standardOutput`/
/// `standardError` with pipes and readability handlers they own, so a
/// test-owned pipe on the same process would race the content's own
/// handler for the same bytes — a FIFO node the child writes into
/// separately from its stdout avoids that entirely.
///
/// The script ends in `ChildLifetime.holdCommand`: `exec` replaces the
/// shell with `cat`, `SIG_IGN` survives `exec`, so exactly one process exists
/// and it ignores `SIGTERM`. It lives until it is killed or the test process
/// is gone, never on a timer. No step before that waits for the test: the
/// write into the FIFO doesn't need a reader (`ChildProcessReadiness.announce`).
nonisolated enum LMStudioSIGTERMIgnoringFixture {
    static func script(readyPath: String) -> String {
        "trap '' TERM; \(ChildProcessReadiness.announce("ready", to: "'\(readyPath)'")); \(ChildLifetime.holdCommand)"
    }

    /// A process that installs a `SIGTERM` trap, signals readiness by
    /// writing into the FIFO at `readyFileURL` (created by
    /// `makeReadyDirectory`/this function — see below), then execs into
    /// `ChildLifetime.holdCommand`. Callers must wait on `waitForReadyFile(_:)` before
    /// treating the process's disposition as installed.
    static func makeProcess(readyFileURL: URL) -> Process {
        ChildProcessReadiness.makeFIFO(at: readyFileURL.path)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script(readyPath: readyFileURL.path)]
        ChildLifetime.hold(process)
        return process
    }

    /// Awaits the FIFO write `makeProcess`'s fixture makes right after
    /// installing its `SIGTERM` trap, as an event (`ChildProcessReadiness`)
    /// — the deterministic replacement for a fixed sleep, or a
    /// `Thread.sleep` existence poll, before the test sends `SIGTERM`.
    static func waitForReadyFile(_ url: URL, bound: TimeInterval = TestBounds.hangGuard) async -> Bool {
        await ChildProcessReadiness.waitForFIFOReady(at: url.path, bound: bound)
    }

    /// A fresh temp directory for one test's ready file(s), plus a matching
    /// cleanup closure the caller runs in a `defer`.
    static func makeReadyDirectory(callerTag: String) throws -> (directory: URL, cleanup: () -> Void) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("batty-0424-\(callerTag)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return (directory, { try? FileManager.default.removeItem(at: directory) })
    }
}
