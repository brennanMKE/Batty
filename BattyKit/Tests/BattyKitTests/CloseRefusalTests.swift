// CloseRefusalTests.swift

import Testing
@testable import BattyKit

struct CloseRefusalTests {

    @Test func namesTheOneRunningCommand() {
        #expect(CloseRefusal.message(scope: "tab", commands: ["make watch"]) == "tab is running make watch; pass --force (MCP force: true) to end it and close")
    }

    @Test func fallsBackToACommandWhenNoneIsKnown() {
        #expect(CloseRefusal.message(scope: "pane", commands: []) == "pane is running a command; pass --force (MCP force: true) to end it and close")
    }

    @Test func countsTheOtherCommands() {
        #expect(CloseRefusal.message(scope: "session", commands: ["make watch", "npm test"]) == "session is running make watch and 1 more command; pass --force (MCP force: true) to end them and close")
        #expect(CloseRefusal.message(scope: "session", commands: ["make watch", "a", "b"]) == "session is running make watch and 2 more commands; pass --force (MCP force: true) to end them and close")
    }

    @Test func showsALongOrMultilineCommandAsItsCutFirstLine() {
        let long = String(repeating: "x", count: 70)
        #expect(CloseRefusal.display(long) == String(repeating: "x", count: 60) + "…")
        #expect(CloseRefusal.display(String(repeating: "y", count: 60)) == String(repeating: "y", count: 60))
        #expect(CloseRefusal.display("echo one\necho two") == "echo one")
    }
}
