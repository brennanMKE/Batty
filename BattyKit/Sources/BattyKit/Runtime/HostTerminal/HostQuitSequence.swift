// HostQuitSequence.swift

import Foundation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "HostQuitSequence")

/// Owns the two things a quit switches off, so they can't come apart: layout
/// saving (frozen after the final write) and ending a closed Tab's terminal
/// (`HostTerminalLifecycle.isTerminating` detaches it instead).
///
/// The last Window closing switches both off before anything knows whether
/// Batty will quit; the quit can still be held or called off. They come back
/// on when the next Window registers, not when the quit is held: without a
/// Window the layout is empty, and saving it would remove the closed Window's.
@MainActor
final class HostQuitSequence {
    static let shared = HostQuitSequence(
        persistence: .shared,
        gate: { SettingsPreference.hostTerminalsEnabled(defaults: .standard) },
        setTerminating: HostTerminalLifecycle.setTerminating
    )

    enum State {
        case running
        case lastWindowClosed
        /// The quit is certain; nothing leaves this state.
        case quitting
    }

    private(set) var state: State = .running
    private let persistence: HostSessionPersistence
    private let gate: @MainActor () -> Bool
    private let setTerminating: (Bool) -> Void

    init(
        persistence: HostSessionPersistence,
        gate: @escaping @MainActor () -> Bool,
        setTerminating: @escaping (Bool) -> Void
    ) {
        self.persistence = persistence
        self.gate = gate
        self.setTerminating = setTerminating
    }

    /// The last content Window is closing, which normally quits Batty: its
    /// Terminal Sessions detach like Cmd-Q and the layout is written first.
    func lastWindowWillClose(store: AppStateStore) {
        guard state == .running, gate() else { return }
        persistence.writeFinal(store: store)
        setTerminating(true)
        state = .lastWindowClosed
    }

    /// A content Window appeared, so the quit that the last Window's close
    /// began didn't happen. Synchronous: a Tab closed right after this must
    /// end its terminal.
    func contentWindowRegistered(store: AppStateStore) {
        guard state == .lastWindowClosed else { return }
        setTerminating(false)
        persistence.resume(store: store)
        state = .running
        logger.notice("a window opened after the last one closed; saving the layout again")
    }

    func quitIsCertain(store: AppStateStore) {
        state = .quitting
        setTerminating(true)
        if gate() { persistence.writeFinal(store: store) }
    }
}
