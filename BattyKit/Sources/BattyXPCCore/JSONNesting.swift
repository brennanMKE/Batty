// JSONNesting.swift

import Foundation

/// Counts nesting in the raw bytes, before `JSONDecoder` builds a recursive type from them:
/// such a type uses stack for every level, and a secondary thread has only 512 KB.
public nonisolated enum JSONNesting {
    /// The deepest JSON Batty reads from an agent.
    public static let agentLimit = 64

    /// Reads UTF-8 only. In UTF-16 or UTF-32, which `JSONDecoder` also accepts, the count can be
    /// wrong; a caller rules those out by refusing a zero byte.
    public static func exceeds(_ limit: Int, in data: Data) -> Bool {
        var depth = 0
        var inString = false
        var escaped = false
        for byte in data {
            if inString {
                if escaped {
                    escaped = false
                } else if byte == UInt8(ascii: "\\") {
                    escaped = true
                } else if byte == UInt8(ascii: "\"") {
                    inString = false
                }
                continue
            }
            switch byte {
            case UInt8(ascii: "\""):
                inString = true
            case UInt8(ascii: "["), UInt8(ascii: "{"):
                depth += 1
                if depth > limit { return true }
            case UInt8(ascii: "]"), UInt8(ascii: "}"):
                depth -= 1
            default:
                break
            }
        }
        return false
    }
}
