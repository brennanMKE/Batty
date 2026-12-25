// TerminalAlertScanner.swift

import Foundation

/// What a program rings with in its output.
public nonisolated enum TerminalAlert: Sendable, Equatable {
    case bell
    case notification(title: String, body: String)
}

/// Finds the bells and desktop notifications (OSC 9 and OSC 777) in a Terminal
/// Session's output without a surface.
///
/// It follows the rules of the Ghostty commit in the fork's `Ghostty.ref`
/// (`Parser.zig`, `osc9.zig`, `rxvt_extension.zig`, `apprt/surface.zig`), also
/// where they surprise: `OSC 9;5…` is always a ConEmu command, and a string
/// ends at the ESC of its ST. What differs: every alert is reported (Ghostty
/// drops those that follow too fast), and exit reports aren't.
public nonisolated struct TerminalAlertScanner: Sendable, Equatable {
    /// How the title of a `--command` Tab's exit report begins. Only the Tab
    /// that started the command can use the report.
    public static let exitReportPrefix = "batty-exit-"

    /// What Ghostty keeps after `9;` or `777;`; anything longer is ignored.
    static let payloadLimit = 2047
    static let titleLimit = 63
    static let bodyLimit = 255

    private static let escape: UInt8 = 0x1B
    private static let bell: UInt8 = 0x07
    private static let separator = UInt8(ascii: ";")
    private static let itermPrefix = Array("9;".utf8)
    private static let rxvtPrefix = Array("777;".utf8)
    private static let notifyPrefix = Array("notify;".utf8)
    /// One more than the longest OSC that can be a notification, which marks
    /// one that is too long.
    private static let oscLimit = rxvtPrefix.count + payloadLimit + 1

    private var state = TerminalParserState.ground
    /// The number and payload of the OSC being read.
    private var osc: [UInt8] = []
    /// For tests: what an unfinished sequence holds on to.
    var keptBytes: Int { osc.count }

    /// Bytes seen so far.
    public private(set) var position: UInt64 = 0
    /// Where the sequence being read began, or its alert was reported.
    private var sequenceStart: UInt64 = 0

    /// Where another scanner can go on: it reports what follows, and nothing
    /// that was reported. Behind `position` inside a sequence, whose rest alone
    /// would read as something else.
    public var resumePosition: UInt64 { state == .ground ? position : sequenceStart }

    public init() {}

    /// Counts on from `position`, output in between being lost: whatever
    /// sequence it was in is over.
    public mutating func skip(to position: UInt64) {
        self.position = position
        state = .ground
        osc.removeAll()
    }

    /// Reports each alert with the offset just past the byte that raised it.
    /// For a notification ended by ESC \ that byte is the ESC.
    public mutating func feed(_ data: Data, onAlert: (TerminalAlert, UInt64) -> Void) {
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            let start = position
            var index = 0
            // Kept while they lie ahead, so output full of one of them isn't
            // searched again and again for the other.
            var nextEscape = -1
            var nextBell = -1
            while index < bytes.count {
                if state == .ground {
                    if nextEscape < index { nextEscape = Self.index(of: Self.escape, in: bytes, from: index) }
                    if nextBell < index { nextBell = Self.index(of: Self.bell, in: bytes, from: index) }
                    index = min(nextEscape, nextBell)
                    guard index < bytes.count else { break }
                    if let end = Self.endOfPlainCSI(in: bytes, from: index) {
                        index = end
                        continue
                    }
                    sequenceStart = start + UInt64(index)
                }
                let alert = step(bytes[index])
                index += 1
                if let alert {
                    sequenceStart = start + UInt64(index)
                    onAlert(alert, start + UInt64(index))
                }
            }
            position = start + UInt64(bytes.count)
        }
    }

    /// The quick path for colors and cursor moves, which are most of what a
    /// program prints with an ESC: the index after a control sequence that
    /// begins at `index` and has nothing in it but its parameters. Nil for
    /// anything else, which `step` reads.
    private static func endOfPlainCSI(in bytes: UnsafeRawBufferPointer, from index: Int) -> Int? {
        guard index + 2 < bytes.count, bytes[index] == escape, bytes[index + 1] == UInt8(ascii: "[") else { return nil }
        var end = index + 2
        while end < bytes.count, (0x20...0x3F).contains(bytes[end]) { end += 1 }
        return end < bytes.count && (0x40...0x7E).contains(bytes[end]) ? end + 1 : nil
    }

    /// The end of `bytes` when there is none.
    private static func index(of byte: UInt8, in bytes: UnsafeRawBufferPointer, from index: Int) -> Int {
        guard let base = bytes.baseAddress, let found = memchr(base + index, Int32(byte), bytes.count - index) else { return bytes.count }
        return UnsafeRawPointer(found) - base
    }

    private mutating func step(_ byte: UInt8) -> TerminalAlert? {
        let previous = state
        state = previous.after(byte)
        if previous == .osc {
            if state == .osc {
                // C0 controls are no part of a payload.
                if byte >= 0x20, osc.count < Self.oscLimit { osc.append(byte) }
                return nil
            }
            // CAN and SUB abort the string.
            return byte == Self.bell || byte == Self.escape ? Self.notification(in: osc) : nil
        }
        if state == .osc { osc.removeAll(keepingCapacity: true) }
        return byte == Self.bell && previous.executesControls ? .bell : nil
    }

    private static func notification(in osc: [UInt8]) -> TerminalAlert? {
        if osc.starts(with: itermPrefix) {
            let payload = osc.dropFirst(itermPrefix.count)
            guard payload.count <= payloadLimit, !isConEmuCommand(Array(payload.prefix(4))) else { return nil }
            return .notification(title: "", body: text(payload, limit: bodyLimit))
        }
        guard osc.starts(with: rxvtPrefix) else { return nil }
        let payload = osc.dropFirst(rxvtPrefix.count)
        guard payload.count <= payloadLimit, payload.starts(with: notifyPrefix) else { return nil }
        let rest = payload.dropFirst(notifyPrefix.count)
        guard let end = rest.firstIndex(of: separator) else { return nil }
        let title = text(rest[..<end], limit: titleLimit)
        guard !title.hasPrefix(exitReportPrefix) else { return nil }
        return .notification(title: title, body: text(rest[(end + 1)...], limit: bodyLimit))
    }

    /// Whether an OSC 9 payload that starts with `start` is one of ConEmu's
    /// commands, such as `4;1;50` for progress. Four bytes decide.
    private static func isConEmuCommand(_ start: [UInt8]) -> Bool {
        func byte(_ index: Int) -> Character? {
            index < start.count ? Character(UnicodeScalar(start[index])) : nil
        }
        switch byte(0) {
        case "1":
            switch byte(1) {
            case ";", "2": return true
            case "0":
                guard let next = byte(2) else { return true }
                return next == ";" && byte(3).map { "0"..."3" ~= $0 } == true
            case "1": return byte(2) == ";"
            default: return false
            }
        case "2", "3", "6", "7", "8", "9": return byte(1) == ";"
        case "4": return byte(1) == ";" && byte(2).map { "0"..."4" ~= $0 } == true
        case "5": return true
        default: return false
        }
    }

    /// Cut as Ghostty cuts it, never inside a character.
    private static func text(_ bytes: ArraySlice<UInt8>, limit: Int) -> String {
        guard bytes.count > limit else { return String(decoding: bytes, as: UTF8.self) }
        var end = bytes.startIndex + limit
        while end > bytes.startIndex, bytes[end] & 0xC0 == 0x80 { end -= 1 }
        return String(decoding: bytes[..<end], as: UTF8.self)
    }
}
