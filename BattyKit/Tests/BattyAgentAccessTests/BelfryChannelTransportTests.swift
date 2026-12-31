// BelfryChannelTransportTests.swift

import BattyChannelCore
import BattyCLICore
import Darwin
import Foundation
import os
import Testing
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
@testable import batty

/// A connection to Belfry that takes every byte and then gives the scripted replies.
nonisolated final class ScriptedConnection: BelfryConnection {
    enum Event: Equatable {
        case send(Data, until: ContinuousClock.Instant)
        case receive(until: ContinuousClock.Instant)
        case close
    }

    private(set) var events: [Event] = []
    private var replies: [BelfryReceived]
    private let accepts: Int

    init(_ replies: [BelfryReceived], accepts: Int = .max) {
        self.replies = replies
        self.accepts = accepts
    }

    var sent: [Data] {
        events.compactMap { if case .send(let data, _) = $0 { data } else { nil } }
    }

    func send(_ data: Data, until deadline: ContinuousClock.Instant) -> Int {
        events.append(.send(data, until: deadline))
        return min(accepts, data.count)
    }

    func receive(until deadline: ContinuousClock.Instant) -> BelfryReceived {
        events.append(.receive(until: deadline))
        guard !replies.isEmpty else {
            Issue.record("read past the script")
            return .failed
        }
        return replies.removeFirst()
    }

    func close() { events.append(.close) }
}

struct BelfryChannelTransportTests {
    private nonisolated static let secret = "s3cr3t-status"
    private nonisolated static let start = ContinuousClock.now
    private nonisolated static let context = BelfryTerminalContext(terminalID: "t-0996abcd", host: "cameron")

    private struct Run {
        let outcome: RemoteChannelOutcome
        let connection: ScriptedConnection
        let opened: Int
    }

    private func send(
        _ replies: [BelfryReceived], body: Data = Data("{}".utf8), context: BelfryTerminalContext = context,
        limit: Duration = .seconds(10), total: Duration = .seconds(25), accepts: Int = .max
    ) -> Run {
        let connection = ScriptedConnection(replies, accepts: accepts)
        // Both sides stay on this thread.
        nonisolated(unsafe) let shared = connection
        let opened = OSAllocatedUnfairLock(initialState: 0)
        let transport = BelfryChannelTransport(
            secret: Self.secret,
            connect: {
                opened.withLock { $0 += 1 }
                return .success(shared)
            },
            now: { Self.start })
        let outcome = transport.send(body, for: context, limit: limit, total: total)
        return Run(outcome: outcome, connection: connection, opened: opened.withLock { $0 })
    }

    private nonisolated static func reply(_ status: Int = 200, _ body: String, headers: [String] = [], length: Bool = true) -> Data {
        let lines = ["HTTP/1.1 \(status) Reason", "Content-Type: application/json"] + headers
            + (length ? ["Content-Length: \(body.utf8.count)"] : [])
        return Data((lines.joined(separator: "\r\n") + "\r\n\r\n" + body).utf8)
    }

    /// The reply to a request that reached a client: no length, and the connection ends it.
    private nonisolated static func answered(_ body: String) -> [BelfryReceived] {
        [.bytes(reply(200, "", headers: ["Connection: close"], length: false)), .bytes(Data(body.utf8)), .end]
    }

