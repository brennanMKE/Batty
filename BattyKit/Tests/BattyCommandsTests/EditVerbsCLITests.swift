// EditVerbsCLITests.swift

import ArgumentParser
import BattyXPCCore
import Foundation
import Testing
@testable import batty

struct SessionEditCLITests {
    @Test func renameNeedsANameOrReset() throws {
        #expect(throws: (any Error).self) { try SessionRenameCommand.parse([]) }
        #expect(throws: (any Error).self) { try SessionRenameCommand.parse(["Build", "--reset"]) }
        #expect(try SessionRenameCommand.parse(["--reset"]).makeRequest(sessionID: nil).name == nil)
    }

    @Test func blankNameIsAValidationError() {
        #expect(throws: (any Error).self) { try SessionRenameCommand.parse(["   "]) }
    }

    @Test func setNeedsAnOption() {
        #expect(throws: (any Error).self) { try SessionSetCommand.parse([]) }
    }

    @Test func colorAndResetColorAreExclusive() {
        #expect(throws: (any Error).self) { try SessionSetCommand.parse(["--color", "green", "--reset-color"]) }
        #expect(throws: (any Error).self) { try SessionSetCommand.parse(["--color", "plaid"]) }
    }

    @Test func themeFormsAreExclusive() {
        #expect(throws: (any Error).self) { try SessionSetCommand.parse(["--theme", "A", "--dark-theme", "B"]) }
        #expect(throws: (any Error).self) { try SessionSetCommand.parse(["--light-theme", "A", "--no-theme"]) }
        #expect(throws: (any Error).self) { try SessionSetCommand.parse(["--theme", "A", "--no-theme"]) }
    }

    @Test func sessionSetSymbolOptionsAreExclusive() {
        #expect(throws: (any Error).self) { try SessionSetCommand.parse(["--symbol", "hammer", "--symbol-name", "leaf.fill"]) }
        #expect(throws: (any Error).self) { try SessionSetCommand.parse(["--symbol-name", "leaf.fill", "--reset-symbol"]) }
        #expect(throws: (any Error).self) { try SessionSetCommand.parse(["--symbol", "hammer", "--reset-symbol"]) }
        #expect(throws: (any Error).self) { try SessionSetCommand.parse(["--symbol", "not-curated"]) }
    }

    @Test func sessionSetCuratedSymbolPassesTheCuratedName() throws {
        let request = try SessionSetCommand.parse(["--symbol", "hammer"]).makeRequest(sessionID: nil)
        #expect(request.symbol == "hammer")
        #expect(request.symbolName == nil)
    }

    @Test func sessionSetResetSymbolAloneIsEnough() throws {
        let request = try SessionSetCommand.parse(["--reset-symbol"]).makeRequest(sessionID: nil)
        #expect(request.resetSymbol)
    }

    @Test func requestCarriesTheFlags() throws {
        let id = UUID()
        let request = try SessionSetCommand.parse(["--color", "Green", "--dark-theme", "Dracula"]).makeRequest(sessionID: id)
        #expect(request == SessionSetRequest(sessionID: id, color: "green", resetColor: false, theme: nil, darkTheme: "Dracula", lightTheme: nil, clearTheme: false))
    }
}

struct TabEditCLITests {
    @Test func renameNeedsANameOrReset() throws {
        #expect(throws: (any Error).self) { try TabRenameCommand.parse([]) }
        #expect(throws: (any Error).self) { try TabRenameCommand.parse(["Logs", "--reset"]) }
        #expect(try TabRenameCommand.parse(["Logs"]).title == "Logs")
    }

    @Test func closeParsesTab() throws {
        let id = UUID().uuidString
        #expect(try TabCloseCommand.parse(["--tab", id, "--json"]).tab == id)
    }
}

struct ReminderCLITests {
    @Test func theTreeContainsReminderListAndCancel() throws {
        let noun = try #require(BattyCLI.configuration.subcommands.first { $0.configuration.commandName == "reminder" })
        #expect(noun.configuration.subcommands.map { $0.configuration.commandName } == ["list", "cancel"])
    }

    @Test func cancelRejectsANonUUID() {
        #expect(throws: (any Error).self) { try ReminderCancelCommand.parse(["not-a-uuid"]) }
    }

    @Test func tableShowsStateIdSessionDueAndNote() {
        let id = UUID()
        let table = ReminderListCommand.table([
            ReminderListEntry(id: id, sessionID: UUID(), sessionName: "Build", state: .pending, dueAt: "2026-11-20T10:00:00Z", note: "deploy", kind: .instant),
        ])
        let lines = table.split(separator: "\n").map(String.init)
        #expect(lines[0].hasPrefix("STATE") && lines[0].contains("ID") && lines[0].contains("SESSION") && lines[0].contains("DUE") && lines[0].hasSuffix("NOTE"))
        #expect(lines[1].hasPrefix("pending") && lines[1].contains(id.uuidString) && lines[1].contains("Build") && lines[1].hasSuffix("deploy"))
        #expect(ReminderListCommand.table([]) == "No Reminders.")
    }
}

struct EditVerbAnnotationTests {
    @Test func tabCloseAndReminderCancelAreDestructive() {
        #expect(CapabilitiesCommand.annotations(forVerbPath: "tab close").destructiveHint)
        #expect(CapabilitiesCommand.annotations(forVerbPath: "reminder cancel").destructiveHint)
    }

    @Test func renameAndSetAreIdempotentEdits() {
        for path in ["session rename", "session set", "tab rename", "background apply"] {
            let hints = CapabilitiesCommand.annotations(forVerbPath: path)
            #expect(!hints.readOnlyHint && !hints.destructiveHint && hints.idempotentHint, "\(path)")
        }
        #expect(CapabilitiesCommand.annotations(forVerbPath: "reminder list").readOnlyHint)
    }
}
