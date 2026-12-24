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

    /// What the payload of an OSC that uses the clipboard starts with: xterm's,
    /// kitty's and iTerm2's.
    private static let clipboardPayloads = ["52;", "5522;", "1337;copy="].map { Array($0.utf8) }

    /// `data` without its finished clipboard sequences (OSC 52, kitty's OSC
    /// 5522, iTerm2's OSC 1337 `Copy`). Replayed, an old copy would replace
    /// what is on the clipboard now, and an old read would ask the user again.
    /// One that `data` ends inside stays: the live output that follows finishes
    /// it. Only for a replay that starts in the ground state, never for output
    /// that goes on from what a terminal has: its front may be the rest of such
    /// a sequence.
    public static func withoutClipboard(_ data: Data) -> Data {
        withoutClipboard(data, marking: 0).data
    }

    /// The same, with where the byte at `offset` is in the result, or for one
    /// that was taken out, what came behind it.
    public static func withoutClipboard(_ data: Data, marking offset: Int) -> (data: Data, offset: Int) {
        var output = Data()
        var marked = offset
        var kept = 0
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            /// Takes out `start ..< end`. When the sequence cut another one off
            /// (`interrupts`), ESC \ ends that one in its place.
            func remove(_ start: Int, _ end: Int, interrupts: Bool) {
                output.append(contentsOf: bytes[kept ..< start])
                if interrupts { output.append(contentsOf: [escape, backslash]) }
                if offset > start { marked = output.count + max(0, offset - end) }
                kept = end
            }
            var index = 0
            while let next = bytes[index...].firstIndex(of: escape) {
                index = next
                var state = TerminalParserState.ground
                var start = next
                var interrupts = false
                var payload: [UInt8] = []
                repeat {
                    let byte = bytes[index]
                    let after = state.after(byte)
                    if state == .osc, after != .osc {
                        if clipboardPayloads.contains(where: payload.starts(with:)) {
                            guard byte == escape else {
                                remove(start, index + 1, interrupts: interrupts)
                                index += 1
                                break
                            }
                            guard index + 1 < bytes.count else { return }
                            if bytes[index + 1] == backslash {
                                remove(start, index + 2, interrupts: interrupts)
                                index += 2
                                break
                            }
                            // An escape that isn't ST starts the next sequence.
                            remove(start, index, interrupts: interrupts)
                            state = .ground
                        }
                        payload = []
                    } else if state == .osc, byte >= 0x20, payload.count < 10 {
                        payload.append((0x41...0x5A).contains(byte) ? byte | 0x20 : byte)
                    }
                    if byte == escape || (after == .osc && state != .osc && state != .escape) {
                        start = index
                        interrupts = state != .ground
                    }
                    state = after
                    index += 1
                } while state != .ground && index < bytes.count
            }
        }
        guard kept > 0 else { return (data, offset) }
        output.append(data.dropFirst(kept))
        return (output, marked)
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

    /// The index after the sequence at the front of `data`; nil when `data`
    /// ends inside it.
    private static func groundIndex(_ data: Data) -> Int? {
        var state = TerminalParserState.ground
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
