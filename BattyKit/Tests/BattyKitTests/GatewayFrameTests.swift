// GatewayFrameTests.swift

import BattyGatewayCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

nonisolated struct GatewayFrameTests {
    static let messages: [GatewayMessage] = [
        .hello(GatewayHello(protocolVersion: 1, clientKind: "app")),
        .helloAck(GatewayHelloAck(protocolVersion: 1, gatewayVersion: "t", pid: 7, key: .ready(GatewayKeyInfo(protection: .secureEnclave, fallbackReason: nil, pin: "ab")))),
        .helloAck(GatewayHelloAck(protocolVersion: 1, gatewayVersion: "t", pid: 7, key: .failed(reason: "nope"))),
        .status(.ready(GatewayKeyInfo(protection: .software, fallbackReason: "no enclave", pin: "cd"))),
        .error(GatewayErrorReply(code: .protocolMismatch, message: "m")),
        .request(GatewayRequest(id: 3, call: .terminals(GatewayServerTarget(pin: "ef"), labels: ["batty.project": "p1"]))),
        .response(GatewayResponse(id: 3, result: .success(.done))),
        .response(GatewayResponse(id: 4, result: .failure(.belfry(.http(status: 409, message: "not permitted: x"))))),
        .dataOpen(GatewayDataOpen(subscriptionID: 2, target: GatewayServerTarget(pin: "ef"), open: DataOpen(service: "host", version: 1, topic: "state"))),
        .dataEnded(GatewayDataEnded(subscriptionID: 2, reason: .refused(DataError(code: .limit, message: "slow down")))),
        .discovery(.found(GatewayDiscoveredServer(
            id: "bonjour:gordon.local.", name: "gordon", host: "gordon.local", port: 7632, source: .bonjour(serviceName: "gordon", domain: "local."),
            txt: GatewayDiscoveredTXT(protocolMin: 1, protocolMax: 2, keyHashPrefix: "aa11", variant: "beta", compatible: true), matchedPins: ["aa11"]))),
        .discovery(.found(GatewayDiscoveredServer(
            id: "bonjour:junk.local.", name: "junk", host: "junk.local", port: 7622, source: .bonjour(serviceName: "junk", domain: "local."),
            txt: nil, matchedPins: []))),
        .discovery(.lost(id: "bonjour:gordon.local.")),
        .discovery(.failed(reason: "Bonjour error -65537")),
        .discovery(.localNetworkDenied),
        .streamSilence(GatewayStreamSilence(streamID: 9, silent: true)),
    ]

    @Test func roundTripsEveryMessage() throws {
        var decoder = GatewayFrameDecoder()
        let frames = try decoder.append(Self.messages.reduce(Data()) { $0 + $1.encoded() })
        #expect(try frames.map { try GatewayMessage(frame: $0) } == Self.messages)
    }

    @Test func decodesAcrossSplitReads() throws {
        var decoder = GatewayFrameDecoder()
        var frames: [GatewayFrame] = []
        for byte in Self.messages.reduce(Data(), { $0 + $1.encoded() }) {
            frames += try decoder.append(Data([byte]))
        }
        #expect(try frames.map { try GatewayMessage(frame: $0) } == Self.messages)
    }

    @Test func rejectsOversizeFrame() {
        var decoder = GatewayFrameDecoder()
        let length = GatewayFrame.maxFrameLength + 1
        var data = Data()
        withUnsafeBytes(of: length.bigEndian) { data.append(contentsOf: $0) }
        #expect(throws: GatewayFrameError.oversize(length)) { try decoder.append(data) }
    }

    @Test func acceptsAFrameOfSeveralMegabytes() throws {
        let frame = GatewayFrame(type: .response, payload: Data(repeating: 0x41, count: 5 * 1024 * 1024))
        var decoder = GatewayFrameDecoder()
        #expect(try decoder.append(frame.encoded()) == [frame])
    }

    @Test func tokenMessageTypesAreKnown() throws {
        #expect(GatewayMessageType(rawValue: 20) == .tokenRequest)
        #expect(GatewayMessageType(rawValue: 21) == .tokenResponse)
        let account = AccountRequirements(issuer: "https://id.example.test", audience: "a", recentSignInSeconds: 600)
        let messages: [GatewayMessage] = [
            .tokenRequest(GatewayTokenRequest(id: 1, account: account, serverName: "mini", need: .recentSignIn(maxAge: 60))),
            .tokenResponse(GatewayTokenResponse(id: 1, result: .signInRequired(recent: true))),
        ]
        var decoder = GatewayFrameDecoder()
        let frames = try decoder.append(messages.reduce(Data()) { $0 + $1.encoded() })
        #expect(frames.map(\.type) == [.tokenRequest, .tokenResponse])
        #expect(try frames.map { try GatewayMessage(frame: $0) } == messages)
    }

    @Test func protocolVersionIsTwelve() {
        #expect(GatewayProtocolVersion.current == 12)
    }

    @Test func rejectsUnknownType() {
        var decoder = GatewayFrameDecoder()
        #expect(throws: GatewayFrameError.unknownType(99)) { try decoder.append(Data([0, 0, 0, 1, 99])) }
    }
}

nonisolated struct GatewayLaunchArgumentsTests {
    @Test func noArgumentsServes() {
        #expect(GatewayLaunchArguments.parse(["BattyGateway"]) == .serve)
    }

    @Test func selfCheckFlag() {
        #expect(GatewayLaunchArguments.parse(["BattyGateway", "--self-check"]) == .selfCheck)
    }

    @Test func unknownArgumentsServe() {
        #expect(GatewayLaunchArguments.parse(["BattyGateway", "--bogus"]) == .serve)
    }
}
