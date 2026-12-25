// GatewayStreamCodingTests.swift

import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

nonisolated struct GatewayStreamCodingTests {
    private func roundTrip(_ message: GatewayMessage) throws -> GatewayMessage {
        var decoder = GatewayFrameDecoder()
        let frames = try decoder.append(message.encoded())
        #expect(frames.count == 1)
        return try GatewayMessage(frame: try #require(frames.first))
    }

    @Test(arguments: [true, false])
    func silenceRoundTrips(silent: Bool) throws {
        let message = GatewayMessage.streamSilence(GatewayStreamSilence(streamID: 9, silent: silent))
        #expect(message.type.rawValue == 22)
        #expect(try roundTrip(message) == message)
    }

    /// From an app built before it, to which the gateway must not send the message.
    @Test func aHelloWithoutTheFlagHearsNoSilence() throws {
        let older = try JSONDecoder().decode(GatewayHello.self, from: Data(#"{"protocolVersion":12,"clientKind":"app","providesTokens":true}"#.utf8))
        #expect(!older.hearsSilence)
        let newer = GatewayHello(protocolVersion: 12, clientKind: "app", providesTokens: true, hearsSilence: true)
        #expect(try JSONDecoder().decode(GatewayHello.self, from: JSONEncoder().encode(newer)) == newer)
    }

    @Test func streamMessagesRoundTrip() throws {
        let target = GatewayServerTarget(pin: "aa11", address: GatewayServerAddress(kind: .manual, host: "localhost", port: 7443))
        let terminal = TerminalInfo(id: "t1", title: "zsh", createdAt: Date(timeIntervalSince1970: 1_800_000_000), columns: 80, rows: 24, controller: "Mac")
        let messages: [GatewayMessage] = [
            .streamOpen(GatewayStreamOpen(streamID: 9, target: target, terminalID: "t1", role: .observer)),
            .streamClose(GatewayStreamClose(streamID: 9)),
            .streamEnded(GatewayStreamEnded(streamID: 9, reason: .finished)),
            .streamEnded(GatewayStreamEnded(streamID: 9, reason: .refused("not permitted"))),
            .streamEnded(GatewayStreamEnded(streamID: 9, reason: .gone)),
            .streamEnded(GatewayStreamEnded(streamID: 9, reason: .controlled)),
            .streamEnded(GatewayStreamEnded(streamID: 9, reason: .failed(.notPaired(pin: "aa11")), terminal: terminal)),
        ]
        for message in messages {
            #expect(try roundTrip(message) == message)
        }
    }

    @Test func streamOpenRoundTripsIfUncontrolled() throws {
        let open = GatewayStreamOpen(streamID: 3, target: GatewayServerTarget(pin: "aa11"), terminalID: "t1", role: .controller, ifUncontrolled: true)
        let decoded = try JSONDecoder().decode(GatewayStreamOpen.self, from: JSONEncoder().encode(open))
        #expect(decoded == open)
        #expect(decoded.ifUncontrolled)
        #expect(try roundTrip(.streamOpen(open)) == .streamOpen(open))
    }

    @Test func streamOpenRoundTripsSince() throws {
        let open = GatewayStreamOpen(streamID: 3, target: GatewayServerTarget(pin: "aa11"), terminalID: "t1", role: .controller, since: 1234)
        #expect(try roundTrip(.streamOpen(open)) == .streamOpen(open))
        var object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(open)) as? [String: Any])
        #expect(object.removeValue(forKey: "since") != nil)
        let older = try JSONDecoder().decode(GatewayStreamOpen.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(older.since == nil)
    }

    @Test func resumeDefaultsToFalseFromAnOlderApp() throws {
        let open = GatewayStreamOpen(streamID: 3, target: GatewayServerTarget(pin: "aa11"), terminalID: "t1", role: .controller, since: 1234, resume: true)
        #expect(try roundTrip(.streamOpen(open)) == .streamOpen(open))
        var object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(open)) as? [String: Any])
        #expect(object.removeValue(forKey: "resume") != nil)
        let older = try JSONDecoder().decode(GatewayStreamOpen.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(older.since == 1234)
        #expect(!older.resume)
    }

    @Test func streamOpenAcceptsRoundTrips() throws {
        let open = GatewayStreamOpen(streamID: 3, target: GatewayServerTarget(pin: "aa11"), terminalID: "t1", role: .controller, accepts: ["open/1"], app: "Batty/1.7.0")
        #expect(try roundTrip(.streamOpen(open)) == .streamOpen(open))
    }

    @Test func streamOpenWithoutAcceptsDecodesAsEmpty() throws {
        let open = GatewayStreamOpen(streamID: 3, target: GatewayServerTarget(pin: "aa11"), terminalID: "t1", role: .controller, accepts: ["open/1"], app: "Batty/1.7.0")
        var object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(open)) as? [String: Any])
        #expect(object.removeValue(forKey: "accepts") != nil)
        #expect(object.removeValue(forKey: "app") != nil)
        let older = try JSONDecoder().decode(GatewayStreamOpen.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(older.accepts.isEmpty)
        #expect(older.app == nil)
    }

    @Test func streamOpenWithoutIfUncontrolledDecodesAsFalse() throws {
        let open = GatewayStreamOpen(streamID: 3, target: GatewayServerTarget(pin: "aa11"), terminalID: "t1", role: .controller, ifUncontrolled: true)
        var object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(open)) as? [String: Any])
        #expect(object.removeValue(forKey: "ifUncontrolled") != nil)
        let decoded = try JSONDecoder().decode(GatewayStreamOpen.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(decoded.ifUncontrolled == false)
        #expect(decoded.terminalID == "t1")
        #expect(decoded.role == .controller)
    }

    @Test func streamDataCarriesBinaryFrames() throws {
        let frame = StreamFrame.output(Data([0, 1, 2, 0xFF])).encoded()
        let message = GatewayMessage.streamData(streamID: 0x0102_0304_0506_0708, frame: frame)
        let encoded = try message.frame()
        #expect(encoded.type == .streamData)
        #expect(encoded.payload.prefix(8) == Data([1, 2, 3, 4, 5, 6, 7, 8]))
        #expect(encoded.payload.dropFirst(8) == frame)
        #expect(try roundTrip(message) == message)
    }

    @Test func shortStreamDataIsMalformed() {
        #expect(throws: GatewayFrameError.malformed(.streamData)) {
            _ = try GatewayMessage(frame: GatewayFrame(type: .streamData, payload: Data(repeating: 0, count: 8)))
        }
    }
}
