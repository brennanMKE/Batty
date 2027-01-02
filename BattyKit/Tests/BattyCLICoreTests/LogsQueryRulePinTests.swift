// LogsQueryRulePinTests.swift

import BattyCLICore
import BattyXPCCore
import BelfryProtocol
import Foundation
import Testing

/// `LogsQueryRule` is a copy of Belfry's macOS rule; these fail when the two differ.
nonisolated struct LogsQueryRulePinTests {
    static let keyPredicates: [String] = MacOSLogQuery.processOrSubsystemKeys.sorted().flatMap { key in
        [
            "\(key.uppercased()) == \"x\"",
            "\(mixedCase(key)) == \"x\"",
        ]
    }

    static let predicates: [String] = [
        "",
        "   ",
        "\t",
        "\n",
        " \t\n ",
        String(repeating: "a", count: 2_048),
        String(repeating: "a", count: 2_049),
        "subsystem == \"" + String(repeating: "a", count: 2_048 - 15) + "\"",
        String(repeating: "é", count: 1_025),
        String(repeating: "é", count: 1_024),
        String(repeating: "\u{1F600}", count: 513),
        "a\u{0}b",
        "subsystem == \"a\u{0}b\"",
        "eventMessage CONTAINS \"subsystem\"",
        "eventMessage CONTAINS 'process'",
        "eventMessage CONTAINS \"a\\\"subsystem\"",
        "eventMessage CONTAINS \"a\\\" subsystem == 'x'\"",
        "eventMessage CONTAINS \"a\\\"\" AND subsystem == \"x\"",
        "subsystemX == \"x\"",
        "x_process == 1",
        "process2 == 1",
        "eventMessage CONTAINS \"error\"",
        "category == \"net\"",
        "subsystem==\"x\"",
        "(pid == 42)",
        "messageType == 16",
    ] + keyPredicates

    static func mixedCase(_ key: String) -> String {
        String(key.enumerated().map { $0.offset.isMultiple(of: 2) ? Character($0.element.uppercased()) : $0.element })
    }

    static func belfryMessage(_ predicate: String, _ level: LogsQueryLevel) -> String? {
        let params = BelfryProtocol.LogStreamParams(
            query: .predicate(predicate),
            level: BelfryProtocol.LogLevel(rawValue: level.rawValue)
        )
        return params.validationError(dialect: BelfryProtocol.LogDialect.macOS)?.message
    }

    @Test(arguments: LogsQueryLevel.allCases)
    func everyPredicateMatchesBelfry(level: LogsQueryLevel) {
        for predicate in Self.predicates {
            #expect(
                LogsQueryRule.error(predicate: predicate, level: level) == Self.belfryMessage(predicate, level),
                "\(level.rawValue): \(predicate.debugDescription.prefix(80))"
            )
        }
    }

    @Test func tableReachesEveryOutcome() {
        let messages = Set(LogsQueryLevel.allCases.flatMap { level in
            Self.predicates.map { LogsQueryRule.error(predicate: $0, level: level) }
        })
        #expect(messages == [
            nil,
            "the predicate is empty",
            "the predicate is over 2048 bytes",
            "the predicate holds a NUL",
            "debug level needs a query that names a process or subsystem",
        ])
    }

    @Test func keySetMatchesBelfry() {
        #expect(LogsQueryRule.processOrSubsystemKeys == MacOSLogQuery.processOrSubsystemKeys)
    }

    @Test func byteLimitMatchesBelfry() {
        #expect(LogsQueryRule.maxPredicateBytes == BelfryProtocol.LogsService.maxPredicateBytes)
    }
}
