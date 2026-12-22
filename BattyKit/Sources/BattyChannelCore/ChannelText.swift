// ChannelText.swift

import Foundation

public nonisolated enum ChannelText {
    /// Makes text from the other computer safe to show: drops control and invisible format
    /// characters (escapes, bidi marks, zero-width spaces, tags) and puts it on one line. Text in
    /// which nothing would be drawn becomes "".
    public static func clean(_ text: String) -> String {
        var kept = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if isLineOrTab(scalar) {
                kept.append(" ")
            } else if isJoiner(scalar) || !isInvisible(scalar) {
                kept.append(scalar)
            }
        }
        return kept.contains(where: isDrawn) ? trimmed(kept[...]) : ""
    }

    /// `text` cut to `limit` scalars.
    static func clip(_ text: String, to limit: Int) -> String {
        guard text.unicodeScalars.count > limit else { return text }
        return trimmed(text.unicodeScalars.prefix(limit))
    }

    private static func trimmed(_ scalars: Substring.UnicodeScalarView) -> String {
        // A joiner at either end joins nothing, and text made only of joiners would look empty.
        func isEdge(_ scalar: Unicode.Scalar) -> Bool {
            scalar.properties.isWhitespace || isJoiner(scalar)
        }
        var rest = scalars.drop(while: isEdge)
        while let last = rest.last, isEdge(last) { rest.removeLast() }
        return String(rest)
    }

    private static func isLineOrTab(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x09, 0x0A, 0x2028, 0x2029: true
        default: false
        }
    }

    /// Emoji sequences and some scripts need these two format characters.
    private static func isJoiner(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value == 0x200C || scalar.value == 0x200D
    }

    /// False for characters that look like nothing but aren't controls or format characters: Hangul
    /// fillers, variation selectors and the blank Braille pattern. Emoji need some of them, so
    /// they are dropped only when the whole text is blank.
    private static func isDrawn(_ scalar: Unicode.Scalar) -> Bool {
        !scalar.properties.isWhitespace && !scalar.properties.isDefaultIgnorableCodePoint && scalar.value != 0x2800
    }

    private static func isInvisible(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format: true
        default: false
        }
    }
}
