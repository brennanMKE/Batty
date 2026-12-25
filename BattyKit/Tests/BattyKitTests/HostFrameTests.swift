// HostFrameTests.swift

import Foundation
import HostProtocol
import Testing

nonisolated struct HostFrameTests {
    static let id = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!

    static let info = HostSessionInfo(
        id: id, pid: 42, title: "zsh", cwd: "/tmp", cols: 80, rows: 24,
        createdAt: Date(timeIntervalSince1970: 1_700_000_000),
        state: .exited(status: 129), clientMetadata: Data([1, 2, 3]), bufferedBytes: 10, attached: true
    )

    static let everyMessage: [HostMessage] = [
        .hello(HostHello(protocolVersion: 1, clientKind: "app")),
        .helloAck(HostHelloAck(protocolVersion: 1, helperVersion: "x", helperPID: 7)),
        .listSessions,
        .sessions([info]),
        .create(HostCreate(sessionID: id, spec: SpawnSpec(path: "/bin/zsh", argv: ["-zsh"], env: ["A": "b"], cwd: "/", cols: 80, rows: 24), xpixel: 1, ypixel: 2, clientMetadata: Data([9]))),
        .created(sessionID: id, pid: 99),
        .created(sessionID: id, pid: 99, inputReceived: 5),
        .attach(sessionID: id),
        .attach(sessionID: id, inputStream: HostInputStream(id: id, isNew: true)),
        .attached(info),
        .detach(sessionID: id),
        .input(sessionID: id, Data("ls\r".utf8)),
        .output(sessionID: id, Data([0, 0x1B, 0xFF])),
        .snapshot(sessionID: id, Data()),
        .resize(HostResize(sessionID: id, cols: 100, rows: 30, xpixel: 800, ypixel: 600)),
        .setMetadata(sessionID: id, Data([4])),
        .setMetadata(sessionID: id, nil),
        .exited(HostExited(sessionID: id, status: 1, runtimeMilliseconds: 1234)),
        .kill(sessionID: id, signal: 2),
        .close(sessionID: id),
        .forget(sessionID: id),
        .heartbeat,
        .shutdown,
        .error(HostErrorReply(code: .protocolMismatch, message: "v2", sessionID: nil)),
        .restoreComplete(claimed: [id]),
    ]

    /// An older helper's info, and what a newer one adds to it.
    @Test func infoReadsWithoutMissedAlertsAndWithUnknownKeys() throws {
        var info = Self.info
        info.missedAlerts = MissedAlerts(bellAt: Date(timeIntervalSince1970: 5), notification: .init(title: "t", body: "b", at: Date(timeIntervalSince1970: 6)))
        let encoded = try JSONEncoder().encode(info)
        #expect(try JSONDecoder().decode(HostSessionInfo.self, from: encoded) == info)
        var object = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(object.removeValue(forKey: "missedAlerts") != nil)
        object["somethingNew"] = 1
        #expect(try JSONDecoder().decode(HostSessionInfo.self, from: JSONSerialization.data(withJSONObject: object)) == Self.info)
    }

    @Test func roundTripsEveryMessageType() throws {
        let covered = Set(Self.everyMessage.map(\.type))
        #expect(covered == Set(HostMessageType.allCases))
        for message in Self.everyMessage {
            var decoder = HostFrameDecoder()
            let frames = try decoder.append(message.encoded())
            #expect(frames.count == 1)
            #expect(try HostMessage(frame: frames[0]) == message)
        }
    }

    @Test func decodesFrameSplitAtEveryByteBoundary() throws {
        let message = HostMessage.create(HostCreate(sessionID: Self.id, spec: SpawnSpec(path: "/bin/sh", argv: ["sh"], env: [:], cwd: "/", cols: 1, rows: 1)))
        let bytes = message.encoded()
        for split in 0...bytes.count {
            var decoder = HostFrameDecoder()
            let first = try decoder.append(bytes.prefix(split))
            let second = try decoder.append(bytes.dropFirst(split))
            let frames = first + second
            #expect(frames.count == 1, "split \(split)")
            #expect(try HostMessage(frame: frames[0]) == message)
            #expect(decoder.bufferedByteCount == 0)
        }
    }

    @Test func decodesSeveralFramesInOneChunk() throws {
        var bytes = Data()
        for message in Self.everyMessage { bytes.append(message.encoded()) }
        var decoder = HostFrameDecoder()
        let frames = try decoder.append(bytes)
        #expect(try frames.map(HostMessage.init(frame:)) == Self.everyMessage)
    }

    @Test func rejectsOversizeLength() {
        var decoder = HostFrameDecoder()
        let length = HostFrame.maxFrameLength + 1
        var bytes = Data()
        withUnsafeBytes(of: length.bigEndian) { bytes.append(contentsOf: $0) }
        bytes.append(HostMessageType.output.rawValue)
        #expect(throws: HostFrameError.oversize(length)) {
            _ = try decoder.append(bytes)
        }
    }

    @Test func rejectsUnknownType() {
        var decoder = HostFrameDecoder()
        #expect(throws: HostFrameError.unknownType(200)) {
            _ = try decoder.append(Data([0, 0, 0, 1, 200]))
        }
    }

    @Test func messagesWithoutTheInputFieldsDecode() throws {
        let id = Self.id.uuidString
        #expect(try HostMessage(frame: HostFrame(type: .attach, payload: Data(#"{"sessionID":"\#(id)"}"#.utf8))) == .attach(sessionID: Self.id))
        #expect(try HostMessage(frame: HostFrame(type: .created, payload: Data(#"{"pid":9,"sessionID":"\#(id)"}"#.utf8))) == .created(sessionID: Self.id, pid: 9))
    }

    /// What a peer from before the fields reads.
    @Test func anOlderPeerIgnoresTheInputFields() throws {
        struct OlderAttach: Decodable { var sessionID: UUID }
        struct OlderCreated: Decodable { var sessionID: UUID; var pid: Int32 }
        let attach = HostMessage.attach(sessionID: Self.id, inputStream: HostInputStream(id: UUID(), isNew: false)).frame()
        #expect(try JSONDecoder().decode(OlderAttach.self, from: attach.payload).sessionID == Self.id)
        let created = HostMessage.created(sessionID: Self.id, pid: 9, inputReceived: 5).frame()
        #expect(try JSONDecoder().decode(OlderCreated.self, from: created.payload).pid == 9)
        // Without a count the frame is what it was.
        #expect(HostMessage.created(sessionID: Self.id, pid: 9).frame().payload == Data(#"{"pid":9,"sessionID":"\#(Self.id.uuidString)"}"#.utf8))
    }

    @Test func dataFrameCarriesSessionIDAndRawBytes() {
        let frame = HostMessage.output(sessionID: Self.id, Data([0xDE, 0xAD])).frame()
        #expect(frame.payload.count == 18)
        #expect(frame.payload.prefix(16) == withUnsafeBytes(of: Self.id.uuid) { Data($0) })
        #expect(frame.payload.suffix(2) == Data([0xDE, 0xAD]))
        let encoded = frame.encoded()
        #expect(encoded.prefix(4) == Data([0, 0, 0, 19]))
        #expect(encoded[4] == HostMessageType.output.rawValue)
    }

    @Test func controlFrameIsJSON() throws {
        let frame = HostMessage.close(sessionID: Self.id).frame()
        let object = try JSONSerialization.jsonObject(with: frame.payload) as? [String: Any]
        #expect(object?["sessionID"] as? String == Self.id.uuidString)
    }
}

