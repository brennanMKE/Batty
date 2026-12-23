// PTYInputQueue+Write.swift

import Darwin
import Foundation

public nonisolated extension PTYInputQueue {
    /// The most one turn writes, so one Terminal Session's paste doesn't hold
    /// up the others on the queue.
    static let writeTurn = 64 * 1024

    enum WriteOutcome: Equatable, Sendable {
        case drained
        /// More is waiting: go on when the master is writable.
        case waiting
        case failed(errno: Int32)
    }

    /// Writes one turn to a non-blocking master.
    mutating func write(to master: Int32) -> WriteOutcome {
        var left = Self.writeTurn
        while !isEmpty {
            guard left > 0 else { return .waiting }
            let count = withWaiting(atMost: left) { Darwin.write(master, $0.baseAddress, $0.count) }
            if count > 0 {
                consume(count)
                left -= count
                continue
            }
            let code = errno
            if count < 0, code == EINTR { continue }
            if count < 0, code == EAGAIN { return .waiting }
            return .failed(errno: code)
        }
        return .drained
    }

    /// Ctrl-C with input waiting: see ``cancel(with:)``. A program that isn't
    /// reading can leave the terminal's own queue full, so that not even
    /// Ctrl-C fits; where Ctrl-C interrupts, that queue is emptied first, as
    /// the terminal does on an interrupt.
    mutating func interrupt(with key: Data, master: Int32) -> WriteOutcome {
        cancel(with: key)
        let outcome = write(to: master)
        guard outcome == .waiting, key == Data([0x03]), Self.controlCInterrupts(master) else { return outcome }
        tcflush(master, TCIFLUSH)
        return write(to: master)
    }

    private static func controlCInterrupts(_ master: Int32) -> Bool {
        var settings = termios()
        guard tcgetattr(master, &settings) == 0, settings.c_lflag & tcflag_t(ISIG) != 0 else { return false }
        return withUnsafeBytes(of: settings.c_cc) { $0[Int(VINTR)] == 0x03 }
    }
}
