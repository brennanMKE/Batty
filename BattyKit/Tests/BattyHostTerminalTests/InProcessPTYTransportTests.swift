// InProcessPTYTransportTests.swift

@testable import BattyHostTerminals
@testable import BattySystemSupport
@testable import BattyHostTestSupport
import Darwin
import Foundation
import HostProtocol
import Testing

/// Real children through ``InProcessPTYTransport``. Every await is on an
/// event the transport emits; `awaitBoundedValue` only fails a hang.
nonisolated struct InProcessPTYTransportTests {
    private func spec(_ script: String) -> SpawnSpec {
        SpawnSpec(path: "/bin/sh", argv: ["sh", "-c", script], env: ["PATH": "/usr/bin:/bin"], cwd: "/", cols: 80, rows: 24)
    }

    /// Starts `script`, runs `then` once started, and collects every event
    /// up to and including `.exited`.
    private func runToExit(_ transport: InProcessPTYTransport, _ script: String, then: @Sendable () -> Void = {}) async -> (output: String, exit: TransportEvent?)? {
        let stream = AsyncStream<TransportEvent> { continuation in
            transport.start(sessionID: UUID(), spec: spec(script), xpixel: 0, ypixel: 0) { event in
                continuation.yield(event)
                if case .exited = event { continuation.finish() }
                if case .failed = event { continuation.finish() }
            }
        }
        then()
        return await awaitBoundedValue {
            var output = Data()
            var exit: TransportEvent?
            for await event in stream {
                switch event {
                case .output(let data): output.append(data)
                default: exit = event
                }
            }
            return (String(decoding: output, as: UTF8.self), exit)
        }
    }

    @Test func outputThenExitedWithCode() async throws {
        let result = try #require(await runToExit(InProcessPTYTransport(), "echo hello-pty; exit 3"))
        #expect(result.output.contains("hello-pty"))
        guard case .exited(let status, _) = result.exit else {
            Issue.record("no exit event: \(String(describing: result.exit))")
            return
        }
        #expect(status == 3)
    }

    @Test func theShellPIDIsKnownWhileItRunsAndNilOnceItExited() async throws {
        let transport = InProcessPTYTransport()
        #expect(transport.shellPID == nil)
        let running = LockedPID()
        let result = try #require(await runToExit(transport, "read x; exit 0") {
            // Waits for the start, which runs on the transport's queue.
            _ = transport.childPID
            running.value = transport.shellPID
            transport.sendInput(Data("go\r".utf8))
        })
        guard case .exited = result.exit else {
            Issue.record("no exit event: \(String(describing: result.exit))")
            return
        }
        #expect(running.value != nil)
        #expect(running.value == transport.childPID)
        #expect(transport.shellPID == nil)
    }

    /// The shell and its foreground job are in different groups, and the
    /// job writes its pid once it is in front.
    @Test func systemTableReadsTheForegroundGroupOfARealTerminal() async throws {
        let output = LockedData()
        let transport = InProcessPTYTransport()
        defer { transport.close() }
        let started = await awaitBoundedValue {
            await withCheckedContinuation { (continuation: CheckedContinuation<(pid_t, String), Never>) in
                let once = ResumeOnce(continuation)
                let script = "set -m; /bin/sh -c 'echo \"tty=$(tty) pid=$$;\"; exec cat'; :"
                transport.start(sessionID: UUID(), spec: spec(script), xpixel: 0, ypixel: 0) { event in
                    guard case .output(let data) = event else { return }
                    output.append(data)
                    let text = String(decoding: output.value, as: UTF8.self)
                    guard let range = text.range(of: #"tty=\S+ pid=\d+;"#, options: .regularExpression) else { return }
                    let words = text[range].dropLast().split(separator: " ")
                    guard words.count == 2, let pid = pid_t(words[1].dropFirst(4)) else { return }
                    once.resume((pid, String(words[0].dropFirst(4))))
                }
            }
        }
        let (job, tty) = try #require(started)
        let shell = try #require(transport.shellPID)
        let record = try #require(SystemProcessTable().record(of: shell))
        #expect(record.pid == shell)
        #expect(record.pgid == shell)
        #expect(job != shell)
        #expect(record.tpgid == job)
        #expect(record.terminalPath == tty)
    }

    @Test func inputAndResizeReachTheChild() async throws {
        let transport = InProcessPTYTransport()
        let result = try #require(await runToExit(transport, "read line; stty size; echo \"got=$line\"") {
            transport.resize(cols: 132, rows: 50, xpixel: 0, ypixel: 0)
            transport.sendInput(Data("typed\r".utf8))
        })
        #expect(result.output.contains("50 132"))
        #expect(result.output.contains("got=typed"))
    }

    @Test func closeHangsUpAndReapsWithoutEvents() async throws {
        let events = LockedEvents()
        let reaped = await awaitBoundedValue {
            await withCheckedContinuation { (continuation: CheckedContinuation<Int32, Never>) in
                let transport = InProcessPTYTransport(onReaped: { _, code in continuation.resume(returning: code) })
                transport.start(sessionID: UUID(), spec: spec("echo ready; exec cat"), xpixel: 0, ypixel: 0) { event in
                    events.append(event)
                    if case .output = event { transport.close() }
                }
            }
        }
        #expect(reaped == 128 + SIGHUP)
        #expect(!events.value.contains { if case .exited = $0 { true } else { false } })
    }

    /// The #0696 rule for an explicit close: the whole process group ends,
    /// not just the shell. The background `cat` shares the shell's group,
    /// blocks reading the tty, and would otherwise outlive it.
    @Test func closeTerminatesTheShellsProcessGroup() async throws {
        let output = LockedData()
        let started = await awaitBoundedValue {
            await withCheckedContinuation { (continuation: CheckedContinuation<(InProcessPTYTransport, pid_t), Never>) in
                let once = ResumeOnce(continuation)
                let transport = InProcessPTYTransport()
                transport.start(sessionID: UUID(), spec: spec("cat </dev/tty >/dev/null & echo \"bg=$!;\"; exec cat"), xpixel: 0, ypixel: 0) { event in
                    guard case .output(let data) = event else { return }
                    output.append(data)
                    let text = String(decoding: output.value, as: UTF8.self)
                    if let range = text.range(of: #"bg=(\d+);"#, options: .regularExpression),
                       let pid = pid_t(text[range].dropFirst(3).dropLast()) {
                        once.resume((transport, pid))
                    }
                }
            }
        }
        let (transport, background) = try #require(started)
        let exited = await awaitBounded {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let queue = DispatchQueue(label: "closeTerminatesTheShellsProcessGroup")
                let source = DispatchSource.makeProcessSource(identifier: background, eventMask: .exit, queue: queue)
                source.setEventHandler {
                    source.cancel()
                    continuation.resume()
                }
                source.activate()
                transport.close()
            }
        }
        #expect(exited)
    }

    @Test func spawnFailureReportsFailed() async throws {
        let transport = InProcessPTYTransport()
        let bad = SpawnSpec(path: "/nonexistent/batty-shell", argv: ["x"], env: [:], cwd: "/", cols: 80, rows: 24)
        let event = try #require(await awaitBoundedValue {
            await withCheckedContinuation { (continuation: CheckedContinuation<TransportEvent, Never>) in
                transport.start(sessionID: UUID(), spec: bad, xpixel: 0, ypixel: 0) { continuation.resume(returning: $0) }
            }
        })
        guard case .failed(let message) = event else {
            Issue.record("expected failed, got \(event)")
            return
        }
        #expect(message.contains("/nonexistent/batty-shell"))
    }
    /// The #0811 race, forced: every non-blocking wait answers "not yet",
    /// as when the exit event beats the child becoming a zombie.
    @Test func exitNotifiedBeforeReapableStillReportsExited() async throws {
        let transport = InProcessPTYTransport(childWaiter: NotYetReapableWaiter())
        let result = try #require(await runToExit(transport, "read x; echo tail-marker; exit 4") {
            transport.sendInput(Data("go\r".utf8))
        })
        #expect(result.output.contains("tail-marker"))
        guard case .exited(let status, _) = result.exit else {
            Issue.record("no exit event: \(String(describing: result.exit))")
            return
        }
        #expect(status == 4)
    }

    @Test func childReapedElsewhereStillReportsExited() async throws {
        let waiter = ReapedElsewhereWaiter()
        let transport = InProcessPTYTransport(childWaiter: waiter)
        let result = try #require(await runToExit(transport, "read x; exit 2") {
            transport.sendInput(Data("go\r".utf8))
        })
        guard case .exited(let status, _) = result.exit else {
            Issue.record("no exit event: \(String(describing: result.exit))")
            return
        }
        #expect(status == 255)
        let pid = try #require(waiter.reapedPID)
        #expect(waitpid(pid, nil, WNOHANG) == -1 && errno == ECHILD, "no zombie")
    }

    /// The fake master is a socket whose shell end the test closes, so a
    /// write raises SIGPIPE unless the transport protected the master. The
    /// fake pid is never signalled or reaped: the transport is not closed.
    @Test func inputAfterTheShellEndClosedDoesNotRaiseSIGPIPE() throws {
        let spawner = FakePTYSpawner()
        spawner.suppressesSIGPIPE = false
        let transport = InProcessPTYTransport(spawner: spawner, childWaiter: ScriptedChildWaiter(nonBlocking: []), exitObserver: ManualProcessExitObserver())
        transport.start(sessionID: UUID(), spec: spec("unused"), xpixel: 0, ypixel: 0) { _ in }
        #expect(transport.childPID != nil)
        let shell = try #require(spawner.shell(0))
        #expect(fcntl(shell.masterFD, F_GETNOSIGPIPE) == 1)
        close(shell.shellFD)
        transport.sendInput(Data("x".utf8))
        #expect(transport.childPID != nil)
    }

    @Test func aFiveMegabytePasteReachesASlowReaderWhole() async throws {
        let paste = PasteFixture.bracketed(PasteFixture.text(bytes: 5 * 1024 * 1024))
        let reader = try PasteReader()
        let transport = InProcessPTYTransport()
        let output = LockedData()
        let exited = await awaitBounded {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                transport.start(sessionID: UUID(), spec: reader.reading(paste.count), xpixel: 0, ypixel: 0) { event in
                    if case .exited = event { continuation.resume() }
                    guard case .output(let data) = event else { return }
                    let wasReady = String(decoding: output.value, as: UTF8.self).contains("ready")
                    output.append(data)
                    guard !wasReady, String(decoding: output.value, as: UTF8.self).contains("ready") else { return }
                    transport.sendInput(paste)
                    reader.go()
                }
            }
        }
        #expect(exited)
        #expect(reader.received == paste)
    }

    @Test func largeTailBeforeExitArrivesBeforeExited() async throws {
        let transport = InProcessPTYTransport()
        let result = try #require(await runToExit(transport, "read x; seq 1 20000; echo END-MARKER; exit 0") {
            transport.sendInput(Data("go\r".utf8))
        })
        #expect(result.output.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("END-MARKER"))
        guard case .exited(let status, _) = result.exit else {
            Issue.record("no exit event: \(String(describing: result.exit))")
            return
        }
        #expect(status == 0)
    }
}

