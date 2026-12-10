// LogsQueryValidationTests.swift

import Foundation
import Testing
@testable import BattyKit

nonisolated struct LogsQueryValidationTests {
    @Test func emptyPredicateIsRefused() {
        #expect(LogsQueryValidation.error(for: .init(predicate: "")) != nil)
    }

    @Test func blankPredicateIsRefused() {
        #expect(LogsQueryValidation.error(for: .init(predicate: "  \n\t")) != nil)
    }

    @Test func predicateOver2KiBIsRefused() {
        let predicate = "subsystem == \"" + String(repeating: "a", count: 2_048) + "\""
        #expect(LogsQueryValidation.error(for: .init(predicate: predicate)) != nil)
    }

    @Test func predicateWithNULIsRefused() {
        #expect(LogsQueryValidation.error(for: .init(predicate: "subsystem == \"a\0b\"")) != nil)
    }

    @Test func debugLevelWithoutProcessOrSubsystemIsRefused() {
        let error = LogsQueryValidation.error(for: .init(predicate: "eventMessage CONTAINS \"x\"", level: .debug))
        #expect(error?.contains("debug") == true)
    }

    @Test func debugLevelNamingSubsystemIsAccepted() {
        #expect(LogsQueryValidation.error(for: .init(predicate: "subsystem == \"com.example\"", level: .debug)) == nil)
    }

    @Test func defaultLevelAnyPredicateIsAccepted() {
        #expect(LogsQueryValidation.error(for: .init(predicate: "eventMessage CONTAINS \"x\"")) == nil)
        #expect(LogsQueryValidation.error(for: .init(predicate: "this is not a predicate", level: .info)) == nil)
    }
}

nonisolated struct LogsCommandTests {
    @Test func runsUsrBinLogWithThePredicateAsOneArgument() {
        let predicate = #"eventMessage CONTAINS "a b; rm -rf ~" AND subsystem == 'x'"#
        let arguments = LogsCommand.arguments(.init(predicate: predicate))
        #expect(LogsCommand.executable.path == "/usr/bin/log")
        #expect(arguments == ["stream", "--style", "ndjson", "--level", "default", "--predicate", predicate])
    }

    @Test func passesTheLevel() {
        let arguments = LogsCommand.arguments(.init(predicate: "subsystem == \"a\"", level: .debug))
        #expect(arguments[arguments.firstIndex(of: "--level")! + 1] == "debug")
    }
}
