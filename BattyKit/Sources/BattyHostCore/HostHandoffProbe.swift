// HostHandoffProbe.swift

import Darwin
import Foundation
import os

nonisolated private let logger = Logger(subsystem: HostLogging.subsystem, category: "HostHandoffProbe")

/// Runs `<candidate> --handoff-versions` with stdout on a pipe and nothing
/// else inherited, and reads its one line. A child that hasn't exited
/// within the timeout is killed, even after it closed stdout; the child is
/// always reaped by its pid.
public nonisolated struct ProcessHandoffProbe: HandoffProbing {
    private let scheduler: any HostScheduling
    private let queue: DispatchQueue
    private let arguments: [String]
    private let onEndOfOutput: (@Sendable () -> Void)?

    /// `onEndOfOutput` runs on `queue` when the child closes stdout; nil in
    /// production.
    public init(scheduler: any HostScheduling, queue: DispatchQueue = DispatchQueue(label: "co.sstools.Batty.HostHandoffProbe"), arguments: [String] = ["--handoff-versions"], onEndOfOutput: (@Sendable () -> Void)? = nil) {
        self.scheduler = scheduler
        self.queue = queue
        self.arguments = arguments
        self.onEndOfOutput = onEndOfOutput
    }

    public func probe(path: String, timeout: TimeInterval, completion: @escaping @Sendable (HandoffProbeResult) -> Void) {
        var pipeFDs: [Int32] = [-1, -1]
        guard pipe(&pipeFDs) == 0 else {
            completion(.spawnFailed(errno))
            return
        }
        let readFD = pipeFDs[0]
        let writeFD = pipeFDs[1]
        // Another thread's fork must not inherit the write end, or EOF
        // waits for that child too.
        _ = fcntl(readFD, F_SETFD, FD_CLOEXEC)
        _ = fcntl(writeFD, F_SETFD, FD_CLOEXEC)
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, writeFD, 1)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
        // Without the job's service name the probe can't be mistaken for
        // the launchd job by anything that reads it.
        let environment = ProcessInfo.processInfo.environment.filter { $0.key != "XPC_SERVICE_NAME" }.map { "\($0.key)=\($0.value)" }
        let argv = ([path] + arguments).map { strdup($0) } + [nil]
        let envp = environment.map { strdup($0) } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, path, &actions, &attributes, argv, envp)
        Darwin.close(writeFD)
        guard rc == 0 else {
            Darwin.close(readFD)
            completion(.spawnFailed(rc))
            return
        }
        let run = ProbeRun(pid: pid, readFD: readFD, queue: queue, onEndOfOutput: onEndOfOutput, completion: completion)
        run.timer = scheduler.schedule(after: timeout, on: queue) { run.timedOut() }
        run.start()
    }
}

private nonisolated final class ProbeRun: @unchecked Sendable {
    let pid: pid_t
    let readFD: Int32
    let queue: DispatchQueue
    let onEndOfOutput: (@Sendable () -> Void)?
    let completion: @Sendable (HandoffProbeResult) -> Void
    var timer: HostScheduledWork?
    private var source: DispatchSourceRead?
    private var output = Data()
    private var killed = false
    private var done = false
    private var reaped = false

    init(pid: pid_t, readFD: Int32, queue: DispatchQueue, onEndOfOutput: (@Sendable () -> Void)?, completion: @escaping @Sendable (HandoffProbeResult) -> Void) {
        self.pid = pid
        self.readFD = readFD
        self.queue = queue
        self.onEndOfOutput = onEndOfOutput
        self.completion = completion
    }

    func start() {
        queue.async { [self] in
            let source = DispatchSource.makeReadSource(fileDescriptor: readFD, queue: queue)
            source.setEventHandler { [self] in readAvailable() }
            source.setCancelHandler { [readFD] in Darwin.close(readFD) }
            self.source = source
            source.resume()
        }
    }

    private func readAvailable() {
        var buffer = [UInt8](repeating: 0, count: 4096)
        let count = buffer.withUnsafeMutableBytes { Darwin.read(readFD, $0.baseAddress, $0.count) }
        if count > 0 {
            if output.count < 64 * 1024 { output.append(contentsOf: buffer[0..<count]) }
            return
        }
        if count < 0, errno == EAGAIN || errno == EINTR { return }
        finish()
    }

    /// A plain `kill` of our own unreaped child: `HostSupervisorDependencies
    /// .signalGroup` signals process groups, and the probe stays in ours.
    func timedOut() {
        guard !reaped, !killed, pid > 0 else { return }
        killed = true
        logger.error("probe pid=\(self.pid, privacy: .public) didn't answer; killing it")
        kill(pid, SIGKILL)
    }

    /// EOF: the child closed stdout, but it may still be running. Wait off
    /// the queue for it to exit without reaping it, so the timer stays able
    /// to kill it and its pid can't be reused before `reap()`.
    private func finish() {
        guard !done else { return }
        done = true
        source?.cancel()
        source = nil
        onEndOfOutput?()
        let pid = pid
        DispatchQueue.global().async { [self] in
            var info = siginfo_t()
            while waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) < 0, errno == EINTR {}
            queue.async { self.reap() }
        }
    }

    private func reap() {
        reaped = true
        timer?.cancel()
        timer = nil
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0, errno == EINTR {}
        if !killed, let reply = HostHandoffProbeReply.parse(output) {
            completion(.reply(reply))
        } else {
            completion(.noAnswer(killed ? "timed out" : "unparseable output (\(output.count) bytes)"))
        }
    }
}
