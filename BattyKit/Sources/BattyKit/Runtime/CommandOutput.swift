// CommandOutput.swift

import Foundation
import GhosttyTerminal

/// Where `pane output` reads a Tab's screen. Only reads: it has no way to
/// send input.
protocol TerminalTextSource: AnyObject {
    @MainActor var hasSurface: Bool { get }
    @MainActor var scrollbar: TerminalScrollbar? { get }
    @MainActor func readScreenText(fromRow: Int) -> String?
}

final class SurfaceTextSource: TerminalTextSource {
    private weak var state: TerminalViewState?

    init(state: TerminalViewState) {
        self.state = state
    }

    var hasSurface: Bool { state?.surface != nil }

    var scrollbar: TerminalScrollbar? { state?.scrollbar }

    func readScreenText(fromRow row: Int) -> String? {
        state?.surface?.readScreenText(fromRow: row)
    }
}

struct TabOutputRead: Equatable {
    let lines: [String]
    let truncated: Bool
}

enum TabOutputError: Error, Equatable {
    /// The Tab has no surface yet, but its program may run: a restored one
    /// until it is shown, or a server's.
    case notShown
    /// The Tab has a surface, but its terminal's text hasn't come yet.
    case notArrived
    /// A server's Tab without text whose connection was given up.
    case notConnected
    case readFailed
}
