// TypedLine.swift

import Foundation
import HostProtocol

/// Follows what the user types and pastes, to tell whether a line is begun
/// and not ended.
nonisolated package struct TypedLine: Sendable, Equatable {
    private var paste = BracketedPasteScanner()
    package private(set) var isUnfinished = false

    package init(isUnfinished: Bool = false) {
        self.isUnfinished = isUnfinished
    }

    /// Whether the input ends inside a bracketed paste, or inside one of its
    /// markers.
    package var isInsidePaste: Bool { paste.isOpen }

    /// Returns whether `data` ends a line outside a paste: with Return or a
    /// line feed anywhere in it, or as the Return key of the kitty protocol.
    /// An ended paste is an unfinished line: its text waits for Return.
    @discardableResult
    package mutating func feed(_ data: Data) -> Bool {
        if !paste.isOpen {
            guard TypedKey.isTyped(data) else { return false }
            if PTYInputQueue.isControlC(data) {
                isUnfinished = false
                return false
            }
            if TypedKey.isReturn(data) {
                isUnfinished = false
                return true
            }
        }
        return data.withUnsafeBytes { bytes in
            var endsLine = false
            var index = 0
            while index < bytes.count {
                let wasInside = paste.isInside
                let next = paste.scan(bytes, from: index)
                let end = next ?? bytes.count
                if !wasInside {
                    let typed = UnsafeRawBufferPointer(rebasing: bytes[index..<end])
                    endsLine = endsLine || Self.contains(0x0D, in: typed) || Self.contains(0x0A, in: typed)
                }
                isUnfinished = wasInside || next != nil || !PTYInputQueue.endsLine(bytes[end - 1])
                index = end
            }
            return endsLine
        }
    }

    private static func contains(_ byte: Int32, in bytes: UnsafeRawBufferPointer) -> Bool {
        guard let base = bytes.baseAddress else { return false }
        return memchr(base, byte, bytes.count) != nil
    }
}

/// Single keys, as a terminal sends them.
nonisolated package enum TypedKey {
    /// False for terminal reports, and for a key let go under the kitty
    /// protocol.
    package static func isTyped(_ data: Data) -> Bool {
        RemoteInputKind.isTyped(data) && !isRelease(data)
    }

    /// Exactly Return or Enter without a modifier: the byte, the keypad's
    /// application form, or the kitty protocol's press or repeat, also with
    /// Caps Lock or Num Lock on.
    static func isReturn(_ data: Data) -> Bool {
        if data == Data([0x0D]) || data == Data([0x0A]) || data == Data("\u{1B}OM".utf8) { return true }
        guard let (parameters, final) = csi(data), final == UInt8(ascii: "u") else { return false }
        let fields = parameters.split(separator: ";", omittingEmptySubsequences: false)
        // Return and the keypad's Enter.
        guard let key = fields.first?.split(separator: ":").first, key == "13" || key == "57414" else { return false }
        guard fields.count > 1 else { return true }
        let modifiers = fields[1].split(separator: ":", omittingEmptySubsequences: false)
        // 1, + Caps Lock 64, + Num Lock 128.
        return ["", "1", "65", "129", "193"].contains(modifiers[0]) && (modifiers.count < 2 || modifiers[1] != "3")
    }

    private static func isRelease(_ data: Data) -> Bool {
        guard let (parameters, _) = csi(data) else { return false }
        let fields = parameters.split(separator: ";", omittingEmptySubsequences: false)
        return fields.count > 1 && fields[1].hasSuffix(":3")
    }

    /// The parameters and the final byte, when `data` is one short control
    /// sequence.
    private static func csi(_ data: Data) -> (parameters: String, final: UInt8)? {
        guard (3...64).contains(data.count), data.starts(with: [0x1B, 0x5B]), let final = data.last, (0x40...0x7E).contains(final) else { return nil }
        let parameters = data.dropFirst(2).dropLast()
        guard parameters.allSatisfy({ (0x30...0x3F).contains($0) }) else { return nil }
        return (String(decoding: parameters, as: UTF8.self), final)
    }
}
