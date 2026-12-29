// ServerRun.swift

import BattyChannelCore
import BattyCLICore
import BattyServe
import BattyXPCCore
import Darwin
import Foundation
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "ServerRun")

/// What the terminal of a `server start` or `server serve` runs in a remote terminal. `pane-gate`
/// gets it as JSON.
nonisolated struct ServerRun: Codable, Equatable {
    /// Sharing on the user's tailnet, for as long as the server runs.
    struct Share: Codable, Equatable {
        var tailscale: String
        var dnsName: String
    }

    var kind: ServerKind
    var port: UInt16
    /// The Tab's title.
    var title: String?
    /// `terminal`: shell text.
    var command: String?
    /// `static`: the folder.
    var root: String?
    var reloads = true
    /// Instead of `command`: a program and its arguments, without a shell.
    var arguments: [String]?
    var share: Share?

    var json: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // Strings, numbers and booleans only, so it can't fail; the gate refuses an empty text.
        return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    static func parse(_ json: String) -> ServerRun? { try? JSONDecoder().decode(ServerRun.self, from: Data(json.utf8)) }
}

/// Runs a server in the foreground of its terminal, and with `share` a `tailscale serve` beside it.
/// The share never outlives the server.
nonisolated struct ServerRunner: Sendable {
    var isAnswering: @Sendable (UInt16) -> Bool = { LoopbackListener.isAnswering(on: $0) }
    var isAnsweringOnIPv4: @Sendable (UInt16) -> Bool = { LoopbackListener.isAnsweringOnIPv4(on: $0) }
    var pause: @Sendable () -> Void = { usleep(200_000) }
    /// The terminal can be gone, which `FileHandle` would answer with an exception.
    var write: @Sendable (Data) -> Void = { try? FileHandle.standardOutput.write(contentsOf: $0) }
    var signals = ServerSignals()

    /// Returns the server's own exit code, or 128 plus the signal that ended it.
    func run(_ run: ServerRun, shell: String) -> Int32 {
        if let title = run.title { write(Data("\u{1B}]2;\(title)\u{07}".utf8)) }
        // A shell that takes the terminal leaves this process in the background, where writing and
        // the end of the shell could stop it.
        signal(SIGTTOU, SIG_IGN)
        signal(SIGTTIN, SIG_IGN)
        switch run.kind {
        case .static:
            return serveFolder(run)
        case .terminal, .photon, .external:
            let launch: (path: String, arguments: [String])
            if let arguments = run.arguments, let path = arguments.first {
                launch = (path, arguments)
            } else if let command = run.command {
                launch = CommandShell.launch(command, shell: shell)
            } else {
                return ExitStatus.notStarted
            }
            return runProgram(launch.path, launch.arguments, run)
        }
    }

    private enum ExitStatus {
        static let failure: Int32 = 1
        static let notStarted: Int32 = 127
    }

    private func say(_ text: String) { write(Data("\r\nbatty: \(text)\r\n".utf8)) }

    private func runProgram(_ path: String, _ arguments: [String], _ run: ServerRun) -> Int32 {
        let server = ServerChild()
        // Whoever has the port before the server starts isn't the server.
        let isTaken = run.share != nil && isAnswering(run.port)
        if isTaken { say("port \(run.port) is in use by another program, so it isn't shared on your tailnet.") }
        let share = isTaken ? nil : run.share.map { ServerShare($0, port: run.port, runner: self) }
        signals.watch { number in
            // The page goes first, so that nothing is shared while a server takes its time to end.
            share?.end()
            // The terminal itself sends Ctrl-C to the server.
            if number != SIGINT, number != SIGQUIT { server.pass(number) }
        }
        guard let error = server.start(path, arguments) else {
            share?.begin()
            let status = server.wait()
            share?.end()
            share?.wait()
            return status
        }
        say("\(path) can't be started: \(String(cString: strerror(error)))")
        return ExitStatus.notStarted
    }

    private func serveFolder(_ run: ServerRun) -> Int32 {
        guard let root = run.root, let resolver = StaticFilePathResolver(root: URL(fileURLWithPath: root)) else {
            say(StaticServerError.notADirectory(run.root ?? "").message)
            return ExitStatus.failure
        }
        let stopped = DispatchSemaphore(value: 0)
        let number = OSAllocatedUnfairLock<Int32>(initialState: 0)
        signals.watch { signal in
            number.withLock { $0 = signal }
            stopped.signal()
        }
        let server = StaticFileServer(resolver: resolver, injectsReloadScript: run.reloads)
        if let share = run.share {
            server.setAllowedHosts(TailnetURL.hostHeaders(for: TailnetURL.make(dnsName: share.dnsName, port: run.port)))
        }
        if case .failure(let error) = server.startAndWait(port: run.port) {
            say(error.message)
            return ExitStatus.failure
        }
        let watcher = run.reloads ? FSEventsDirectoryWatcher(root: resolver.rootRealPath) : nil
        let reload = ReloadBurst { server.broadcastReload() }
        watcher?.start { _ in reload.note() }
        write(Data("Serving \(ChannelText.clean(resolver.rootRealPath))\r\nhttp://127.0.0.1:\(run.port)/\r\nPress Ctrl-C to stop.\r\n".utf8))
        let share = run.share.map { ServerShare($0, port: run.port, runner: self) }
        share?.begin()
        stopped.wait()
        share?.end()
        watcher?.stop()
        server.stopAndWait()
        share?.wait()
        return 128 + number.withLock { $0 }
    }
}

