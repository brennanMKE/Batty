// ChannelText.swift

import Foundation

public nonisolated enum ChannelText {
    /// Makes text from the other computer safe to show: drops control and invisible format
    /// characters (escapes, bidi marks, zero-width spaces, tags) and fillers, and puts it on one
    /// line. Text in which nothing would be drawn becomes "".
    ///
    /// Joiners and variation selectors are kept, since emoji and some scripts need them, but only
    /// where they can do something: a selector right after a drawn character, and one joiner at a
    /// time. So a run of them can't hide in a name. Hangul fillers go everywhere; Korean text is
    /// written with syllables or with jamo that are drawn, and keeps all of them.
    public static func clean(_ text: String) -> String {
        var kept = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if isLineOrTab(scalar) {
                kept.append(" ")
            } else if isJoiner(scalar) {
                if let last = kept.last, isJoiner(last) { continue }
                kept.append(scalar)
            } else if scalar.properties.isVariationSelector {
                if let last = kept.last, isDrawn(last) { kept.append(scalar) }
            } else if !isInvisible(scalar) {
                kept.append(scalar)
            }
        }
        return kept.contains(where: isDrawn) ? trimmed(kept[...]) : ""
    }

    /// `text` cut to `limit` scalars.
    public static func clip(_ text: String, to limit: Int) -> String {
        guard text.unicodeScalars.count > limit else { return text }
        return trimmed(text.unicodeScalars.prefix(limit))
    }

    /// `text` cut to at most `limit` scalars, between whole characters. The ellipsis that marks a
    /// cut counts too.
    public static func shortened(_ text: String, to limit: Int) -> String {
        guard text.unicodeScalars.count > limit else { return text }
        var kept = ""
        var count = 1
        for character in text {
            count += character.unicodeScalars.count
            guard count <= limit else { break }
            kept.append(character)
        }
        return kept + "…"
    }

    /// `text` with its middle taken out, so that both ends stay in view. As `shortened` otherwise.
    public static func shortenedInMiddle(_ text: String, to limit: Int) -> String {
        guard text.unicodeScalars.count > limit else { return text }
        func end(_ characters: some Sequence<Character>) -> [Character] {
            var count = 0
            return Array(characters.prefix { character in
                count += character.unicodeScalars.count
                return count <= (limit - 1) / 2
            })
        }
        return String(end(text)) + "…" + String(end(text.reversed()).reversed())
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

    /// False for what `clean` keeps although it draws nothing by itself: spaces, the blank Braille
    /// pattern (a gap, like a space), joiners and variation selectors.
    private static func isDrawn(_ scalar: Unicode.Scalar) -> Bool {
        !scalar.properties.isWhitespace && !scalar.properties.isDefaultIgnorableCodePoint && scalar.value != 0x2800
    }

    /// Controls, format characters, and the other characters that Unicode says to draw as nothing,
    /// such as the Hangul fillers and the combining grapheme joiner. Also U+FFFC (object
    /// replacement), which Unicode calls a symbol but which draws nothing without its object.
    private static func isInvisible(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.value == 0xFFFC { return true }
        return switch scalar.properties.generalCategory {
        case .control, .format: true
        default: scalar.properties.isDefaultIgnorableCodePoint
        }
    }
}
