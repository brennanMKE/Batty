// ServerRealShellTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyHostTerminals
@testable import BattySystemSupport
@testable import BattyKitTestSupport
import Darwin
import Foundation
import HostProtocol
import Testing

/// A real `/bin/zsh` on a pseudo-terminal, with a home of its own. Its prompts
/// are numbered: `prompt1> `, `prompt2> ` and so on.
private nonisolated final class RealShell: @unchecked Sendable {
    let folder: URL
    let transport = InProcessPTYTransport()
    private let lock = NSLock()
    private var text = Data()
    private var waiters: [(needle: String, times: Int, resume: @Sendable () -> Void)] = []
    private var gate: Int32 = -1

    init() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "RealShell-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // `/etc/zshrc` sets HISTFILE; written when the shell ends, it would bring the folder back.
        // After a command, `hook.sh` runs in front until `openGate`, if there is a gate.
        try Data("""
        unset HISTFILE
        typeset -i n=0
        numbered() { (( n++ )); if (( n > 1 )) && [[ -p $HOME/gate ]]; then /bin/sh $HOME/hook.sh; fi; PROMPT="prompt$n> " }
        precmd_functions=(numbered)
        """.utf8).write(to: folder.appending(path: ".zshrc"))
        try Data("echo hooked; read line < $HOME/gate\n".utf8).write(to: folder.appending(path: "hook.sh"))
        // `cat` would swallow a line that is typed too early.
        try Data("echo \"run=$$;\"; exec /bin/cat\n".utf8).write(to: folder.appending(path: "serve.sh"))
    }

    deinit {
        if gate >= 0 { close(gate) }
        transport.close()
        try? FileManager.default.removeItem(at: folder)
    }

    var command: String { "/bin/sh $HOME/serve.sh" }

    func start() {
        let spec = SpawnSpec(
            path: "/bin/zsh", argv: ["-zsh"],
            env: ["PATH": "/usr/bin:/bin", "HOME": folder.path, "ZDOTDIR": folder.path, "TERM": "dumb"],
            cwd: folder.path, cols: 200, rows: 50)
        transport.start(sessionID: UUID(), spec: spec, xpixel: 0, ypixel: 0) { [weak self] event in
            guard case .output(let data) = event else { return }
            self?.append(data)
        }
    }

    func makeGate() throws {
        let path = folder.appending(path: "gate").path
        guard mkfifo(path, 0o600) == 0 else { throw POSIXError(.EIO) }
        gate = open(path, O_RDWR)
        #expect(gate >= 0)
    }

    func openGate() {
        #expect(write(gate, "go\n", 3) == 3)
    }

    private func append(_ data: Data) {
        let due = lock.withLock {
            text.append(data)
            let due = waiters.filter { count($0.needle) >= $0.times }
            waiters.removeAll { count($0.needle) >= $0.times }
            return due
        }
        for waiter in due { waiter.resume() }
    }

    private func count(_ needle: String) -> Int {
        String(decoding: text, as: UTF8.self).components(separatedBy: needle).count - 1
    }

    var output: String { lock.withLock { String(decoding: text, as: UTF8.self) } }

    /// Returns once the shell's output holds `needle`; false at the hang guard.
    func shows(_ needle: String, times: Int = 1) async -> Bool {
        await awaitBounded {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let once = ResumeOnce(continuation)
                let isThere = self.lock.withLock {
                    if self.count(needle) >= times { return true }
                    self.waiters.append((needle, times, { once.resume(()) }))
                    return false
                }
                if isThere { once.resume(()) }
            }
        }
    }

    func type(_ line: String) { transport.sendInput(Data((line + "\r").utf8)) }
    func pressControlC() { transport.sendInput(Data([3])) }
}

/// Sends SIGINT as Control-C in the shell's own terminal, so that it reaches
/// nothing else. A stop that needs a stronger signal fails its test.
private final class ControlCSignaller: ProcessSignalling {
    let shell: RealShell
    private(set) var signals: [Int32] = []

    init(_ shell: RealShell) { self.shell = shell }

    func signal(_ target: StopTarget, _ sig: Int32) -> Int32 {
        signals.append(sig)
        guard sig == SIGINT else { return EPERM }
        shell.pressControlC()
        return 0
    }

    func isAlive(_ target: StopTarget) -> Bool { SystemProcessSignaller().isAlive(target) }
}

/// Stop and Restart against a real zsh and the live process table (#1129).
/// The clock moves only once the shell has shown what a step waits for.
@MainActor
struct ServerRealShellTests {
    let clock = TestClock()
    let sink = FakeServerTerminalSink()
    private let shell: RealShell
    private let signaller: ControlCSignaller

    init() throws {
        shell = try RealShell()
        signaller = ControlCSignaller(shell)
    }

    /// An entry whose command runs in the shell and listens on no port.
    private func running() async throws -> ServerEntry {
        shell.start()
        try #require(await shell.shows("prompt1> "), "\(shell.output)")
        sink.reportedShellPID = shell.transport.shellPID
        sink.onRun = { [shell] in shell.type($0) }
        let backend = TerminalTabServerBackend(tabID: UUID(), command: shell.command, workingDirectory: nil, lookup: { [sink] _ in sink })
        let entry = ServerEntry(
            port: 5173, backend: backend, clock: clock, scanner: FakePortScanner(), probe: FakeHTTPProbe(),
            commandLineProvider: { _ in nil }, signaller: signaller, processTable: SystemProcessTable(), opener: { _ in })
        entry.setUp(visible: true)
        await clock.waitForSleepers(1)
        sink.fireWillType()
        shell.type(shell.command)
        try #require(await shell.shows("run="), "\(shell.output)")
        await entry.performTick()
        return entry
    }

    @Test func restartTypesTheCommandAgainAtThePrompt() async throws {
        let entry = try await running()
        defer { entry.tearDown() }
        let restart = entry.restart()
        #expect(await shell.shows("prompt2> "))
        #expect(await drive(restart, clock: clock) == nil)
        #expect(sink.ran == [shell.command])
        #expect(entry.stopSignal == SIGINT)
        #expect(entry.state == .starting)

        // The second run is a job of its own, and one stop ends it.
        try #require(await shell.shows("run=", times: 2), "\(shell.output)")
        let stop = entry.stop()
        #expect(await shell.shows("prompt3> "))
        #expect(await drive(stop, clock: clock) == nil)
        #expect(entry.state == .stopped(exitCode: nil, reason: .requested))
        #expect(shell.output.components(separatedBy: "run=").count == 3)
        #expect(signaller.signals == [SIGINT, SIGINT])
    }

    /// The prompt runs a program that takes 10 s, longer than any fixed wait.
    @Test func restartTypesNothingIntoASlowPromptAndWaitsForIt() async throws {
        try shell.makeGate()
        let entry = try await running()
        defer { entry.tearDown() }
        let restart = entry.restart()
        #expect(await shell.shows("hooked"))
        sink.finish(130)
        for _ in 0..<40 {
            try #require(await clock.waitForSleepers(2), "Restart gave up on the prompt")
            await clock.advance(by: .milliseconds(250))
        }
        #expect(await clock.waitForSleepers(2))
        #expect(sink.ran.isEmpty, "typed into the prompt's program")
        shell.openGate()
        #expect(await shell.shows("prompt2> "))
        #expect(await drive(restart, clock: clock) == nil)
        #expect(sink.ran == [shell.command])
        #expect(signaller.signals == [SIGINT])
    }
}
