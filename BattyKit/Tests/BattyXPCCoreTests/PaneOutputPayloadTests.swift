// PaneOutputPayloadTests.swift

import BattyXPCCore
import Foundation
import Testing

struct PaneOutputPayloadTests {
    private func keys(_ value: some Encodable) throws -> Set<String> {
        let data = try JSONEncoder().encode(value)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return Set(object.keys)
    }

    @Test func requestRoundTrips() throws {
        let request = PaneOutputRequest(paneID: UUID(), tabID: nil, tail: 25)
        #expect(try JSONDecoder().decode(PaneOutputRequest.self, from: try JSONEncoder().encode(request)) == request)
    }

    @Test func replyRoundTripsAndOmitsAnAbsentExitCode() throws {
        let reply = PaneOutputReply(sessionID: UUID(), paneID: UUID(), tabID: UUID(), state: .running, lines: ["a", "b"], truncated: false)
        #expect(try JSONDecoder().decode(PaneOutputReply.self, from: try JSONEncoder().encode(reply)) == reply)
        #expect(try keys(reply).contains("exitCode") == false)
    }

    @Test func replyKeysAreStable() throws {
        let reply = PaneOutputReply(sessionID: UUID(), paneID: UUID(), tabID: UUID(), state: .exited, exitCode: 1, lines: [], truncated: true)
        #expect(try keys(reply) == ["sessionID", "paneID", "tabID", "state", "exitCode", "lines", "truncated"])
    }
}
