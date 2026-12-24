// ShellQuote.swift

import Foundation

nonisolated enum ShellQuote {
    static func posix(_ path: String) -> String {
        // Literal: otherwise a quote with a combining mark after it is another
        // character, stays unescaped, and ends the quoting.
        let escaped = path.replacingOccurrences(of: "'", with: "'\\''", options: .literal)
        return "'" + escaped + "'"
    }

    static func joinPaths(_ paths: [String]) -> String {
        guard !paths.isEmpty else { return "" }
        return paths.map(posix(_:)).joined(separator: " ") + " "
    }
}
