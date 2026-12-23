// ReplayBoundary.swift

import Foundation

/// Where a replay may start once output was dropped from its front, and where
/// something may be put in near its end. A cut at a byte offset can land
/// inside a string sequence's payload (an OSC, DCS or APC string, such as a
/// kitty-graphics chunk's base64), which a terminal then prints as text.
/// Shared by BattyHost's ring and a remote Tab's replay.
///
/// 0x9C (8-bit ST) is never a terminator: in UTF-8 output it is a
/// continuation byte. Belfry's `ReplayCut` follows the same rule.
public nonisolated enum ReplayBoundary {
    /// A line rarely runs past this; with no newline in it, nothing is cut.
    public static let newlineSearchLimit = 64 * 1024

    private static let escape: UInt8 = 0x1B
    private static let bell: UInt8 = 0x07
    private static let newline: UInt8 = 0x0A
    private static let backslash: UInt8 = 0x5C

    /// Just past the first BEL or ESC \ when no other ESC and no newline
    /// comes before it: the front of `data` is the rest of a string payload.
    /// Unbounded, so a single unchunked payload past 64 KiB is still found.
    public static func stringTerminatorEnd(_ data: Data) -> Int? {
        var index = data.startIndex
        while index < data.endIndex {
            switch data[index] {
            case bell:
                return index - data.startIndex + 1
            case escape:
                let next = data.index(after: index)
                return next < data.endIndex && data[next] == backslash ? next - data.startIndex + 1 : nil
            case newline:
                return nil
            default:
                index = data.index(after: index)
            }
        }
        return nil
    }

    /// Bytes to drop from the front of `data`: through a string payload's
    /// terminator, else (with `newlineFallback`) through the first newline
    /// within `newlineSearchLimit`, else none. A payload tail or partial
    /// line with nothing after it is dropped whole: an empty replay shows
    /// nothing, where the tail would show as text.
    public static func dropCount(_ data: Data, newlineFallback: Bool) -> Int {
        if let end = stringTerminatorEnd(data) { return end }
        if newlineFallback, let found = data.prefix(newlineSearchLimit).firstIndex(of: newline) {
            return found - data.startIndex + 1
        }
        return 0
    }

    /// `data` without the partial payload or line at its front.
    public static func trimmed(_ data: Data, newlineFallback: Bool) -> Data {
        Data(data.dropFirst(dropCount(data, newlineFallback: newlineFallback)))
    }

    /// Bytes at the end of `data` that belong to a sequence or character it
    /// doesn't finish. The output that follows goes on from them, so whatever
    /// is added to `data` goes before them, where a terminal that started
    /// `data` in the ground state is back in it.
    public static func unfinishedCount(_ data: Data) -> Int {
        // ESC starts afresh from every state, so only the last one counts.
        guard let last = data.lastIndex(of: escape) else { return unfinishedCharacterCount(data) }
        if let ground = groundIndex(data[last...]) { return unfinishedCharacterCount(data[ground...]) }
        // The last byte may be the first half of a string's ESC \.
        if last == data.endIndex - 1, let previous = data[..<last].lastIndex(of: escape), groundIndex(data[previous..<last]) == nil {
            return data.endIndex - previous
        }
        return data.endIndex - last
    }

    /// Ghostty's parser states, less what makes no difference to where a
    /// sequence ends.
    private enum ParserState {
        case ground, escape, escapeIntermediate, csi, osc, dcsHeader, dcs, apc

        func after(_ byte: UInt8) -> ParserState {
            switch byte {
            case 0x1B: return .escape
            case 0x18, 0x1A: return .ground
            case 0x90 where !takesHighBytes: return .dcsHeader
            case 0x98, 0x9E, 0x9F: if !takesHighBytes { return .apc }
            case 0x9B where !takesHighBytes: return .csi
            case 0x9D where !takesHighBytes: return .osc
            case 0x80...0x9F where !takesHighBytes: return .ground
            default: break
            }
            switch self {
            case .escape:
                switch byte {
                case 0x20...0x2F: return .escapeIntermediate
                case UInt8(ascii: "["): return .csi
                case UInt8(ascii: "]"): return .osc
                case UInt8(ascii: "P"): return .dcsHeader
                case UInt8(ascii: "X"), UInt8(ascii: "^"), UInt8(ascii: "_"): return .apc
                case 0x30...0x7E: return .ground
                default: return self
                }
            case .escapeIntermediate: return (0x30...0x7E).contains(byte) ? .ground : self
            case .csi: return (0x40...0x7E).contains(byte) ? .ground : self
            case .osc: return byte == ReplayBoundary.bell ? .ground : self
            case .dcsHeader: return (0x40...0x7E).contains(byte) || byte == UInt8(ascii: ":") ? .dcs : self
            case .ground, .dcs, .apc: return self
            }
        }

        /// 0x80 and up is payload here; elsewhere 0x80...0x9F are C1 controls.
        private var takesHighBytes: Bool { self == .osc || self == .dcs }
    }

    /// The index after the sequence at the front of `data`; nil when `data`
    /// ends inside it.
    private static func groundIndex(_ data: Data) -> Int? {
        var state = ParserState.ground
        for index in data.indices {
            state = state.after(data[index])
            if state == .ground { return index + 1 }
        }
        return nil
    }

    /// The bytes of a UTF-8 character that plain `text` ends inside.
    private static func unfinishedCharacterCount(_ text: Data) -> Int {
        let tail = [UInt8](text.suffix(3))
        guard let lead = tail.lastIndex(where: { !(0x80...0xBF).contains($0) }) else { return 0 }
        let count = tail.count - lead
        let length = switch tail[lead] {
        case 0xC2...0xDF: 2
        case 0xE0...0xEF: 3
        case 0xF0...0xF4: 4
        default: 0
        }
        guard count < length else { return 0 }
        if count > 1 {
            // A second byte no character has: the terminal has given up on it.
            switch (tail[lead], tail[lead + 1]) {
            case (0xE0, ..<0xA0), (0xED, 0xA0...), (0xF0, ..<0x90), (0xF4, 0x90...): return 0
            default: break
            }
        }
        return count
    }
}
