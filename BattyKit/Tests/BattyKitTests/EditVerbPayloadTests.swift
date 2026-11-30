// EditVerbPayloadTests.swift

import BattyXPCCore
import Foundation
import Testing

nonisolated struct EditVerbPayloadTests {
    private func roundTrips<T: Codable & Equatable>(_ value: T) throws -> Bool {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value)) == value
    }

    @Test func sessionSetRequestWithSymbolRoundTrips() throws {
        #expect(try roundTrips(SessionSetRequest(sessionID: UUID(), symbolName: "leaf.fill")))
        #expect(try roundTrips(SessionSetRequest(sessionID: nil, symbol: "hammer")))
        #expect(try roundTrips(SessionSetRequest(sessionID: nil, resetSymbol: true)))
        #expect(try roundTrips(SessionEditReply(sessionID: UUID(), title: "t", color: "green", symbolName: "leaf.fill")))
        #expect(try roundTrips(SessionEditReply(sessionID: UUID(), title: "t", color: "green", symbol: "hammer", symbolName: "hammer.fill")))
    }

    @Test func sessionEditReplyDecodesWithoutSymbol() throws {
        let json = #"{"sessionID":"\#(UUID().uuidString)","title":"t","color":"green","symbolName":"leaf.fill"}"#
        let reply = try JSONDecoder().decode(SessionEditReply.self, from: Data(json.utf8))
        #expect(reply.symbol == nil)
        #expect(reply.symbolName == "leaf.fill")
    }

    @Test func sessionEditReplyEncodesNameAndTitle() throws {
        let data = try JSONEncoder().encode(SessionEditReply(sessionID: UUID(), title: "Build", color: "green"))
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["name"] as? String == "Build")
        #expect(object["title"] as? String == "Build")
    }

    @Test func sessionEditReplyDecodesWithoutName() throws {
        let json = #"{"sessionID":"\#(UUID().uuidString)","title":"Build","color":"green"}"#
        let reply = try JSONDecoder().decode(SessionEditReply.self, from: Data(json.utf8))
        #expect(reply.name == "Build")
        #expect(reply.name == reply.title)
    }

    @Test func sessionSetRequestDecodesWithoutSymbolKeys() throws {
        let json = #"{"color":"green","resetColor":false,"clearTheme":false}"#
        let request = try JSONDecoder().decode(SessionSetRequest.self, from: Data(json.utf8))
        #expect(request.color == "green")
        #expect(request.symbol == nil)
        #expect(request.symbolName == nil)
        #expect(!request.resetSymbol)
    }

    @Test func everyRequestRoundTripsOffTheMainActor() throws {
        let id = UUID()
        #expect(try roundTrips(SessionRenameRequest(sessionID: id, name: "Build")))
        #expect(try roundTrips(SessionRenameRequest(sessionID: nil, name: nil)))
        #expect(try roundTrips(SessionSetRequest(sessionID: id, color: "green", resetColor: false, theme: nil, darkTheme: "Dracula", lightTheme: nil, clearTheme: false)))
        #expect(try roundTrips(SessionEditReply(sessionID: id, title: "Build", color: "green", themeDark: "Dracula", themeLight: nil)))
        #expect(try roundTrips(TabRenameRequest(tabID: id, title: "Logs")))
        #expect(try roundTrips(TabRenameReply(tabID: id, title: "Logs")))
        #expect(try roundTrips(TabCloseRequest(tabID: nil)))
        #expect(try roundTrips(TabCloseReply(tabID: id, paneClosed: true, sessionClosed: false)))
        #expect(try roundTrips(ReminderListRequest(sessionID: id)))
        #expect(try roundTrips(ReminderListReply(reminders: [ReminderListEntry(id: id, sessionID: id, sessionName: "A", state: .pending, dueAt: "2026-11-20T10:00:00Z", note: "x", kind: .instant, read: nil)])))
        #expect(try roundTrips(ReminderCancelRequest(id: id)))
        #expect(try roundTrips(ReminderCancelReply(id: id, sessionID: id, result: .removed)))
        #expect(try roundTrips(ReminderCancelReply(id: id, sessionID: id, result: .cancelled)))
        #expect(try roundTrips(BackgroundApplyRequest(level: .session(nil), source: .hostedID("https://x/y.png"), imageOpacityPercent: 20, terminalOpacityPercent: nil)))
        #expect(try roundTrips(BackgroundApplyReply(level: "tab", id: id, imagePath: "/tmp/a.png", imageOpacityPercent: 20, terminalOpacityPercent: 90, followsNextLevel: false)))
    }

    @Test func backgroundApplyLevelRoundTrips() throws {
        let id = UUID()
        for level in [BackgroundApplyRequest.Level.session(nil), .session(id), .pane(id), .tab(id)] {
            #expect(try roundTrips(BackgroundApplyRequest(level: level, source: ProjectWriteRequest.BackgroundChoice.none, imageOpacityPercent: nil, terminalOpacityPercent: nil)))
        }
    }

    @Test func reminderEntryOmitsNilFields() throws {
        let entry = ReminderListEntry(id: UUID(), sessionID: UUID(), sessionName: nil, state: .due, dueAt: nil, note: nil, kind: nil, read: true)
        let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(entry)) as? [String: Any])
        #expect(Set(object.keys) == ["id", "sessionID", "state", "read"])
    }

    @Test func tabCloseReplyRoundTripsRemovedBellCounts() throws {
        let reply = TabCloseReply(tabID: UUID(), paneClosed: false, sessionClosed: false, removedBellCount: 1, removedUnreadBellCount: 0)
        #expect(try roundTrips(reply))
        let raw = try #require(JSONSerialization.jsonObject(with: try JSONEncoder().encode(reply)) as? [String: Any])
        #expect(raw["removedBellCount"] as? Int == 1)
        #expect(raw["removedUnreadBellCount"] as? Int == 0)
    }
}

extension EditVerbPayloadTests {
    @Test func endedCommandRoundTripsAndIsAbsentFromAnOlderReply() throws {
        let reply = TabCloseReply(tabID: UUID(), endedCommand: "make watch")
        #expect(try JSONDecoder().decode(TabCloseReply.self, from: JSONEncoder().encode(reply)) == reply)
        let older = try JSONDecoder().decode(TabCloseReply.self, from: Data(#"{"tabID":"\#(UUID().uuidString)","paneClosed":false,"sessionClosed":false}"#.utf8))
        #expect(older.endedCommand == nil)
    }
}
