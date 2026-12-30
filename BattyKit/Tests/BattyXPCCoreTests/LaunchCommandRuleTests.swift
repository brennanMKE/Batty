// LaunchCommandRuleTests.swift

import BattyXPCCore
import Testing

nonisolated struct LaunchCommandRuleTests {
    @Test func lineFeedCarriageReturnAndCRLFAreRefused() {
        for command in ["a\nb", "a\rb", "a\r\nb", "make\n"] {
            #expect(LaunchCommandRule.refusal(command) == LaunchCommandRule.newlineError)
        }
    }

    @Test func singleLineAndNilAreAccepted() {
        for command in ["echo one; echo two", "cd x && make", "printf 'a\\nb'"] {
            #expect(LaunchCommandRule.refusal(command) == nil)
        }
        #expect(LaunchCommandRule.refusal(nil) == nil)
    }
}
