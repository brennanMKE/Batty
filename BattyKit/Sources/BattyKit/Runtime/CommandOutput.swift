// CommandOutput.swift

import Foundation
import BattyXPCCore
import GhosttyTerminal

/// The line Ghostty prints under a `-c` Tab's held screen once its command
/// exits (`wait-after-command`).
nonisolated enum HeldScreenFooter {
    static let text = "Process exited. Press any key to close the terminal."
}

nonisolated enum CommandOutputTail {
    /// The first screen row to read so the last `tail` lines are included:
    /// a window of four rows per line, for soft wraps, plus the viewport.
    static func startRow(total: UInt64?, length: UInt64?, tail: Int) -> Int {
        guard let total else { return 0 }
        let window = UInt64(max(tail, 0)) * 4 + (length ?? 0)
        guard total > window else { return 0 }
        return Int(clamping: total - window)
    }

    /// The last `tail` lines of `text`, trailing blank lines (and, when
    /// asked, the held-screen footer) removed first, then oldest lines
    /// dropped until the UTF-8 size joined with newlines fits `maxBytes`.
    static func lines(from text: String, tail: Int, maxBytes: Int, stripHeldFooter: Bool) -> (lines: [String], truncated: Bool) {
        var all = text.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        dropTrailingBlank(&all)
        if stripHeldFooter, all.last?.trimmingCharacters(in: .whitespaces) == HeldScreenFooter.text {
            all.removeLast()
            dropTrailingBlank(&all)
        }
        var lines = Array(all.suffix(max(tail, 0)))
        var truncated = false
        var bytes = lines.reduce(0) { $0 + $1.utf8.count } + max(lines.count - 1, 0)
        while bytes > maxBytes, lines.count > 1 {
            bytes -= lines.removeFirst().utf8.count + 1
            truncated = true
        }
        if let only = lines.first, lines.count == 1, only.utf8.count > maxBytes {
            lines[0] = utf8Suffix(only, maxBytes: maxBytes)
            truncated = true
        }
        return (lines, truncated)
    }

    private static func dropTrailingBlank(_ lines: inout [String]) {
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.removeLast()
        }
    }

    private static func utf8Suffix(_ line: String, maxBytes: Int) -> String {
        let scalars = line.unicodeScalars
        var start = scalars.endIndex
        var bytes = 0
        while start > scalars.startIndex {
            let previous = scalars.index(before: start)
            let width = UTF8.width(scalars[previous])
            guard bytes + width <= maxBytes else { break }
            bytes += width
            start = previous
        }
        return String(scalars[start...])
    }
}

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
