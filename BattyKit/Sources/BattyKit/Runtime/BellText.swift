// BellText.swift

import Foundation

public nonisolated struct BellBannerText: Equatable, Sendable {
    public var title: String
    public var subtitle: String
    public var body: String

    public init(title: String, subtitle: String, body: String) {
        self.title = title
        self.subtitle = subtitle
        self.body = body
    }
}

/// Display-only cleanup of bell text for banners and Bell Feed rows. Stored
/// messages and labels stay raw.
nonisolated enum BellText {
    /// Drops leading status glyphs (Claude Code's ✳ and spinner frames,
    /// geometric half-circles, braille spinners) and the whitespace after
    /// them. Returns the raw label when nothing else is left.
    static func cleanTabLabel(_ label: String) -> String {
        var rest = Substring(label)
        while let first = rest.first, isStatusGlyph(first) || (first.isWhitespace && rest.startIndex != label.startIndex) {
            rest = rest.dropFirst()
        }
        guard rest.startIndex != label.startIndex else { return label }
        let cleaned = String(rest).trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? label : cleaned
    }

    private static func isStatusGlyph(_ character: Character) -> Bool {
        var sawGlyph = false
        for scalar in character.unicodeScalars {
            switch scalar.value {
            case 0xFE0E, 0xFE0F:
                continue
            case 0x00B7, 0x2022, 0x25A0...0x25FF, 0x2720...0x274B, 0x2800...0x28FF:
                // Emoji such as ✨ (U+2728) share these blocks; they are labels, not status.
                if scalar.properties.isEmojiPresentation { return false }
                sawGlyph = true
            default:
                return false
            }
        }
        return sawGlyph
    }

    /// Drops an OSC 777 style `P: ` prefix when the rest starts with `P`'s
    /// first word, so "Claude Code: Claude needs your permission" loses the
    /// prefix while "CI: passed" keeps it.
    static func stripAgentPrefix(_ text: String) -> String {
        guard let separator = text.range(of: ": ") else { return text }
        let prefix = text[..<separator.lowerBound]
        let rest = text[separator.upperBound...]
        guard (1...32).contains(prefix.count),
              !prefix.contains(where: { $0.isNewline || $0 == ":" }),
              let firstWord = prefix.split(separator: " ").first,
              rest.count >= firstWord.count
        else { return text }
        let head = rest.prefix(firstWord.count)
        guard head.lowercased() == firstWord.lowercased() else { return text }
        let after = rest.dropFirst(firstWord.count).first
        if let after, after.isLetter || after.isNumber { return text }
        return String(rest)
    }

    /// Removes every backtick and unwraps `**x**` and `__x__` outside code
    /// spans, so a `` `__init__` `` identifier keeps its underscores.
    static func stripMarkdown(_ text: String) -> String {
        text.split(separator: "`", omittingEmptySubsequences: false)
            .enumerated()
            .map { index, part in
                guard index.isMultiple(of: 2) else { return String(part) }
                return String(part)
                    .replacingOccurrences(of: #"\*\*(.+?)\*\*"#, with: "$1", options: .regularExpression)
                    .replacingOccurrences(of: #"(?<!\w)__(.+?)__(?!\w)"#, with: "$1", options: .regularExpression)
            }
            .joined()
    }

    /// The most characters of a message that a banner or a Bell Feed row
    /// gets. Both show less.
    static let displayLimit = 300

    /// Cuts first: the Markdown patterns take time quadratic in the length of
    /// a line with many unclosed markers.
    static func cleanMessage(_ text: String) -> String {
        let (shown, isCut) = cut(text)
        let cleaned = stripMarkdown(stripAgentPrefix(shown)).trimmingCharacters(in: .whitespacesAndNewlines)
        return (cleaned.isEmpty ? shown : cleaned) + (isCut ? "\u{2026}" : "")
    }

    /// The first `displayLimit` characters after any leading white space.
    /// Unicode scalars are bounded too, since one character can be made of
    /// thousands of them.
    private static func cut(_ text: String) -> (text: String, isCut: Bool) {
        let scalars = text.unicodeScalars[(text.firstIndex { !$0.isWhitespace } ?? text.startIndex)...]
        let scalarEnd = scalars.index(scalars.startIndex, offsetBy: 4 * displayLimit, limitedBy: scalars.endIndex) ?? scalars.endIndex
        let bounded = String(scalars[..<scalarEnd])
        let end = bounded.index(bounded.startIndex, offsetBy: displayLimit, limitedBy: bounded.endIndex) ?? bounded.endIndex
        return (String(bounded[..<end]), scalarEnd != scalars.endIndex || end != bounded.endIndex)
    }

    static func splitNotify(_ message: String) -> (title: String, body: String?) {
        guard let newline = message.firstIndex(of: "\n") else { return (message, nil) }
        let body = String(message[message.index(after: newline)...])
        return (String(message[..<newline]), body.isEmpty ? nil : body)
    }

    static func feedRowText(message: String?, summary: String?, source: BellSource) -> String? {
        if let summary {
            return summary.isEmpty ? nil : cleanMessage(summary)
        }
        guard let message, !message.isEmpty else { return nil }
        if source == .cli {
            let parts = splitNotify(message)
            if let body = parts.body {
                return "\(cleanMessage(parts.title)) — \(cleanMessage(body))"
            }
        }
        return cleanMessage(message)
    }

    static func banner(
        sessionTitle: String,
        paneIndex: Int,
        paneCount: Int,
        tabLabel: String,
        message: String?,
        source: BellSource,
        foregroundProgram: String?
    ) -> BellBannerText {
        let label = cleanTabLabel(tabLabel)
        let location = paneCount > 1 ? String(localized: "Pane \(paneIndex) › \(label)") : label
        guard let message, !message.isEmpty else {
            let body: String
            if let foregroundProgram, !foregroundProgram.isEmpty {
                body = String(localized: "Bell from \(foregroundProgram)")
            } else {
                body = String(localized: "Bell")
            }
            return BellBannerText(title: sessionTitle, subtitle: location, body: body)
        }
        if source == .cli {
            let parts = splitNotify(message)
            if let body = parts.body {
                return BellBannerText(
                    title: String(localized: "\(sessionTitle) › \(location)"),
                    subtitle: cleanMessage(parts.title),
                    body: cleanMessage(body))
            }
            return BellBannerText(title: sessionTitle, subtitle: location, body: cleanMessage(parts.title))
        }
        return BellBannerText(title: sessionTitle, subtitle: location, body: cleanMessage(message))
    }
}