/// Reports a burst of file changes once, when it is over.
nonisolated private final class ReloadBurst: @unchecked Sendable {
    private static let quietTime = DispatchTimeInterval.milliseconds(150)
    private let queue = DispatchQueue(label: "co.sstools.batty.cli.reload")
    private let action: @Sendable () -> Void
    private var pending: DispatchWorkItem?

    init(action: @escaping @Sendable () -> Void) { self.action = action }

    func note() {
        queue.async { [self] in
            pending?.cancel()
            let work = DispatchWorkItem(block: action)
            pending = work
            queue.asyncAfter(deadline: .now() + Self.quietTime, execute: work)
        }
    }
}

extension StaticFileServer {
    /// So that the port is free when the terminal has ended.
    nonisolated fileprivate func stopAndWait() {
        let done = DispatchSemaphore(value: 0)
        stop()
        Task.detached {
            await self.waitUntilStopped()
            done.signal()
        }
        done.wait()
    }

    nonisolated fileprivate func startAndWait(port: UInt16) -> Result<UInt16, StaticServerError> {
        let done = DispatchSemaphore(value: 0)
        let result = OSAllocatedUnfairLock<Result<UInt16, StaticServerError>>(initialState: .failure(.bindFailed("stopped")))
        Task.detached {
            do throws(StaticServerError) {
                let bound = try await self.start(port: port)
                result.withLock { $0 = .success(bound) }
            } catch {
                result.withLock { $0 = .failure(error) }
            }
            done.signal()
        }
        done.wait()
        return result.withLock { $0 }
    }
}

/// The signals that end a terminal's program, handled on a thread of their own.
nonisolated struct ServerSignals: Sendable {
    var watch: @Sendable (@escaping @Sendable (Int32) -> Void) -> Void = { handler in
        let queue = DispatchQueue(label: "co.sstools.batty.cli.server-signals")
        for number in [SIGINT, SIGQUIT, SIGTERM, SIGHUP] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
            source.setEventHandler { handler(number) }
            source.resume()
            Self.sources.withLockUnchecked { $0.append(source) }
        }
    }

    private static let sources = OSAllocatedUnfairLock<[any DispatchSourceSignal]>(uncheckedState: [])
}

/// A child that starts as if this process had never ignored a signal, with no descriptor but the
/// ones given. `Process` won't do: it starts a child in a group of its own, which can't read from
/// the terminal.
nonisolated enum ServerSpawn {
    static func spawn(_ path: String, _ arguments: [String], ownSession: Bool = false, descriptors: [Int32: Int32] = [0: 0, 1: 1, 2: 2]) -> Result<pid_t, POSIXError> {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }
        for (target, source) in descriptors { posix_spawn_file_actions_adddup2(&actions, source, target) }
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for number in [SIGINT, SIGQUIT, SIGTERM, SIGHUP, SIGTTOU, SIGTTIN, SIGPIPE] { sigaddset(&defaults, number) }
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        var mask = sigset_t()
        sigemptyset(&mask)
        posix_spawnattr_setsigmask(&attributes, &mask)
        var flags = POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT
        if ownSession { flags |= Int32(POSIX_SPAWN_SETSID) }
        posix_spawnattr_setflags(&attributes, Int16(flags))

        var pointers = arguments.map { strdup($0) } + [nil]
        defer { pointers.forEach { free($0) } }
        var pid: pid_t = 0
        let error = posix_spawn(&pid, path, &actions, &attributes, &pointers, environ)
        return error == 0 ? .success(pid) : .failure(POSIXError(POSIXErrorCode(rawValue: error) ?? .EINVAL))
    }

    /// Waits until `pid`, a child, has ended. `ended` runs before its number can be used again.
    static func wait(for pid: pid_t, ended: () -> Void = {}) -> Int32 {
        var info = siginfo_t()
        while waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) != 0, errno == EINTR {}
        ended()
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0, errno == EINTR {}
        let signal = status & 0x7F
        return signal == 0 ? (status >> 8) & 0xFF : 128 + signal
    }
}

