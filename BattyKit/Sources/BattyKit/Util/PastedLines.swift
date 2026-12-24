// PastedLines.swift

import Foundation

/// The lines of a paste as a shell acts on them: LF, CR and CRLF each end one.
/// Swift keeps CRLF as one `Character` that equals neither of the others.
/// `isNewline` would also take form feeds and Unicode separators, which no
/// shell acts on.
nonisolated enum PastedLines {
    static func hasLineEnd(_ text: String) -> Bool {
        text.utf8.contains { $0 == 0x0A || $0 == 0x0D }
    }

    /// Keeps empty lines, also the one after a last line end.
    static func split(_ text: String) -> [Substring] {
        text.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }
    }
}
