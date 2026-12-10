// GatewayDataCodingTests.swift

import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

nonisolated struct GatewayDataCodingTests {
    static let target = GatewayServerTarget(pin: "ab12", address: GatewayServerAddress(kind: .manual, host: "10.0.0.2", port: 7443))
    static let open = DataOpen(service: "host", version: 1, topic: "state", params: .object(["interval": .double(2.5), "source": .string("host")]))

    static let reasons: [GatewayDataEnded.Reason] = [
        .refused(DataError(code: .unknownService, message: "no such service")),
        .refused(DataError(code: .other("brandNew"))),
        .ended(DataEnded(reason: .targetEnded)),
        .ended(DataEnded(reason: .tooSlow, message: "behind")),
        .disconnected(.policy(reason: "not paired")),
        .disconnected(.protocolError(code: 1002)),
        .disconnected(.unauthorized(GatewayAuthChallenge(error: "invalid_token", description: "sign in", maxAge: 60))),
        .disconnected(.http(status: 404)),
        .failed(.notPaired(pin: "ab12")),
        .failed(.transport(domain: "NSURLErrorDomain", code: -1004, message: "refused")),
    ]

    static var messages: [GatewayMessage] {
        [
            .dataOpen(GatewayDataOpen(subscriptionID: 1, target: target, open: open)),
            .dataOpen(GatewayDataOpen(subscriptionID: 2, target: GatewayServerTarget(pin: "cd"), open: DataOpen(service: "git", version: 1, topic: "status"), paused: true)),
            .dataOpened(GatewayDataOpened(subscriptionID: 1, opened: DataOpened(service: "host", version: 1, dialect: "macos", groups: ["cpu"]), epoch: "e1")),
            .dataPause(GatewayDataControl(subscriptionID: 1)),
            .dataResume(GatewayDataControl(subscriptionID: 1)),
            .dataClose(GatewayDataControl(subscriptionID: 1)),
            .dataPayload(GatewayDataPayload(subscriptionID: 1, kind: .snapshot, seq: 7, json: Data("{\"n\":1}".utf8))),
            .dataPayload(GatewayDataPayload(subscriptionID: .max, kind: .events, seq: 9, droppedHere: 12, json: Data("{\"records\":[]}".utf8))),
            .dataInterrupted(GatewayDataInterrupted(subscriptionID: 1, error: .transport(domain: "BelfryDataConnection", code: 1013, message: "restarting"), attempt: 2, retrying: true)),
            .dataInterrupted(GatewayDataInterrupted(subscriptionID: 1, error: .belfry(.http(status: 503, message: "")), attempt: 1, retrying: false)),
        ] + reasons.enumerated().map { .dataEnded(GatewayDataEnded(subscriptionID: UInt64($0.offset), reason: $0.element)) }
    }

    @Test func everyDataMessageRoundTrips() throws {
        var decoder = GatewayFrameDecoder()
        let frames = try decoder.append(Self.messages.reduce(Data()) { $0 + $1.encoded() })
        #expect(try frames.map { try GatewayMessage(frame: $0) } == Self.messages)
        let types = Set(Self.messages.map(\.type))
        #expect(types == [.dataOpen, .dataOpened, .dataPause, .dataResume, .dataClose, .dataPayload, .dataInterrupted, .dataEnded])
    }

    @Test func dataPayloadIsBinaryAndKeepsTheJSONUntouched() throws {
        let json = Data("{ \"b\" : 2,\"a\":1 }".utf8)
        let payload = GatewayDataPayload(subscriptionID: 0x0102030405060708, kind: .events, seq: 3, droppedHere: 4, json: json)
        let frame = try GatewayMessage.dataPayload(payload).frame()
        #expect(frame.payload.count == GatewayDataPayload.headerLength + json.count)
        #expect(Array(frame.payload.prefix(9)) == [1, 2, 3, 4, 5, 6, 7, 8, 2])
        #expect(frame.payload.suffix(json.count) == json)
        #expect(try GatewayMessage(frame: frame) == .dataPayload(payload))
    }

    @Test func shortDataPayloadIsMalformed() {
        let header = GatewayDataPayload(subscriptionID: 1, kind: .snapshot, seq: 1, json: Data("x".utf8)).encoded().prefix(GatewayDataPayload.headerLength)
        #expect(throws: GatewayFrameError.malformed(.dataPayload)) {
            try GatewayMessage(frame: GatewayFrame(type: .dataPayload, payload: Data(header)))
        }
        #expect(throws: GatewayFrameError.malformed(.dataPayload)) {
            try GatewayMessage(frame: GatewayFrame(type: .dataPayload, payload: Data([0, 1, 2])))
        }
        var badKind = GatewayDataPayload(subscriptionID: 1, kind: .snapshot, seq: 1, json: Data("{}".utf8)).encoded()
        badKind[8] = 9
        #expect(throws: GatewayFrameError.malformed(.dataPayload)) {
            try GatewayMessage(frame: GatewayFrame(type: .dataPayload, payload: badKind))
        }
    }

    @Test func dataRequestCallAndReplyRoundTrip() throws {
        let messages: [GatewayMessage] = [
            .request(GatewayRequest(id: 5, call: .dataRequest(subscriptionID: 3, DataRequest(name: "diff", params: .object(["path": .string("a")]))))),
            .response(GatewayResponse(id: 5, result: .success(.dataResponse(.array([.int(1), .bool(true), .null]))))),
            .response(GatewayResponse(id: 6, result: .failure(.dataSubscriptionNotLive))),
        ]
        var decoder = GatewayFrameDecoder()
        let frames = try decoder.append(messages.reduce(Data()) { $0 + $1.encoded() })
        #expect(try frames.map { try GatewayMessage(frame: $0) } == messages)
        #expect(GatewayCall.dataRequest(subscriptionID: 3, DataRequest(name: "diff")).kind == "dataRequest")
        #expect(GatewayCall.dataRequest(subscriptionID: 3, DataRequest(name: "diff")).target == nil)
    }

    @Test func dataRequestFailedKeepsTheServersCode() throws {
        let message = GatewayMessage.response(GatewayResponse(id: 1, result: .failure(.dataRequestFailed(DataError(code: .other("tooBig"), message: "m")))))
        let decoded = try GatewayMessage(frame: try message.frame())
        guard case .response(let response) = decoded, case .failure(.dataRequestFailed(let error)) = response.result else {
            Issue.record("expected dataRequestFailed")
            return
        }
        #expect(error.code.rawValue == "tooBig")
        #expect(error.message == "m")
    }
}
