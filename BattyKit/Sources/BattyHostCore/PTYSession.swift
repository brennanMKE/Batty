// PTYSession.swift

import Darwin
import Foundation
import HostProtocol
import os

nonisolated private let logger = Logger(subsystem: HostLogging.subsystem, category: "PTYSession")

/// One Terminal Session the helper owns: the master, its output ring and the
/// client it streams to. Confined to the supervisor's queue.
nonisolated final class PTYSession: @unchecked Sendable {
    static let readChunk = HostFrame.maxDataChunk

    let id: UUID
    let pid: pid_t
    let createdAt: Date
    private let startedUptime: UInt64
    private let queue: DispatchQueue
    private(set) var masterFD: Int32
    private var readSource: DispatchSourceRead?
    private var readSuspended = false
    private var writeSource: DispatchSourceWrite?
    private var writeSourceSuspended = true
    private var input: PTYInputQueue
    private(set) var ring: ByteRing
    private(set) var modes = OutputModeTracker()
    private var scanner = TerminalAlertScanner()
    /// What rang while no client was attached.
    var missedAlerts: MissedAlerts?
    var cols: UInt16
    var rows: UInt16
    var clientMetadata: Data?
    var attachedClient: HostClientConnection?
    private(set) var exitStatus: Int32?
    var closing = false
    var receipt: InputReceipt
    var watch: HostScheduledWork?
    var unclaimedTimer: HostScheduledWork?
    /// The scheduler's `uptime` at which the unclaimed timer fires.
    var unclaimedDeadline: Duration?

    /// Each chunk read from the master, after it went into the ring.
    var onOutput: ((PTYSession, Data) -> Void)?

    init(id: UUID, child: SpawnedChild, cols: UInt16, rows: UInt16, createdAt: Date, ringCapacity: Int, clientMetadata: Data?, input: PTYInputQueue = PTYInputQueue(), receipt: InputReceipt = InputReceipt(), queue: DispatchQueue) {
        self.id = id
        self.pid = child.pid
        self.input = input
        self.receipt = receipt
        self.masterFD = child.masterFD
        SIGPIPESuppression.apply(to: child.masterFD)
        self.cols = cols
        self.rows = rows
        self.createdAt = createdAt
        self.ring = ByteRing(capacity: ringCapacity)
        self.clientMetadata = clientMetadata
        self.queue = queue
        self.startedUptime = DispatchTime.now().uptimeNanoseconds
    }

    /// A Terminal Session handed over across exec (#0716), on the master
    /// it inherited (or -1). Call `start()` when the master is valid.
    init(restoring state: HostHandoffState.Session, queue: DispatchQueue) {
        self.id = state.id
        self.pid = state.pid
        self.masterFD = state.masterFD
        if state.masterFD >= 0 { SIGPIPESuppression.apply(to: state.masterFD) }
        self.cols = state.cols
        self.rows = state.rows
        self.createdAt = state.createdAt
        self.startedUptime = state.startedUptimeNanoseconds
        self.ring = ByteRing(capacity: state.ring.capacity, restoring: state.ring.contents, totalWritten: state.ring.totalWritten)
        self.modes = state.modes
        self.missedAlerts = state.missedAlerts
        self.clientMetadata = state.clientMetadata
        self.exitStatus = state.exitStatus
        self.closing = state.closing
        self.input = PTYInputQueue(waiting: state.pendingInput, written: state.writtenPaste)
        self.receipt = InputReceipt(stream: state.inputStream, count: state.inputReceived)
        self.queue = queue
        // The output can go on in the middle of a sequence, whose end alone
        // would read as a bell.
        scanner.feed(state.ring.contents.suffix(ReplayBoundary.unfinishedCount(state.ring.contents))) { _, _ in }
    }

    func handoffState(unclaimedDeadline: Date?) -> HostHandoffState.Session {
        HostHandoffState.Session(id: id, pid: pid, masterFD: masterFD, cols: cols, rows: rows, createdAt: createdAt, startedUptimeNanoseconds: startedUptime, clientMetadata: clientMetadata, exitStatus: exitStatus, closing: closing, pendingInput: input.waiting, writtenPaste: input.written, inputStream: receipt.stream, inputReceived: receipt.count, unclaimedDeadline: unclaimedDeadline, ring: HostHandoffState.Ring(capacity: ring.capacity, contents: ring.contents(), totalWritten: ring.totalWritten), modes: modes, missedAlerts: missedAlerts)
    }

    /// Forgets the master without closing it, for a session whose
    /// descriptor turned out invalid after a handoff.
    func abandonMaster() {
        masterFD = -1
        input.removeAll()
    }

    /// Writes input that was already waiting when this session began: handed
    /// over, or typed before its shell could start.
    func flushEarlierInput() {
        if !input.isEmpty { flushInput() }
    }

    deinit {
        // A dispatch source released while suspended or never resumed aborts
        // the process.
        closeMaster()
    }

    var isExited: Bool { exitStatus != nil }
    var isReadingSuspended: Bool { readSuspended }

    var runtimeMilliseconds: UInt64 {
        (DispatchTime.now().uptimeNanoseconds - startedUptime) / 1_000_000
    }

    /// The ring as a client should replay it (``OutputModeTracker/replay(of:)``).
    func replaySnapshot() -> Data {
        modes.replay(of: ring.contents())
    }

    func info() -> HostSessionInfo {
        let state: HostSessionInfo.State = if let exitStatus { .exited(status: exitStatus) } else if closing { .closing } else { .running }
        return HostSessionInfo(id: id, pid: pid, title: modes.title, cwd: modes.workingDirectory, cols: cols, rows: rows, createdAt: createdAt, state: state, clientMetadata: clientMetadata, bufferedBytes: ring.count, attached: attachedClient != nil, missedAlerts: missedAlerts)
    }

    /// Reads `chunk` for alerts, and keeps them while nobody else can hear them.
    func hear(_ chunk: Data, at date: Date) {
        scanner.feed(chunk) { alert, _ in
            guard attachedClient == nil else { return }
            missedAlerts = missedAlerts ?? MissedAlerts()
            missedAlerts?.note(alert, at: date)
        }
    }

    func start() {
        let fd = masterFD
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        // Closed once neither source watches it any more.
        let closer = FDCloser(fd: fd, users: 2)
        let read = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        read.setEventHandler { [weak self] in self?.readAvailable(maxChunks: 4) }
        read.setCancelHandler { closer.release() }
        readSource = read
        let write = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
        write.setEventHandler { [weak self] in self?.flushInput() }
        write.setCancelHandler { closer.release() }
        writeSource = write
        read.resume()
    }

    func suspendReading() {
        guard let readSource, !readSuspended else { return }
        readSuspended = true
        readSource.suspend()
    }

    func resumeReading() {
        guard let readSource, readSuspended else { return }
        readSuspended = false
        readSource.resume()
    }

    /// Returns true when it refused a paste, or a large write, for lack of
    /// room; once for each, and never a part of one.
    func write(_ data: Data) -> Bool {
        guard masterFD >= 0, !isExited, !closing else { return false }
        if input.cancels(data) {
            logger.notice("Ctrl-C drops waiting input session=\(self.id, privacy: .public) bytes=\(self.input.count, privacy: .public)")
            finishWrite(input.interrupt(with: data, master: masterFD))
            return false
        }
        let wasDropping = input.isDroppingSmallWrites
        let refused = input.accept(data)
        if input.isDroppingSmallWrites, !wasDropping {
            logger.notice("input dropped session=\(self.id, privacy: .public) waiting=\(self.input.count, privacy: .public)")
        }
        if refused {
            logger.notice("input refused session=\(self.id, privacy: .public) waiting=\(self.input.count, privacy: .public)")
        }
        flushUnlessWaiting()
        return refused
    }

    /// The client is gone or another one takes over: a paste it began must
    /// not stay open.
    func closeOpenPaste() {
        guard masterFD >= 0, !isExited, !closing else { return }
        input.closeOpenPaste()
        flushUnlessWaiting()
    }

    private func flushUnlessWaiting() {
        if writeSourceSuspended { flushInput() }
    }

    /// Reads whatever the master has right now, up to EOF. Used before
    /// reporting an exit, so the last output isn't lost.
    func drain() {
        while masterFD >= 0, readAvailable(maxChunks: 1, draining: true) {}
    }

    /// Records the status; the master stays open until `closeMaster`.
    func markExited(status: Int32) {
        exitStatus = status
    }

    /// Hangs up the tty and frees the descriptor.
    func closeMaster() {
        guard masterFD >= 0 else { return }
        masterFD = -1
        input.removeAll()
        if let writeSource {
            if writeSourceSuspended {
                writeSourceSuspended = false
                writeSource.resume()
            }
            writeSource.cancel()
            self.writeSource = nil
        }
        if let readSource {
            if readSuspended {
                readSuspended = false
                readSource.resume()
            }
            readSource.cancel()
            self.readSource = nil
        }
    }

    /// Returns true when it read something and more may follow.
    @discardableResult
    private func readAvailable(maxChunks: Int, draining: Bool = false) -> Bool {
        var buffer = [UInt8](repeating: 0, count: Self.readChunk)
        for _ in 0..<maxChunks {
            guard masterFD >= 0, readSource != nil else { return false }
            let count = buffer.withUnsafeMutableBytes { Darwin.read(masterFD, $0.baseAddress, Self.readChunk) }
            if count > 0 {
                let chunk = Data(buffer[0..<count])
                ring.append(chunk)
                modes.feed(chunk)
                onOutput?(self, chunk)
                if readSuspended, !draining { return false }
                continue
            }
            if count < 0, errno == EAGAIN || errno == EINTR { return false }
            // 0 or EIO: no slave descriptor is open any more. The exit
            // watcher reports the status.
            stopReading()
            return false
        }
        return true
    }

    private func stopReading() {
        guard let readSource else { return }
        if readSuspended {
            readSuspended = false
            readSource.resume()
        }
        readSource.cancel()
        self.readSource = nil
    }

    private func flushInput() {
        guard masterFD >= 0 else { return }
        finishWrite(input.write(to: masterFD))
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
            logger.notice("input write failed session=\(self.id, privacy: .public) errno=\(code, privacy: .public) bytes=\(self.input.count, privacy: .public)")
            input.removeAll()
        }
        if !writeSourceSuspended {
            writeSourceSuspended = true
            writeSource?.suspend()
        }
    }
}

/// Closes a descriptor once every dispatch source watching it has run its
/// cancel handler. Closing it from one source's handler while another still
/// monitors it makes libdispatch report "monitored resource vanished before
/// the source cancel handler was invoked".
nonisolated final class FDCloser: @unchecked Sendable {
    private let lock = NSLock()
    private let fd: Int32
    private var users: Int
    private let closeFD: @Sendable (Int32) -> Void

    init(fd: Int32, users: Int, close: @escaping @Sendable (Int32) -> Void = { _ = Darwin.close($0) }) {
        self.fd = fd
        self.users = users
        self.closeFD = close
    }

    func release() {
        let last = lock.withLock {
            users -= 1
            return users == 0
        }
        if last { closeFD(fd) }
    }
}
