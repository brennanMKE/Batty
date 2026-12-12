// ReplayBoundary.swift

import Foundation

/// Where a replay may start once output was dropped from its front. A cut at
/// a byte offset can land inside a string sequence's payload (an OSC, DCS or
/// APC string, such as a kitty-graphics chunk's base64), which a terminal
/// then prints as text. Shared by BattyHost's ring and a remote Tab's replay.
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
}
