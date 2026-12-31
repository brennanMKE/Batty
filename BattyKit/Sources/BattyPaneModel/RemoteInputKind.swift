// RemoteInputKind.swift

import Foundation

/// Tells what the user typed or pasted from what the terminal itself writes
/// to a program: focus and mouse reports, and answers to queries.
nonisolated package enum RemoteInputKind {
    private static let escape: UInt8 = 0x1B
    private static let bell: UInt8 = 0x07

    /// False only when `data` is made of nothing but terminal reports. A
    /// modified F3 looks like a cursor report and counts as one.
    package static func isTyped(_ data: Data) -> Bool {
        let bytes = [UInt8](data)
        var index = 0
        while index < bytes.count {
            guard let end = reportEnd(bytes, from: index) else { return true }
            index = end
        }
        return false
    }

    /// The index after the report that starts at `start`; nil when no report does.
    private static func reportEnd(_ bytes: [UInt8], from start: Int) -> Int? {
        guard bytes[start] == escape, start + 1 < bytes.count else { return nil }
        switch bytes[start + 1] {
        case UInt8(ascii: "["): return csiReportEnd(bytes, from: start + 2)
        case UInt8(ascii: "]"), UInt8(ascii: "P"), UInt8(ascii: "_"): return stringEnd(bytes, from: start + 2)
        default: return nil
        }
    }

    private static func csiReportEnd(_ bytes: [UInt8], from start: Int) -> Int? {
        var index = start
        while index < bytes.count, (0x30...0x3F).contains(bytes[index]) { index += 1 }
        let parameters = bytes[start..<index]
        let intermediateStart = index
        while index < bytes.count, (0x20...0x2F).contains(bytes[index]) { index += 1 }
        let intermediates = bytes[intermediateStart..<index]
        guard index < bytes.count else { return nil }
        let end = index + 1
        let prefix = parameters.first
        if intermediates.elementsEqual([UInt8(ascii: "$")]) { return bytes[index] == UInt8(ascii: "y") ? end : nil }
        guard intermediates.isEmpty else { return nil }
        let isReport = switch bytes[index] {
        case UInt8(ascii: "I"), UInt8(ascii: "O"): parameters.isEmpty
        case UInt8(ascii: "M") where parameters.isEmpty: true
        case UInt8(ascii: "M") where isThreeNumbers(parameters): true
        case UInt8(ascii: "M"), UInt8(ascii: "m"): prefix == UInt8(ascii: "<")
        case UInt8(ascii: "R"), UInt8(ascii: "n"), UInt8(ascii: "t"): !parameters.isEmpty
        case UInt8(ascii: "c"): prefix == UInt8(ascii: "?") || prefix == UInt8(ascii: ">")
        case UInt8(ascii: "u"): prefix == UInt8(ascii: "?")
        default: false
        }
        guard isReport else { return nil }
        guard bytes[index] == UInt8(ascii: "M"), parameters.isEmpty else { return end }
        // The oldest mouse report: button, column and row, a byte each. Mode
        // 1005 writes the last two as UTF-8, two bytes each past 95.
        if let column = coordinateEnd(bytes, from: end + 1), let row = coordinateEnd(bytes, from: column) { return row }
        return end + 3 <= bytes.count ? end + 3 : nil
    }

    /// The button, column and row of mode 1015's mouse report.
    private static func isThreeNumbers(_ parameters: ArraySlice<UInt8>) -> Bool {
        let numbers = parameters.split(separator: UInt8(ascii: ";"), omittingEmptySubsequences: false)
        return numbers.count == 3 && numbers.allSatisfy { !$0.isEmpty && $0.allSatisfy { (0x30...0x39).contains($0) } }
    }

    private static func coordinateEnd(_ bytes: [UInt8], from index: Int) -> Int? {
        guard index < bytes.count else { return nil }
        if (0x21...0x7F).contains(bytes[index]) { return index + 1 }
        guard (0xC2...0xDF).contains(bytes[index]), index + 1 < bytes.count, (0x80...0xBF).contains(bytes[index + 1]) else { return nil }
        return index + 2
    }

    /// Two bytes alone are Option with that key, not a string.
    private static func stringEnd(_ bytes: [UInt8], from start: Int) -> Int? {
        guard start < bytes.count else { return nil }
        for index in start..<bytes.count {
            if bytes[index] == bell { return index + 1 }
            if bytes[index] == escape, index + 1 < bytes.count, bytes[index + 1] == UInt8(ascii: "\\") { return index + 2 }
        }
        return bytes.count
    }
}
