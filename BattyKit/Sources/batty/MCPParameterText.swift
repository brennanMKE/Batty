// MCPParameterText.swift

import BattyXPCCore
import Foundation

/// Rewrites CLI flag spellings in MCP-visible text to the schema keys an MCP
/// caller actually passes (`--timeout` becomes `` `timeout` ``).
///
/// Only prose is touched: backtick code spans stay verbatim. A lone short
/// flag (`-c`) is never rewritten, because short names appear as parameter
/// references only in `-x/--long` pairs, and a lone one is usually part of a
/// shell snippet such as `$SHELL -l -i -c`. Flags the map doesn't know (another
/// verb's) are left alone.
nonisolated enum MCPParameterText {
    /// CLI spelling to replacement, for the verb's visible properties only.
    static func spellings(for verb: CapabilitiesVerbPayload, hidden: Set<String>) -> [String: String] {
        var map: [String: String] = [:]
        for (key, property) in verb.inputSchema.properties where !hidden.contains(key) {
            for name in property.names {
                map[name] = "`\(key)`"
            }
            for (value, names) in property.enumValueNames ?? [:] {
                for name in names {
                    map[name] = "`\(key)` \"\(value)\""
                }
            }
        }
        return map
    }

    static func rewrite(_ text: String, spellings: [String: String]) -> String {
        guard !spellings.isEmpty else { return text }
        return text.split(separator: "`", omittingEmptySubsequences: false)
            .enumerated()
            .map { index, segment in index.isMultiple(of: 2) ? rewriteProse(String(segment), spellings: spellings) : String(segment) }
            .joined(separator: "`")
    }

    private static let flagPattern = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_$-])(-{1,2}[A-Za-z][A-Za-z0-9-]*)(?:/(-{1,2}[A-Za-z][A-Za-z0-9-]*))?( <[a-z-]+>)?"#
    )

    private static func rewriteProse(_ text: String, spellings: [String: String]) -> String {
        let source = text as NSString
        var result = ""
        var cursor = 0
        for match in flagPattern.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            let first = source.substring(with: match.range(at: 1))
            let second = match.range(at: 2).location == NSNotFound ? nil : source.substring(with: match.range(at: 2))
            let replacement: String
            if let second {
                let a = spellings[first], b = spellings[second]
                if let a, a == b {
                    replacement = a
                } else if a != nil || b != nil {
                    replacement = (longReplacement(first, spellings) ?? first) + "/" + (longReplacement(second, spellings) ?? second)
                } else {
                    continue
                }
            } else if let long = longReplacement(first, spellings) {
                replacement = long
            } else {
                continue
            }
            result += source.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            result += replacement
            cursor = match.range.location + match.range.length
        }
        result += source.substring(from: cursor)
        return result
    }

    private static func longReplacement(_ token: String, _ spellings: [String: String]) -> String? {
        token.hasPrefix("--") ? spellings[token] : nil
    }
}
