// JSONNestingTests.swift

import BattyXPCCore
import Foundation
import Testing

nonisolated struct JSONNestingTests {
    private func exceeds(_ limit: Int, _ text: String) -> Bool {
        JSONNesting.exceeds(limit, in: Data(text.utf8))
    }

    @Test func theLimitItselfIsAllowed() {
        #expect(!exceeds(3, #"[{"a":[]}]"#))
        #expect(!exceeds(1, "[],[],[]"))
        #expect(!exceeds(0, "1"))
    }

    @Test func oneMoreIsNot() {
        #expect(exceeds(2, #"[{"a":[]}]"#))
        #expect(exceeds(2, #"[{"a":{}}]"#))
        #expect(exceeds(0, "[]"))
    }

    @Test func bracketsInStringsDoNotCount() {
        #expect(!exceeds(1, #"["[[{{"]"#))
        #expect(!exceeds(1, #"{"[{":"]}"}"#))
    }

    @Test func escapedQuotesDoNotEndAString() {
        #expect(!exceeds(1, #"["a\"[["]"#))
        // The backslash is itself escaped here, so the string ends and the brackets count.
        #expect(exceeds(1, #"["a\\",[]]"#))
    }

    @Test func unclosedBracketsCount() {
        #expect(!exceeds(3, "[[["))
        #expect(exceeds(3, "[[[["))
    }
}
