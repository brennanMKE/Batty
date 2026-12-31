// StandInParent.swift

@testable import BattyHostTerminals
@testable import BattySystemSupport
import Darwin
import Foundation
import Testing

/// The end of a process that needn't be a child, as an event.
nonisolated final class ExitWatch: Sendable {
    let pid: pid_t
    private let ended = AsyncMailbox<Bool>()
    private let expired = AsyncMailbox<Void>()

    /// Arm it while `pid` can't have been reused.
    init(_ pid: pid_t) {
        self.pid = pid
        let ended = ended
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
        source.setEventHandler {
            ended.put(true)
            source.cancel()
        }
        source.activate()
    }

    /// `false` only when the hang guard expired, now or in an earlier call:
    /// only `waitAgain` waits a second time. One wait at a time.
    func hasEnded(waitAgain: Bool = false) async -> Bool {
        if !waitAgain, !expired.buffered.isEmpty, ended.buffered.isEmpty { return false }
        guard await ended.next() == true else {
            expired.put(())
            return false
        }
        ended.put(true)
        return true
    }
}

/// Plays the test process for a fixture's script: a shell that starts the
/// script and that a test can kill, to prove that the script ends by itself.
///
/// The stand-in holds the FIFO `life` open, as the test process holds a pipe or
/// a `ChildLifeline`; the script gets it as its stdin, and can attach to it by
/// path. So the test must not open it. The stand-in ends with the test process.
nonisolated final class StandInParent: @unchecked Sendable {
    private static let script = """
        life=$1; script=$2; shift 2; exec 5<>"$life"
        /bin/sh -c "$script" child "$@" <"$life" 5>&- >/dev/null & echo $!; \(ChildLifetime.holdCommand)
        """

    private let process: Process
    private let fixture: ChildProcessFixture
    private let lock = NSLock()
    private var watches: [ExitWatch] = []
    let child: ExitWatch

    /// Starts `script` with `arguments` as `$1`, `$2`, …
    init(running script: String, arguments: [String] = [], life: String) async throws {
        ChildProcessReadiness.makeFIFO(at: life)
        let process = Process(), fixture = ChildProcessFixture(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", Self.script, "stand-in", life, script] + arguments
        process.standardOutput = output
        ChildLifetime.hold(process)
        try fixture.run(process)
        let data = await ChildProcessReadiness.readData(on: output) ?? Data()
        guard let pid = pid_t(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) else {
            fixture.killAndReapAll()
            throw POSIXError(.ECHILD)
        }
        self.process = process
        self.fixture = fixture
        // Its parent never reaps it, so the pid is still the child's.
        child = ExitWatch(pid)
        watches = [child]
        SpawnedProcessRegistry.register(pid, ownGroup: false)
    }

    /// Watches another process the script started. Call it before `die()`.
    func watch(_ pid: pid_t) -> ExitWatch {
        let watch = ExitWatch(pid)
        SpawnedProcessRegistry.register(pid, ownGroup: false)
        lock.withLock { watches.append(watch) }
        return watch
    }

    /// Ends the stand-in the way a killed test process ends.
    func die() {
        ProcessSignal.send(SIGKILL, to: process)
    }

    /// For a `defer`. Ends the stand-in and waits for every watched process. One
    /// that is still there fails the test and is killed by its saved pid.
    func finish() async {
        fixture.killAndReapAll()
        for watch in lock.withLock({ watches }) {
            if await !watch.hasEnded() {
                Issue.record("process \(watch.pid) outlived the process that started it")
                ProcessSignal.send(SIGKILL, toPid: watch.pid)
                if await !watch.hasEnded(waitAgain: true) { Issue.record("process \(watch.pid) is still running after SIGKILL") }
            }
            SpawnedProcessRegistry.markReaped(watch.pid)
        }
    }
}
