// InProcessPTYTransport.swift

import Darwin
import Foundation
import HostProtocol
import OSLog
import PTYShim
import BattySystemSupport
import BattyXPCCore
import BattyServe
import BattyPaneModel
import BattyCLICore

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "InProcessPTYTransport")

/// A PTY this process owns, read and written outside libghostty. Its
/// Terminal Session ends with the app, so `attach` is unsupported. All state
/// lives on `queue`, apart from `livePID`.
nonisolated package final class InProcessPTYTransport: TerminalTransport, @unchecked Sendable {
    package let keepsRunningAfterQuit = false

    package static let readChunk = 64 * 1024

    private let spawner: any PTYSpawner
    private let queue: DispatchQueue
    private var child: SpawnedChild?
    private var readSource: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    private var writeSourceSuspended = true
    private var reaper: ChildReaper?
    private let childWaiter: any ChildWaiting
    private let exitObserver: any ProcessExitObserving
    private let blockingQueue: DispatchQueue
    private var input = PTYInputQueue()
    private var events: (@Sendable (TransportEvent) -> Void)?
    private var startedAt: DispatchTime = .now()
    private let pidLock = NSLock()
    private var livePID: pid_t?
    private var closed = false
    private var reaped = false
    /// Kept until the child is reaped, so closing a Tab never leaves a zombie.
    private var keepAlive: InProcessPTYTransport?
    /// Called on `queue` once the child is reaped, whether or not the
    /// transport was closed first. Tests await it.
    private let onReaped: (@Sendable (_ pid: pid_t, _ exitCode: Int32) -> Void)?

    package init(
        spawner: any PTYSpawner = ShimPTYSpawner(),
        label: String = "co.sstools.Batty.InProcessPTYTransport",
        childWaiter: any ChildWaiting = SystemChildWaiter(),
        exitObserver: any ProcessExitObserving = DispatchProcessExitObserver(),
        blockingQueue: DispatchQueue = .global(qos: .utility),
        onReaped: (@Sendable (pid_t, Int32) -> Void)? = nil
    ) {
        self.spawner = spawner
        self.childWaiter = childWaiter
        self.exitObserver = exitObserver
        self.blockingQueue = blockingQueue
        self.queue = DispatchQueue(label: label)
        self.onReaped = onReaped
    }

    var childPID: pid_t? {
        queue.sync { child?.pid }
    }

    package var shellPID: pid_t? {
        pidLock.withLock { livePID }
    }

    package func start(sessionID: UUID, spec: SpawnSpec, xpixel: UInt16, ypixel: UInt16, events: @escaping @Sendable (TransportEvent) -> Void) {
        queue.async { [self] in
            guard child == nil, !closed else { return }
            self.events = events
            let spawned: SpawnedChild
            do {
                spawned = try spawner.spawn(spec, xpixel: xpixel, ypixel: ypixel)
            } catch {
                logger.error("spawn failed session=\(sessionID, privacy: .public) path=\(spec.path, privacy: .public): \(String(describing: error), privacy: .public)")
                events(.failed("Couldn't start \(spec.path): \(error)"))
                return
            }
            child = spawned
            pidLock.withLock { livePID = spawned.pid }
            startedAt = .now()
            keepAlive = self
            logger.info("spawned session=\(sessionID, privacy: .public) pid=\(spawned.pid, privacy: .public)")
            let fd = spawned.masterFD
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            SIGPIPESuppression.apply(to: fd)

            let read = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            read.setEventHandler { [weak self] in self?.readAvailable() }
            read.setCancelHandler { Darwin.close(fd) }
            readSource = read

            let write = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
            write.setEventHandler { [weak self] in self?.flushWrites() }
            writeSource = write

            read.resume()
            reaper = ChildReaper.watch(pid: spawned.pid, queue: queue, waiter: childWaiter, exitObserver: exitObserver, blockingQueue: blockingQueue) { [weak self] outcome in
                self?.childReaped(outcome)
            }
        }
    }

    package func attach(sessionID: UUID, events: @escaping @Sendable (TransportEvent) -> Void) {
        queue.async {
            events(.failed("This terminal can't be reattached."))
        }
    }

    package func sendInput(_ data: Data) {
        guard !data.isEmpty else { return }
        queue.async { [self] in
            guard !closed, !reaped, let child, readSource != nil else { return }
            if input.cancels(data) {
                finishWrite(input.interrupt(with: data, master: child.masterFD))
                return
            }
            let wasDropping = input.isDroppingSmallWrites
            let refused = input.accept(data)
            if input.isDroppingSmallWrites, !wasDropping {
                logger.notice("input dropped pid=\(child.pid, privacy: .public) waiting=\(self.input.count, privacy: .public)")
            }
            if refused {
                logger.notice("input refused pid=\(child.pid, privacy: .public) waiting=\(self.input.count, privacy: .public)")
                events?(.inputRefused)
            }
            if writeSourceSuspended { flushWrites() }
        }
    }

    package func resize(cols: UInt16, rows: UInt16, xpixel: UInt16, ypixel: UInt16) {
        queue.async { [self] in
            guard let child, !reaped, !closed else { return }
            let result = batty_pty_set_size(child.masterFD, cols, rows, xpixel, ypixel)
            if result != 0 {
                logger.error("TIOCSWINSZ failed pid=\(child.pid, privacy: .public) errno=\(result, privacy: .public)")
            }
        }
    }

    /// Ends the Terminal Session the way libghostty's exec backend does:
    /// SIGHUP to the shell's process group (the shell leads its own, by
    /// `setsid`), and the master closed so the tty hangs up. The reaper then
    /// reaps the shell. Unlike the exec backend, which repeats `killpg`
    /// until the shell is reaped, this signals once, so a group member that
    /// ignores SIGHUP outlives the Tab.
    package func close() {
        queue.async { [self] in
            guard !closed else { return }
            closed = true
            events = nil
            input.removeAll()
            if let child, !reaped {
                ProcessSignal.send(SIGHUP, toGroup: child.pid)
            }
            cancelIOSources()
            if child == nil { keepAlive = nil }
        }
    }

    package func detach() {}

    package func forget() {}

    private func readAvailable() {
        guard let child else { return }
        var buffer = [UInt8](repeating: 0, count: Self.readChunk)
        for _ in 0..<4 {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(child.masterFD, $0.baseAddress, Self.readChunk) }
            if count > 0 {
                events?(.output(Data(buffer[0..<count])))
                continue
            }
            if count < 0, errno == EAGAIN || errno == EINTR { return }
            // 0 or EIO: every slave fd is closed.
            cancelIOSources()
            return
        }
    }

    private func flushWrites() {
        guard let child, readSource != nil else { return }
        finishWrite(input.write(to: child.masterFD))
    }

    private func finishWrite(_ outcome: PTYInputQueue.WriteOutcome) {
        if case .waiting = outcome {
            if writeSourceSuspended {
                writeSourceSuspended = false
                writeSource?.resume()
            }
            return
        }
        if case .failed(let code) = outcome {
            logger.error("write to master failed pid=\(self.child?.pid ?? -1, privacy: .public) errno=\(code, privacy: .public)")
            input.removeAll()
        }
        if !writeSourceSuspended {
            writeSourceSuspended = true
            writeSource?.suspend()
        }
    }

    private func childReaped(_ outcome: ReapOutcome) {
        guard let child, !reaped else { return }
        reaped = true
        pidLock.withLock { livePID = nil }
        let elapsed = (DispatchTime.now().uptimeNanoseconds - startedAt.uptimeNanoseconds) / 1_000_000
        let code = outcome.exitCode
        logger.info("reaped pid=\(child.pid, privacy: .public) code=\(code, privacy: .public)")
        // Output written just before exit is still in the PTY.
        if readSource != nil { readAvailableToEnd() }
        cancelIOSources()
        reaper = nil
        events?(.exited(status: code, runtimeMilliseconds: elapsed))
        events = nil
        onReaped?(child.pid, code)
        keepAlive = nil
    }

    private func readAvailableToEnd() {
        while readSource != nil {
            guard let child else { return }
            var buffer = [UInt8](repeating: 0, count: Self.readChunk)
            let count = buffer.withUnsafeMutableBytes { Darwin.read(child.masterFD, $0.baseAddress, Self.readChunk) }
            if count > 0 {
                events?(.output(Data(buffer[0..<count])))
            } else {
                return
            }
        }
    }

    private func cancelIOSources() {
        if let writeSource {
            if writeSourceSuspended {
                writeSourceSuspended = false
                writeSource.resume()
            }
            writeSource.cancel()
            self.writeSource = nil
        }
        readSource?.cancel()
        readSource = nil
    }
}