nonisolated struct HeartbeatMonitorTests {
    private let start = Duration.seconds(1000)

    @Test func dueEveryInterval() {
        var monitor = HeartbeatMonitor(interval: .seconds(5), missLimit: 3)
        #expect(monitor.due(at: start))
        monitor.sent(at: start)
        #expect(!monitor.due(at: start + .milliseconds(4900)))
        #expect(monitor.due(at: start + .seconds(5)))
    }

    @Test func nothingSentIsNeverDead() {
        let monitor = HeartbeatMonitor(interval: .seconds(5), missLimit: 3)
        #expect(!monitor.isDead(at: start + .seconds(86_400)))
        #expect(monitor.silence(at: start + .seconds(86_400)) == .zero)
    }

    @Test func deadAfterThreeMissedBeats() {
        var monitor = HeartbeatMonitor(interval: .seconds(5), missLimit: 3)
        for beat in 0..<3 { monitor.sent(at: start + .seconds(5 * beat)) }
        #expect(!monitor.isDead(at: start + .milliseconds(14_900)))
        #expect(monitor.isDead(at: start + .seconds(15)))
    }

    @Test func timeAloneIsNotAMiss() {
        var monitor = HeartbeatMonitor(interval: .seconds(5), missLimit: 3)
        for beat in 0..<2 { monitor.sent(at: start + .seconds(5 * beat)) }
        #expect(!monitor.isDead(at: start + .seconds(3600)))
    }

    @Test func laterBeatsDoNotRestartTheSilence() {
        var monitor = HeartbeatMonitor(interval: .seconds(5), missLimit: 3)
        for beat in 0..<3 { monitor.sent(at: start + .seconds(5 * beat)) }
        #expect(monitor.silence(at: start + .seconds(15)) == .seconds(15))
    }

    @Test func anyAnswerClearsTheMiss() {
        var monitor = HeartbeatMonitor(interval: .seconds(5), missLimit: 3)
        for beat in 0..<3 { monitor.sent(at: start + .seconds(5 * beat)) }
        monitor.received()
        #expect(!monitor.isDead(at: start + .seconds(15)))
        #expect(monitor.silence(at: start + .seconds(15)) == .zero)
        for beat in 3..<6 { monitor.sent(at: start + .seconds(5 * beat)) }
        #expect(!monitor.isDead(at: start + .milliseconds(29_900)))
        #expect(monitor.isDead(at: start + .seconds(30)))
    }
}
