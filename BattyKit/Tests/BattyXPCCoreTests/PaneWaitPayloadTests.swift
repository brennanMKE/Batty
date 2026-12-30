// PaneWaitPayloadTests.swift

import BattyXPCCore
import Foundation
import Testing

struct PaneWaitPayloadTests {
    private func keys(_ value: some Encodable) throws -> Set<String> {
        let data = try JSONEncoder().encode(value)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return Set(object.keys)
    }

    @Test func waitRequestRoundTrips() throws {
        let request = PaneWaitRequest(paneID: UUID(), tabID: UUID(), waitTimeoutSeconds: 12.5)
        #expect(try JSONDecoder().decode(PaneWaitRequest.self, from: try JSONEncoder().encode(request)) == request)
    }

    @Test func waitReplyUsesTheSameKeysAsTabNewWait() throws {
        let ids = (UUID(), UUID(), UUID())
        let wait = PaneWaitReply(sessionID: ids.0, paneID: ids.1, tabID: ids.2, exitCode: 3, durationMs: 40, waitResult: .exited)
        let tabNew = TabNewReply(sessionID: ids.0, paneID: ids.1, tabID: ids.2, exitCode: 3, durationMs: 40, waitResult: .exited)
        #expect(try keys(wait) == keys(tabNew))
    }

    @Test func waitReplyEncodesCommandWhenSetAndOmitsItWhenNil() throws {
        let with = PaneWaitReply(sessionID: UUID(), paneID: UUID(), tabID: UUID(), exitCode: 0, durationMs: 1, waitResult: .exited, command: "make")
        let object = try #require(try JSONSerialization.jsonObject(with: try JSONEncoder().encode(with)) as? [String: Any])
        #expect(object["command"] as? String == "make")
        let without = PaneWaitReply(sessionID: UUID(), paneID: UUID(), tabID: UUID(), exitCode: 0, durationMs: 1, waitResult: .exited)
        #expect(try !keys(without).contains("command"))
    }

    @Test func stateReplyEncodesDatesAsISO8601() throws {
        let reply = PaneStateReply(sessionID: UUID(), paneID: UUID(), tabID: UUID(), state: .exited, exitCode: 0, durationMs: 5, startedAt: "2027-01-15T08:00:00Z", endedAt: "2027-01-15T08:00:05Z")
        let object = try #require(try JSONSerialization.jsonObject(with: try JSONEncoder().encode(reply)) as? [String: Any])
        #expect(object["startedAt"] as? String == "2027-01-15T08:00:00Z")
        #expect(object["endedAt"] as? String == "2027-01-15T08:00:05Z")
        #expect(object["state"] as? String == "exited")
    }

    @Test func stateReplyOmitsAbsentFields() throws {
        let reply = PaneStateReply(sessionID: UUID(), paneID: UUID(), tabID: UUID(), state: .none)
        #expect(try keys(reply) == ["sessionID", "paneID", "tabID", "state"])
    }

    @Test(arguments: CommandRunStateName.allCases)
    func everyStateNameRoundTrips(_ name: CommandRunStateName) throws {
        #expect(try JSONDecoder().decode(CommandRunStateName.self, from: try JSONEncoder().encode(name)) == name)
    }
}
