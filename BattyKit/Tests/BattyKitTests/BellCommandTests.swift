// BellCommandTests.swift

import ArgumentParser
import BattyXPCCore
import Foundation
import Testing
@testable import batty

struct BellCommandTests {
    private let id = UUID()

    @Test(arguments: [
        ["--session", UUID().uuidString, "--all"],
        ["--tab", UUID().uuidString, "--all"],
        ["--session", UUID().uuidString, "--tab", UUID().uuidString],
    ])
    func clearRejectsMoreThanOneTarget(arguments: [String]) {
        #expect(throws: (any Error).self) { try BellClearCommand.parse(arguments) }
    }

    @Test func clearWithoutTargetOutsideBattyIsUsageError() {
        #expect(throws: ValidationError.self) {
            try BellClearCommand.resolveTarget(session: nil, tab: nil, all: false, environment: [:])
        }
    }

    @Test func clearWithoutTargetUsesBattySessionID() throws {
        let target = try BellClearCommand.resolveTarget(session: nil, tab: nil, all: false, environment: ["BATTY_SESSION_ID": id.uuidString])
        #expect(target == .session(id))
    }

    @Test func clearAllIgnoresEnvironment() throws {
        let target = try BellClearCommand.resolveTarget(session: nil, tab: nil, all: true, environment: ["BATTY_SESSION_ID": id.uuidString])
        #expect(target == .all)
    }

    @Test func listPlainTextShowsReadState() {
        func payload(seen: Bool, repeatCount: Int) -> BellListEntryPayload {
            BellListEntryPayload(id: id, time: "2027-01-15T08:00:00Z", firstTime: "2027-01-15T08:00:00Z", windowID: nil, sessionID: nil,
                                 paneID: nil, tabID: nil, path: "S › Pane 1 › zsh", title: "Done", body: nil, summary: nil,
                                 source: .cli, repeatCount: repeatCount, seen: seen)
        }
        let calendar = Calendar(identifier: .gregorian)
        let unread = BellListCommand.plainTextLine(payload(seen: false, repeatCount: 1), calendar: calendar, locale: Locale(identifier: "en_US"))
        let read = BellListCommand.plainTextLine(payload(seen: true, repeatCount: 3), calendar: calendar, locale: Locale(identifier: "en_US"))
        #expect(unread.hasPrefix(id.uuidString))
        #expect(unread.contains("  unread  S › Pane 1 › zsh  Done"))
        #expect(!unread.contains("×"))
        #expect(read.contains("  read  "))
        #expect(read.hasSuffix("  ×3"))
    }

    @Test func jumpPlainTextIsSilentWhenNothingUnread() {
        #expect(BellJumpCommand.plainText(BellJumpReply(jumped: false)) == nil)
        #expect(BellJumpCommand.plainText(BellJumpReply(jumped: true, id: id)) == id.uuidString)
    }

    @Test func muteWithoutSessionOutsideBattyIsUsageError() {
        #expect(throws: ValidationError.self) {
            try SessionMuteCommand.resolveSessionID(flag: nil, environment: [:])
        }
    }

    @Test func muteUsesBattySessionID() throws {
        #expect(try SessionMuteCommand.resolveSessionID(flag: nil, environment: ["BATTY_SESSION_ID": id.uuidString]) == id)
    }
}
