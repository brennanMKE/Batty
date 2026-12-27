// RunText.swift

import BelfryProtocol
import Foundation

/// Names and titles as Belfry takes them, and as they are safe to show when a
/// server sent them: one line, without control or bidirectional characters.
nonisolated enum RunText {
    static func name(_ text: String) -> String? {
        cleaned(text, maxBytes: .max)
    }

    /// Belfry leaves out the description of a terminal whose title is over
    /// `TerminalDescription.maxBytes`, so a title is cut to that as well.
    static func title(_ text: String?) -> String? {
        text.flatMap { cleaned($0, maxBytes: TerminalDescription.maxBytes) }
    }

    /// A client's name inside a sentence, as "Controlled from ...".
    static func client(_ name: String) -> String {
        title(name) ?? String(localized: "another client", comment: "Stands for the name of a client that controls a terminal, when it has none; follows \u{201C}Controlled from\u{201D}")
    }

    /// Nil when nothing is left that can be seen.
    private static func cleaned(_ text: String, maxBytes: Int) -> String? {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x09...0x0D, 0x85, 0x2028, 0x2029:
                if scalars.last != " " { scalars.append(" ") }
            case 0x061C, 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069:
                continue
            default:
                if scalar.properties.generalCategory != .control { scalars.append(scalar) }
            }
        }
        var kept = ""
        var bytes = 0
        for character in String(scalars).trimmingCharacters(in: .whitespaces).prefix(BelfryProject.maxNameCharacters) {
            bytes += character.utf8.count
            if bytes > maxBytes { break }
            kept.append(character)
        }
        kept = kept.trimmingCharacters(in: .whitespaces)
        let isSeen = kept.unicodeScalars.contains { !$0.properties.isDefaultIgnorableCodePoint && !$0.properties.isWhitespace }
        return isSeen ? kept : nil
    }
}
