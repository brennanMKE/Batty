// InProcessPTYTransportTests.swift

@testable import BattyKit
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