    private nonisolated static let done = #"{"answer":"done","body":"{\"v\":1}","kind":"batty/1","received":true}"#
    private nonisolated static let doneOutcome = RemoteChannelOutcome.answer(Data(#"{"v":1}"#.utf8))

    private nonisolated static func parts(_ request: Data) throws -> (head: [String], body: Data) {
        let split = try #require(request.range(of: Data("\r\n\r\n".utf8)))
        return (String(decoding: request[..<split.lowerBound], as: UTF8.self).components(separatedBy: "\r\n"), Data(request[split.upperBound...]))
    }

    // MARK: - The request

    @Test func sendsOneRequestWithTheSecretInItsHeader() throws {
        let run = send(Self.answered(Self.done), context: BelfryTerminalContext(terminalID: "t/1 é\r\n", host: nil))
        #expect(run.outcome == Self.doneOutcome)
        #expect(run.opened == 1)
        #expect(run.connection.sent.count == 1)
        let (head, body) = try Self.parts(try #require(run.connection.sent.first))
        #expect(head == [
            "POST /v1/local/terminals/t%2F1%20%C3%A9%0D%0A/request HTTP/1.1", "Host: localhost", "Belfry-Client: batty",
            "Belfry-Secret: \(Self.secret)", "Content-Type: application/json", "Content-Length: \(body.count)", "Connection: close",
        ])
        #expect(!String(decoding: body, as: UTF8.self).contains(Self.secret))
    }

    @Test(arguments: [(Duration.seconds(10), 10), (.milliseconds(2500), 3), (.zero, 1), (.seconds(500), 120)])
    func theBodyIsTheOriginalUTF8AsAString(limit: Duration, wait: Int) throws {
        let original = "{\"title\":\"é\\n\u{1F44D} \\u0000 a/b\"}\u{7F}"
        let run = send(Self.answered(Self.done), body: Data(original.utf8), limit: limit)
        let body = try Self.parts(try #require(run.connection.sent.first)).body
        #expect(try JSONDecoder().decode(ChannelJSON.self, from: body)
            == .object(["kind": .string("batty/1"), "body": .string(original), "wait": .int(wait)]))
    }

    @Test func statusSecretFirstThenControl() {
        let (status, control) = ("BELFRY_STATUS_SECRET", "BELFRY_CONTROL_SECRET")
        #expect(BelfryTerminalContext.channelSecret(in: [status: "a", control: "b"]) == "a")
        #expect(BelfryTerminalContext.channelSecret(in: [control: "b"]) == "b")
        #expect(BelfryTerminalContext.channelSecret(in: [status: "", control: "b"]) == "b")
        #expect(BelfryTerminalContext.channelSecret(in: [status: "a\r\nBelfry-Client: x"]) == nil)
        #expect(BelfryTerminalContext.channelSecret(in: [:]) == nil)
    }

    @Test func withoutASocketOrASecretThereIsNoChannel() {
        let (socket, secret) = (["BELFRY_SOCKET": "/nowhere/s"], ["BELFRY_STATUS_SECRET": "a"])
        #expect(BelfryChannelTransport.make(environment: socket.merging(secret) { $1 }) != nil)
        #expect(BelfryChannelTransport.make(environment: socket) == nil)
        #expect(BelfryChannelTransport.make(environment: secret) == nil)
        #expect(BelfryChannelTransport.make(environment: secret.merging(["BELFRY_SOCKET": ""]) { $1 }) == nil)
        #expect(RemoteChannel.live(environment: socket.merging(secret) { $1 }) is BelfryChannelTransport)
        #expect(RemoteChannel.live(environment: socket) == nil)
    }

    // MARK: - Outcomes

    @Test(arguments: [
        (done, doneOutcome),
        (#"{"answer":"noClient","kind":"batty/1","received":false}"#, .noClient),
        (#"{"answer":"unsupported","app":"Batty/1.6.5","kind":"batty/1","received":false,"newer":{"x":1}}"#, .clientLacksChannel(app: "Batty/1.6.5")),
        (#"{"answer":"unsupported","kind":"batty/1","received":false}"#, .clientLacksChannel(app: nil)),
        (#"{"answer":"noAnswer","kind":"batty/1","received":false}"#, .noAnswer),
        (#"{"answer":"pending","kind":"batty/1","reason":"timedOut","received":true}"#, .pending),
        (#"{"answer":"pending","kind":"batty/1","reason":"detached","received":true}"#, .pending),
        (#"{"answer":"declined","kind":"batty/1","received":false}"#, .declined),
        (#"{"answer":"declined","kind":"batty/1","received":true}"#, .declined),
        (#"{"answer":"postponed","kind":"batty/1","received":true}"#, .unknown),
        (#"{"answer":"noAnswer","kind":"batty/1"}"#, .unknown),
        ("", .unknown), ("[]", .unknown),
    ] as [(String, RemoteChannelOutcome)])
    func eachAnswerHasItsOutcome(body: String, outcome: RemoteChannelOutcome) {
        #expect(send(Self.answered(body)).outcome == outcome)
        #expect(send([.bytes(Self.reply(200, body))]).outcome == outcome)
    }

    @Test(arguments: [
        (409, "not_in_terminal", .notPermitted), (409, "not_permitted", .refused(.wrongSecret)),
        (409, "conflict", .refused(.terminalEnded)), (404, "not_found", .refused(.unknownTerminal)),
        (400, "invalid_request", .refused(.invalidRequest)), (413, "too_large", .refused(.tooLarge)),
        (409, "newer", .unknown), (404, "newer", .unknown), (400, "newer", .unknown), (429, "limit_reached", .unknown),
    ] as [(Int, String, RemoteChannelOutcome)])
    func eachRefusalHasItsOutcome(status: Int, code: String, outcome: RemoteChannelOutcome) {
        #expect(send([.bytes(Self.reply(status, #"{"code":"\#(code)","error":"why"}"#))]).outcome == outcome)
    }

    @Test func eachLimitHasItsOutcome() {
        for (reason, retry, outcome) in [
            ("pending", ["Retry-After: 7"], .limited(anotherIsPending: true, retryAfterSeconds: 7)),
            ("rate", ["retry-after: 42"], .limited(anotherIsPending: false, retryAfterSeconds: 42)),
            ("rate", [], .limited(anotherIsPending: false, retryAfterSeconds: nil)),
            ("rate", ["Retry-After: -3"], .limited(anotherIsPending: false, retryAfterSeconds: nil)),
            ("newer", ["Retry-After: 7"], .unknown),
        ] as [(String, [String], RemoteChannelOutcome)] {
            let body = #"{"code":"rate_limited","error":"why","reason":"\#(reason)"}"#
            #expect(send([.bytes(Self.reply(429, body, headers: retry))]).outcome == outcome)
        }
    }

    @Test func aMissingRouteIsNotAnUnknownTerminal() {
        #expect(send([.bytes(Self.reply(404, ""))]).outcome == .hostLacksChannel)
        #expect(send([.bytes(Self.reply(404, #"{"error":"not found"}"#))]).outcome == .hostLacksChannel)
        #expect(send([.bytes(Self.reply(404, #"{"code":"not_found","error":"no terminal"}"#))]).outcome == .refused(.unknownTerminal))
        // Cut off before its code could be read.
        #expect(send([.bytes(Self.reply(404, #"{"code":"not_f"#, length: false)), .end]).outcome == .unknown)
    }

    @Test(arguments: [201, 204, 301, 401, 403, 500, 502, 503])
    func aServerErrorIsUnknown(status: Int) {
        for body in ["", #"{"code":"internal","error":"why"}"#, #"{"answer":"noClient","kind":"batty/1","received":false}"#] {
            #expect(send([.bytes(Self.reply(status, body))]).outcome == .unknown)
        }
    }

    @Test(arguments: [("done", false), ("pending", false), ("noAnswer", true), ("noClient", true), ("unsupported", true)])
    func contradictingFieldsAreUnknown(answer: String, received: Bool) {
        #expect(send(Self.answered(#"{"answer":"\#(answer)","body":"{}","kind":"batty/1","received":\#(received)}"#)).outcome == .unknown)
    }

    @Test func anAnswerToAnotherKindIsUnknown() {
        #expect(send(Self.answered(#"{"answer":"noClient","kind":"open/1","received":false}"#)).outcome == .unknown)
    }

    // MARK: - Reading

    /// The script ends with the last byte: another read records an issue.
    @Test func aReplyWithALengthEndsBeforeTheStream() {
        let run = send([.bytes(Self.reply(200, Self.done))])
        #expect(run.outcome == Self.doneOutcome)
    }

    @Test func aReplyWithoutALengthEndsWithTheStream() {
        let run = send(Self.answered(Self.done))
        #expect(run.outcome == Self.doneOutcome)
        #expect(run.connection.events.count == 5)
    }

    @Test func anAnswerInPiecesIsPutTogether() {
        for (reply, end) in [(Self.reply(200, Self.done), []), (Self.reply(200, Self.done, length: false), [BelfryReceived.end])] {
            #expect(send(reply.map { .bytes(Data([$0])) } + end).outcome == Self.doneOutcome)
        }
    }

    @Test func halfAnAnswerIsUnknown() {
        for length in [true, false] {
            let whole = Self.reply(200, Self.done, length: length)
            for count in 0..<whole.count {
                #expect(send([.bytes(whole.prefix(count)), .end]).outcome == .unknown, "\(count)")
            }
        }
    }

    @Test(arguments: [
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n", "HTTP/1.1 200 OK\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\n{}",
        "HTTP/1.1 200 OK\r\nContent-Length: -1\r\n\r\n", "HTTP/1.1 200 OK\r\nContent-Length: 999999999\r\n\r\n",
        "HTTP/1.1 200 OK\r\nno colon\r\n\r\n", "HTTP/2 200\r\n\r\n", "HTTP/1.1 100 Continue\r\n\r\n", "HTTP/1.1 +20 OK\r\n\r\n", "nonsense\r\n\r\n",
    ])
    func aMalformedReplyIsUnknown(text: String) {
        #expect(BelfryHTTPReply.read(Data(text.utf8), ended: false) == .unreadable)
        #expect(send([.bytes(Data(text.utf8))]).outcome == .unknown)
    }

    @Test func aReplyThatIsTooLargeIsUnknown() {
        let start = Self.reply(200, "", length: false)
        let run = send([.bytes(start), .bytes(Data(repeating: 0x20, count: BelfryHTTPReply.maxBytes))])
        #expect(run.outcome == .unknown)
    }

    @Test func theLongestAnswerFits() {
        let body = String(repeating: #"\u0001"#, count: ChannelLimits.maxBytes)
        let run = send(Self.answered(#"{"answer":"done","body":"\#(body)","kind":"batty/1","received":true}"#))
        #expect(run.outcome == .answer(Data(repeating: 1, count: ChannelLimits.maxBytes)))
    }

    // MARK: - The connection

    @Test func aConnectionLostAfterSendingIsUnknown() {
        #expect(send([.end]).outcome == .unknown)
        #expect(send([.failed]).outcome == .unknown)
        #expect(send([.bytes(Self.reply(200, "", length: false)), .failed]).outcome == .unknown)
        // Part of the request is out.
        #expect(send([.failed], accepts: 10).outcome == .unknown)
        #expect(send([.bytes(Self.reply(413, ""))], accepts: 10).outcome == .refused(.tooLarge))
    }

    @Test func aConnectionThatNeverOpenedIsUnreachable() {
        let transport = BelfryChannelTransport(secret: Self.secret, connect: { .failure(.connect(ENOENT)) })
        #expect(transport.send(Data(), for: Self.context, limit: .seconds(10), total: .seconds(25)) == .unreachable)
        for refused in [BelfrySocketConnection.Failure.folder, .peer] {
            let transport = BelfryChannelTransport(secret: Self.secret, connect: { .failure(refused) })
            #expect(transport.send(Data(), for: Self.context, limit: .seconds(10), total: .seconds(25)) == .unsafeSocket)
        }
        let nothingWritten = send([], accepts: 0)
        #expect(nothingWritten.outcome == .unreachable)
        #expect(nothingWritten.connection.events.last == .close)
    }

    @Test func theDeadlineIsUnknown() {
        let deadline = Self.start + .seconds(4)
        let run = send([.bytes(Self.reply(200, "", length: false)), .timedOut], total: .seconds(4))
        #expect(run.outcome == .unknown)
        #expect(run.connection.events.dropFirst() == [.receive(until: deadline), .receive(until: deadline), .close])
        #expect(run.connection.events.first == run.connection.sent.first.map { .send($0, until: deadline) })
    }

    @Test func theConnectionStaysOpenUntilTheOutcome() {
        for replies in [Self.answered(Self.done), [.bytes(Self.reply(404, ""))], [.timedOut], [.failed]] {
            let run = send(replies)
            #expect(run.connection.events.filter { $0 == .close }.count == 1)
            #expect(run.connection.events.last == .close)
            #expect(run.connection.events.count == replies.count + 2)
        }
    }

    // MARK: - The secret

    /// Also with a Belfry that repeats it: its own words are never passed on.
    @Test func theSecretIsInNoText() throws {
        let error = #""error":"BELFRY-SAYS \#(Self.secret)""#
        let replies = [
            Self.reply(400, "{\(error)}"), Self.reply(404, "{\(error)}"), Self.reply(404, #"{"code":"not_found",\#(error)}"#),
            Self.reply(409, #"{"code":"conflict",\#(error)}"#), Self.reply(409, #"{"code":"not_permitted",\#(error)}"#),
            Self.reply(409, #"{"code":"not_in_terminal",\#(error)}"#), Self.reply(413, "{\(error)}"),
            Self.reply(429, #"{"code":"rate_limited","reason":"rate",\#(error)}"#), Self.reply(500, "{\(error)}"),
            Self.reply(200, "{\(error)}"),
        ]
        for reply in replies {
            nonisolated(unsafe) let connection = ScriptedConnection([.bytes(reply)])
            let transport = BelfryChannelTransport(secret: Self.secret, connect: { .success(connection) }, now: { Self.start })
            let run = try ChannelDispatch(["list", "--json"], channel: transport)
            #expect(run.exitCode != 0 && !run.reports.isEmpty && !run.output.isEmpty)
            for text in run.reports + run.output + ["\(transport)", String(reflecting: transport)] {
                #expect(!text.contains(Self.secret) && !text.contains("BELFRY-SAYS"), "\(text)")
            }
        }
    }
}
