// LogsPaneOptions.swift

import BattyXPCCore
import Foundation

/// The checks Batty makes on a Logs Pane query before running `log`. This is a copy of Belfry's
/// macOS rule (`MacOSLogQuery.validationError()` and `LogStreamParams.levelError`), the same one a
/// Belfry server applies before it spawns `log`, with the same order and messages. It is copied
/// rather than imported to keep `BelfryProtocol` out of the `batty` CLI, which it would grow by
/// about 6 MB; `LogsQueryRulePinTests` fails if the copy and Belfry's rule differ. Batty never
/// parses the predicate; `log` does.
public nonisolated enum LogsQueryRule {
    /// Belfry's `LogsService.maxPredicateBytes`.
    public static let maxPredicateBytes = 2_048

    /// Belfry's `MacOSLogQuery.processOrSubsystemKeys`.
    public static let processOrSubsystemKeys: Set<String> = [
        "subsystem", "process", "processimagepath", "processidentifier", "processid", "pid", "sender", "senderimagepath",
    ]

    public static func error(predicate: String, level: LogsQueryLevel) -> String? {
        if predicate.allSatisfy(\.isWhitespace) {
            return "the predicate is empty"
        }
        if predicate.utf8.count > maxPredicateBytes {
            return "the predicate is over \(maxPredicateBytes) bytes"
        }
        if predicate.utf8.contains(0) {
            return "the predicate holds a NUL"
        }
        if level == .debug, !namesProcessOrSubsystem(predicate) {
            return "debug level needs a query that names a process or subsystem"
        }
        return nil
    }

    /// Whether an identifier outside quotes is one of `processOrSubsystemKeys`, case-insensitively.
    /// A lexical check, not a parse.
    static func namesProcessOrSubsystem(_ predicate: String) -> Bool {
        var identifier = ""
        var quote: Character?
        var escaped = false
        for character in predicate + " " {
            if let open = quote {
                if escaped { escaped = false } else if character == "\\" { escaped = true } else if character == open { quote = nil }
                continue
            }
            if character.isLetter || character.isNumber || character == "_" {
                identifier.append(character)
                continue
            }
            if !identifier.isEmpty {
                if processOrSubsystemKeys.contains(identifier.lowercased()) { return true }
                identifier = ""
            }
            if character == "\"" || character == "'" { quote = character }
        }
        return false
    }
}

/// `pane split --view logs --predicate … --level …`: the `viewOptions` keys and every refusal.
/// The `batty` CLI and the app's XPC handler both call these, so the two can't drift.
public nonisolated enum LogsPaneOptions {
    public static let predicateKey = "predicate"
    public static let levelKey = "level"

    /// The predicate refused by `LogsQueryRule`, as a `--predicate` usage error, or nil.
    public static func ruleError(predicate: String, level: LogsQueryLevel) -> String? {
        LogsQueryRule.error(predicate: predicate, level: level).map { "--predicate: \($0)" }
    }

    /// Why `--predicate`/`--level` don't fit the request, or nil: given with another view, a
    /// level without a predicate, or a level outside `LogsQueryLevel`.
    public static func optionsError(kind: PaneContentKind?, predicate: String?, level: String?) -> String? {
        guard predicate != nil || level != nil else { return nil }
        guard kind == .logs else { return "--predicate and --level are only valid with --view logs" }
        guard predicate != nil else { return "--level needs --predicate" }
        if let level, LogsQueryLevel(rawValue: level) == nil {
            return "--level must be one of \(LogsQueryLevel.allCases.map(\.rawValue).joined(separator: ", "))"
        }
        return nil
    }
}