/// The server's own program.
nonisolated private final class ServerChild: Sendable {
    private struct State {
        var pid: pid_t?
        /// Came before the child was there.
        var waiting: [Int32] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// The `errno` when it can't be started.
    func start(_ path: String, _ arguments: [String]) -> Int32? {
        state.withLock { state in
            switch ServerSpawn.spawn(path, arguments) {
            case .failure(let error): return error.code.rawValue
            case .success(let pid):
                state.pid = pid
                state.waiting.forEach { Self.send($0, to: pid) }
                return nil
            }
        }
    }

    func pass(_ number: Int32) {
        state.withLock { state in
            guard let pid = state.pid else { return state.waiting.append(number) }
            Self.send(number, to: pid)
        }
    }

    /// An interactive shell leads a group of its own, with the programs it started in it.
    private static func send(_ number: Int32, to pid: pid_t) {
        if getpgid(pid) == pid { ProcessSignal.send(number, toGroup: pid) } else { ProcessSignal.send(number, toPid: pid) }
    }

    func wait() -> Int32 {
        guard let pid = state.withLock({ $0.pid }) else { return 0 }
        return ServerSpawn.wait(for: pid) { state.withLock { $0.pid = nil } }
    }
}

/// `tailscale serve` without `--bg`, from when the server answers until `end`.
///
/// A small shell holds it and ends it as soon as the pipe to this process closes. So the mapping
/// also goes when this process is killed, which no signal handler here would see. When the shell is
/// killed, this process ends what it held.
nonisolated final class ServerShare: @unchecked Sendable {
    /// The shell has a session of its own, so nothing here depends on the terminal, and `kill 0`
    /// reaches only what it started. That can be two processes: the `tailscale` that Tailscale's app
    /// installs is a script that starts the real one and waits.
    static let holder = #""$@" </dev/null & p=$!; exec >/dev/null 2>&1; read -r x; trap '' TERM; kill 0; wait "$p""#

    private let share: ServerRun.Share
    private let port: UInt16
    private let runner: ServerRunner
    private let lock = NSLock()
    private var isOver = false
    /// Writes to nobody; closing it ends the share.
    private var hold: FileHandle?
    private let ended = DispatchGroup()

    init(_ share: ServerRun.Share, port: UInt16, runner: ServerRunner) {
        self.share = share
        self.port = port
        self.runner = runner
    }

    func begin() {
        ended.enter()
        Thread.detachNewThread { [self] in
            run()
            ended.leave()
        }
    }

    func end() {
        lock.withLock {
            isOver = true
            try? hold?.close()
            hold = nil
        }
    }

    func wait() { ended.wait() }

    private var isEnding: Bool { lock.withLock { isOver } }

    private func run() {
        while !runner.isAnswering(port) {
            if isEnding { return }
            runner.pause()
        }
        let host = runner.isAnsweringOnIPv4(port) ? "127.0.0.1" : "localhost"
        let (input, output) = (Pipe(), Pipe())
        let arguments = ["/bin/sh", "-c", Self.holder, "tailscale", share.tailscale] + TailscaleArgs.serveInForeground(port: port, host: host)
        let started = lock.withLock { () -> Result<pid_t, POSIXError>? in
            guard !isOver else { return nil }
            let writing = output.fileHandleForWriting.fileDescriptor
            let result = ServerSpawn.spawn("/bin/sh", arguments, ownSession: true,
                                           descriptors: [0: input.fileHandleForReading.fileDescriptor, 1: writing, 2: writing])
            if case .success = result { hold = input.fileHandleForWriting }
            return result
        }
        // So that reading ends with the child.
        try? output.fileHandleForWriting.close()
        try? input.fileHandleForReading.close()
        switch started {
        case nil: return
        case .failure(let error):
            logger.error("sharing couldn't start: \(error.code.rawValue, privacy: .public)")
            return runner.write(Data("\r\nbatty: the page can't be shared: \(error.localizedDescription)\r\n".utf8))
        case .success(let pid):
            ended.enter()
            Thread.detachNewThread { [self] in
                while case let data = output.fileHandleForReading.availableData, !data.isEmpty { runner.write(data) }
                if !isEnding { runner.write(Data("\r\nbatty: the page isn't shared on your tailnet; the server goes on running.\r\n".utf8)) }
                end()
                ended.leave()
            }
            // The group keeps its number until the shell is reaped, so nothing else can have it.
            _ = ServerSpawn.wait(for: pid) { ProcessSignal.send(SIGTERM, toGroup: pid) }
        }
    }
}
