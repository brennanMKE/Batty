// PaneClosePayloadTests.swift

import Foundation
import Testing
@testable import BattyKit

// MARK: - Off-actor compile-time isolation guards
//
// Mirrors the guard pattern in `PaneSplitPayloadTests.swift`: nesting does
// not propagate the guard, so `PaneCloseRequest`/`PaneCloseReply` each need
// their own direct round trip here even though `PaneSplitRequest` already
// has one.

private nonisolated func roundTripOffActor(_ request: PaneCloseRequest) throws -> PaneCloseRequest {
    let data = try JSONEncoder().encode(request)
    return try JSONDecoder().decode(PaneCloseRequest.self, from: data)
}

private nonisolated func roundTripOffActor(_ reply: PaneCloseReply) throws -> PaneCloseReply {
    let data = try JSONEncoder().encode(reply)
    return try JSONDecoder().decode(PaneCloseReply.self, from: data)
}

/// Covers `PaneCloseRequest`/`PaneCloseReply` (#0283) — the request/reply
/// shapes for the second mutating XPC verb.
struct PaneClosePayloadTests {

    // MARK: - PaneCloseRequest

    @Test func requestRoundTripsWithExplicitPaneID() throws {
        let paneID = UUID()
        let request = PaneCloseRequest(paneID: paneID)
        let data = try JSONEncoder().encode(request)
        let decoded = try JSONDecoder().decode(PaneCloseRequest.self, from: data)
        #expect(decoded == request)
        #expect(decoded.paneID == paneID)
    }

    @Test func requestRoundTripsWithNilPaneID() throws {
        let request = PaneCloseRequest(paneID: nil)
        let data = try JSONEncoder().encode(request)
        let decoded = try JSONDecoder().decode(PaneCloseRequest.self, from: data)
        #expect(decoded == request)
        #expect(decoded.paneID == nil)
    }

    @Test func requestRoundTripsOffActor() throws {
        let decoded = try roundTripOffActor(PaneCloseRequest(paneID: UUID()))
        #expect(decoded.paneID != nil)
    }

    @Test func requestRoundTripsInsideXPCRequestPayload() throws {
        let request = PaneCloseRequest(paneID: UUID())
        let requestData = try JSONEncoder().encode(request)
        let envelope = XPCRequest(verb: XPCVerb.paneClose, payload: requestData)
        let envelopeData = try JSONEncoder().encode(envelope)
        let decodedEnvelope = try JSONDecoder().decode(XPCRequest.self, from: envelopeData)
        let decodedRequest = try JSONDecoder().decode(PaneCloseRequest.self, from: decodedEnvelope.payload!)
        #expect(decodedRequest == request)
    }

    // MARK: - PaneCloseReply

    @Test func replyRoundTrips() throws {
        let reply = PaneCloseReply(paneID: UUID(), sessionID: UUID(), closedTabIDs: [UUID(), UUID()], sessionClosed: true)
        let data = try JSONEncoder().encode(reply)
        let decoded = try JSONDecoder().decode(PaneCloseReply.self, from: data)
        #expect(decoded == reply)
    }

    @Test func replyRoundTripsOffActor() throws {
        _ = try roundTripOffActor(PaneCloseReply(paneID: UUID(), sessionID: UUID(), closedTabIDs: [UUID(), UUID()], sessionClosed: true))
    }

    @Test func replyRoundTripsInsideXPCResponsePayload() throws {
        let reply = PaneCloseReply(paneID: UUID(), sessionID: UUID(), closedTabIDs: [UUID(), UUID()], sessionClosed: true)
        let payloadData = try JSONEncoder().encode(reply)
        let response = XPCResponse(ok: true, payload: payloadData)
        let responseData = try JSONEncoder().encode(response)
        let decodedResponse = try JSONDecoder().decode(XPCResponse.self, from: responseData)
        let decodedReply = try JSONDecoder().decode(PaneCloseReply.self, from: decodedResponse.payload!)
        #expect(decodedReply == reply)
    }

    // MARK: - Wire-shape stability (round trips are shape-blind — the
    // encoder and decoder change together — only a raw-JSON-key assertion
    // catches a rename that both sides agree on)

    @Test func requestJSONTopLevelKeysAreStable() throws {
        let request = PaneCloseRequest(paneID: UUID())
        let data = try JSONEncoder().encode(request)
        let raw = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(raw.keys) == ["paneID"])
    }

    @Test func replyJSONTopLevelKeysAreStable() throws {
        let reply = PaneCloseReply(paneID: UUID(), sessionID: UUID(), closedTabIDs: [UUID(), UUID()], sessionClosed: true)
        let data = try JSONEncoder().encode(reply)
        let raw = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(raw.keys) == ["paneID", "sessionID", "closedTabIDs", "sessionClosed"])
    }

    @Test func replyDecodesTheEmptyReplyAnOlderAppSends() throws {
        let decoded = try JSONDecoder().decode(PaneCloseReply.self, from: Data("{}".utf8))
        #expect(decoded == PaneCloseReply())
        #expect(decoded.paneID == nil)
        #expect(decoded.closedTabIDs == nil)
        #expect(decoded.sessionClosed == nil)
    }

    @Test func replyDecodesWhenALaterBuildAddsFields() throws {
        let paneID = UUID()
        let json = #"{"paneID":"\#(paneID.uuidString)","closedTabIDs":[],"sessionClosed":false,"futureField":1}"#
        let decoded = try JSONDecoder().decode(PaneCloseReply.self, from: Data(json.utf8))
        #expect(decoded.paneID == paneID)
        #expect(decoded.closedTabIDs == [])
        #expect(decoded.sessionClosed == false)
    }

    // MARK: - XPCVerb

    @Test func xpcVerbPaneCloseMatchesLiteral() {
        #expect(XPCVerb.paneClose == "paneClose")
    }

    @Test func xpcVerbPaneCloseIsDistinctFromOtherVerbs() {
        let verbs: Set<String> = [XPCVerb.status, XPCVerb.list, XPCVerb.sessionInfo, XPCVerb.paneSplit, XPCVerb.paneClose]
        #expect(verbs.count == 5)
    }

    @Test func removedBellCountsRoundTripAndAreAbsentFromAnOlderReply() throws {
        let reply = PaneCloseReply(paneID: UUID(), sessionID: UUID(), closedTabIDs: [UUID()], sessionClosed: false, removedBellCount: 3, removedUnreadBellCount: 1)
        #expect(try roundTripOffActor(reply) == reply)
        let raw = try #require(JSONSerialization.jsonObject(with: try JSONEncoder().encode(reply)) as? [String: Any])
        #expect(raw["removedBellCount"] as? Int == 3)
        #expect(raw["removedUnreadBellCount"] as? Int == 1)
        let older = try JSONDecoder().decode(PaneCloseReply.self, from: Data(#"{"paneID":"\#(UUID().uuidString)"}"#.utf8))
        #expect(older.removedBellCount == nil)
        #expect(older.removedUnreadBellCount == nil)
    }
}

extension PaneClosePayloadTests {
    @Test func endedCommandsRoundTripsAndIsAbsentFromAnOlderReply() throws {
        let reply = PaneCloseReply(paneID: UUID(), endedCommands: ["make watch", "npm test"])
        #expect(try JSONDecoder().decode(PaneCloseReply.self, from: JSONEncoder().encode(reply)) == reply)
        let older = try JSONDecoder().decode(PaneCloseReply.self, from: Data(#"{"paneID":"\#(UUID().uuidString)"}"#.utf8))
        #expect(older.endedCommands == nil)
    }
}
