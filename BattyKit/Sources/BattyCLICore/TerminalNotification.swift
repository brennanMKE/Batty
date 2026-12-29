// TerminalNotification.swift

import Foundation

/// A desktop notification as terminal output (OSC 777). libghostty cuts the
/// title at 63 bytes and the body at 255, and ignores the sequence without
/// its second separator, so the text is cut here first and the separator is
/// always written.
public nonisolated struct TerminalNotification: Equatable, Sendable {
    public static let titleByteLimit = 63
    public static let bodyByteLimit = 255

    public let title: String
    public let body: String
    public let isTruncated: Bool

    /// Nil when the title has no text left once it is cleaned.
    public init?(title: String, body: String?) {
        let cleanTitle = Self.clean(title).replacingOccurrences(of: ";", with: ",")
        guard !cleanTitle.isEmpty else { return nil }
        let cleanBody = Self.clean(body ?? "")
        self.title = Self.cut(cleanTitle, toBytes: Self.titleByteLimit)
        self.body = Self.cut(cleanBody, toBytes: Self.bodyByteLimit)
        isTruncated = self.title != cleanTitle || self.body != cleanBody
    }

    public var sequence: Data {
        Data("\u{1B}]777;notify;\(title);\(body)\u{07}".utf8)
    }

    /// Wrapped so tmux passes `sequence` to the terminal it runs in.
    public static func tmuxPassthrough(_ sequence: Data) -> Data {
        var wrapped = Data("\u{1B}Ptmux;".utf8)
        for byte in sequence {
            if byte == 0x1B { wrapped.append(0x1B) }
            wrapped.append(byte)
        }
        wrapped.append(contentsOf: Data("\u{1B}\\".utf8))
        return wrapped
    }

    static func clean(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x09, 0x0A, 0x0D, 0x20, 0x2028, 0x2029:
                if let last = result.last, last != " " { result.append(" ") }
            case 0x00...0x1F, 0x7F...0x9F, 0x061C, 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069:
                continue
            default:
                result.append(scalar)
            }
        }
        if result.last == " " { result.removeLast() }
        return String(result)
    }

    public static func cut(_ text: String, toBytes limit: Int) -> String {
        guard text.utf8.count > limit else { return text }
        let ellipsis = "…"
        var kept = ""
        var bytes = ellipsis.utf8.count
        for character in text {
            bytes += character.utf8.count
            guard bytes <= limit else { break }
            kept.append(character)
        }
        return kept + ellipsis
    }
}