/// Never reapable without blocking: forces the fallback blocking wait.
nonisolated struct NotYetReapableWaiter: ChildWaiting {
    nonisolated func wait(pid: pid_t, blocking: Bool) -> ChildWaitResult {
        blocking ? SystemChildWaiter().wait(pid: pid, blocking: true) : .running
    }
}

/// Reaps for real, then answers as if another reaper had won the child.
nonisolated final class ReapedElsewhereWaiter: ChildWaiting, @unchecked Sendable {
    private let lock = NSLock()
    private var pid: pid_t?

    nonisolated func wait(pid: pid_t, blocking: Bool) -> ChildWaitResult {
        let result = SystemChildWaiter().wait(pid: pid, blocking: blocking)
        guard case .exited = result else { return result }
        lock.withLock { self.pid = pid }
        return .gone(errno: ECHILD)
    }

    var reapedPID: pid_t? {
        lock.withLock { pid }
    }
}

nonisolated final class LockedEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [TransportEvent] = []

    func append(_ event: TransportEvent) {
        lock.withLock { events.append(event) }
    }

    var value: [TransportEvent] {
        lock.withLock { events }
    }
}

private nonisolated final class LockedPID: @unchecked Sendable {
    private let lock = NSLock()
    private var pid: pid_t?

    var value: pid_t? {
        get { lock.withLock { pid } }
        set { lock.withLock { pid = newValue } }
    }
}
