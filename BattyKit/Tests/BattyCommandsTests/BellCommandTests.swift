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

    @Test func listJSONIsAnObjectEchoingTheFilter() throws {
        let entry = BellListEntryPayload(id: UUID(), time: "2026-11-29T00:00:00Z", firstTime: "2026-11-29T00:00:00Z", windowID: nil, sessionID: id, paneID: nil, tabID: nil, path: "p", title: "t", body: nil, summary: nil, source: .cli, repeatCount: 1, seen: false)
        let object = try Self.jsonObject(BellListReply(entries: [entry], sessionID: id, unreadOnly: true))
        #expect(Set(object.keys) == ["entries", "sessionID", "unreadOnly"])
        #expect(object["sessionID"] as? String == id.uuidString)
        #expect(object["unreadOnly"] as? Bool == true)
    }

    @Test func listJSONOmitsSessionIDWhenUnfiltered() throws {
        let object = try Self.jsonObject(BellListReply(entries: []))
        #expect(Set(object.keys) == ["entries", "unreadOnly"])
    }

    private static func jsonObject<T: Encodable>(_ value: T) throws -> [String: Any] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try #require(try JSONSerialization.jsonObject(with: encoder.encode(value)) as? [String: Any])
    }

    @Test func listParsesSelf() throws {
        #expect(try BellListCommand.parse(["--self"]).`self`)
    }

    @Test func listSessionAndSelfTogetherFailValidation() {
        #expect(throws: (any Error).self) { try BellListCommand.parse(["--session", id.uuidString, "--self"]) }
    }

    @Test func listSelfResolvesBattySessionID() throws {
        #expect(try listSessionFilter(session: nil, isSelf: true, environment: ["BATTY_SESSION_ID": id.uuidString]) == id)
    }

    @Test func listSelfOutsideBattyFails() {
        #expect(throws: (any Error).self) { try listSessionFilter(session: nil, isSelf: true, environment: [:]) }
    }

    @Test func listWithNeitherFlagHasNoSessionFilter() throws {
        #expect(try listSessionFilter(session: nil, isSelf: false, environment: ["BATTY_SESSION_ID": id.uuidString]) == nil)
    }

    @Test func reminderListParsesSelf() throws {
        #expect(try ReminderListCommand.parse(["--self"]).`self`)
    }

    @Test func reminderListSessionAndSelfTogetherFailValidation() {
        #expect(throws: (any Error).self) { try ReminderListCommand.parse(["--session", id.uuidString, "--self"]) }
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
