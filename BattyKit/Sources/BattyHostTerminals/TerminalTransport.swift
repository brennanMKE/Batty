// TerminalTransport.swift

import Foundation
import HostProtocol
import BattyXPCCore
import BattyServe
import BattySystemSupport
import BattyPaneModel
import PTYShim
import BattyCLICore

nonisolated package enum TransportEvent: Sendable, Equatable {
    case output(Data)
    /// Earlier output replayed on attach, parsed as history.
    case snapshot(Data)
    /// Just before `attached`: what rang while no Batty was attached.
    case missedAlerts(MissedAlerts)
    /// The helper finished an attach: every snapshot for it has arrived.
    case attached
    /// `status` is the shell's exit code, or 128 plus the signal.
    case exited(status: Int32, runtimeMilliseconds: UInt64)
    case failed(String)
    /// The helper couldn't be reached, so nothing was started or attached.
    case unavailable(String)
    /// A paste was refused as a whole; the Terminal Session goes on.
    case inputRefused
    /// The connection to the helper was lost and is being made again. The
    /// next snapshot is the whole screen, not something to add to it.
    case reattaching
    /// Input is, or may be, missing after that, or a Return was kept back
    /// because of it.
    case inputLost
}

/// Where a host-managed Tab's bytes go: a PTY in this process (Phase 0) or a
/// helper that owns it. Events arrive on the transport's own queue.
nonisolated package protocol TerminalTransport: AnyObject, Sendable {
    func start(sessionID: UUID, spec: SpawnSpec, xpixel: UInt16, ypixel: UInt16, events: @escaping @Sendable (TransportEvent) -> Void)
    func attach(sessionID: UUID, events: @escaping @Sendable (TransportEvent) -> Void)
    func sendInput(_ data: Data)
    func resize(cols: UInt16, rows: UInt16, xpixel: UInt16, ypixel: UInt16)
    /// Ends the Terminal Session: the Tab is gone.
    func close()
    /// Leaves the Terminal Session running: the app is quitting.
    func detach()
    /// Drops an exited Terminal Session the Tab has shown.
    func forget()
    /// True when the Terminal Session outlives Batty's process (BattyHost holds it).
    var keepsRunningAfterQuit: Bool { get }
    /// False when input past some amount may be cut on its way.
    var keepsAllInput: Bool { get }
    /// The shell's pid while it runs; nil before it has started and once it
    /// has exited, when macOS may give the number to another process.
    /// Never waits for the transport's queue, which may itself be waiting
    /// for the main thread.
    var shellPID: pid_t? { get }
    /// The pid of what this transport started or attached last, also after it
    /// ended: a name for that process, not something to signal.
    var startedPID: pid_t? { get }
}

nonisolated extension TerminalTransport {
    package var keepsAllInput: Bool { true }
    package var shellPID: pid_t? { nil }
    package var startedPID: pid_t? { shellPID }
}
