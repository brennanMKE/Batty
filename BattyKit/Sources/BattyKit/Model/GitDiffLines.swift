// GitDiffLines.swift

import Foundation

/// The lines of a diff for display. Splits at the LF byte, because Swift treats CR and LF
/// together as one character that isn't `"\n"`, and drops one CR at the end of a line.
nonisolated struct GitDiffLines: Equatable {
    /// Each shown line is a `Text` of its own, built on the main actor, so a huge diff isn't
    /// shown whole.
    static let displayLimit = 2_000

    /// At most `limit` lines.
    let shown: [String]
    /// All lines, also those past the limit. The LF at the end of the text ends its last line
    /// and doesn't start another, so a diff of exactly `limit` lines isn't reported as cut.
    let count: Int

    init(_ text: String, limit: Int = displayLimit) {
        let bytes = text.utf8
        var shown: [String] = []
        var count = 0
        var start = bytes.startIndex
        while start < bytes.endIndex {
            let end = bytes[start...].firstIndex(of: UInt8(ascii: "\n"))
            if count < limit {
                var line = bytes[start..<(end ?? bytes.endIndex)]
                if line.last == UInt8(ascii: "\r") { line.removeLast() }
                shown.append(String(Substring(line)))
            }
            count += 1
            guard let end else { break }
            start = bytes.index(after: end)
        }
        self.shown = shown
        self.count = count
    }
}
