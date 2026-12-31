// BelfryLocalClientTests.swift

import BelfryProtocol
import Foundation
import Testing
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
@testable import batty

struct BelfryLocalClientTests {
    private nonisolated static let secret = "s3cr3t-status"

    private func client(_ replies: [BelfryReceived]) -> (BelfryLocalSocket, ScriptedConnection) {
        let connection = ScriptedConnection(replies)
        // Both sides stay on this thread.
        nonisolated(unsafe) let shared = connection
        return (BelfryLocalSocket(secret: Self.secret, connect: { .success(shared) }), connection)
    }

    private nonisolated static func reply(_ status: Int = 200, _ body: String = "", headers: [String] = []) -> [BelfryReceived] {
        let head = (["HTTP/1.1 \(status) Reason", "Content-Length: \(body.utf8.count)"] + headers).joined(separator: "\r\n")
        return [.bytes(Data("\(head)\r\n\r\n\(body)".utf8))]
    }

    private static let create = BelfryCreate(
        id: "A-1", arguments: ["/opt/batty", "pane-gate", "--command=echo \"x\""], environment: [:], workingDirectory: "/srv", displayName: "echo \"x\"",
        labels: ["batty.pane": "command"])

    @Test func theCreateIsWhatBelfryReads() throws {
        let (client, connection) = client(Self.reply(201, "{}"))
        guard case .success = client.create(Self.create) else { throw CancellationError() }
        let parts = try #require(String(data: connection.sent[0], encoding: .utf8)).components(separatedBy: "\r\n\r\n")
        let head = parts[0].components(separatedBy: "\r\n")
        #expect(head == [
            "POST /v1/local/terminals HTTP/1.1", "Host: localhost", "Belfry-Client: belfry", "Belfry-Secret: \(Self.secret)",
            "Content-Type: application/json", "Content-Length: \(parts[1].utf8.count)", "Connection: close",
        ])
        #expect(!parts[1].contains(Self.secret))
        let read = try BelfryJSON.decoder().decode(LocalCreateRequest.self, from: Data(parts[1].utf8))
        #expect(read == LocalCreateRequest(
            arguments: Self.create.arguments, environment: [:], workingDirectory: "/srv", displayName: "echo \"x\"", id: "A-1",
            columns: 80, rows: 24, labels: ["batty.pane": "command"], exportSecrets: [.status], purpose: .interactive, asParent: true))
    }

    @Test func theOtherCallsAreAskedAsBelfryExpects() {
        let (client, connection) = client(Self.reply(204) + Self.reply(404, "{}") + Self.reply(200, #"{"capabilities":["local.createAsParent"]}"#)
            + Self.reply(200, #"{"controlled":true,"accepts":["batty/1"],"app":"Batty/1.6.10","more":1}"#))
        func isDone(_ result: Result<Void, BelfryCallFailure>) -> Bool { if case .success = result { true } else { false } }
        #expect(isDone(client.end("A-1")))
        #expect(isDone(client.end("a/b")), "one that isn't there has ended")
        #expect(client.capabilities() == .success(["local.createAsParent"]))
        #expect(client.controller(of: "t1") == .success(BelfryController(controlled: true, accepts: ["batty/1"], app: "Batty/1.6.10")))
        let lines = connection.sent.map { String(decoding: $0, as: UTF8.self).components(separatedBy: "\r\n")[0] }
        #expect(lines == [
            "DELETE /v1/terminals/A-1 HTTP/1.1", "DELETE /v1/terminals/a%2Fb HTTP/1.1", "GET /v1/info HTTP/1.1",
            "GET /v1/local/terminals/t1/controller HTTP/1.1",
        ])
    }

    @Test func aLongTerminalListIsRead() throws {
        let infos = (0..<600).map {
            TerminalInfo(id: "t\($0)", title: String(repeating: "x", count: 300), workingDirectory: "/srv", command: "make", createdAt: Date(), columns: 80, rows: 24,
                         state: $0 == 1 ? .exited(code: 3) : .running, labels: ["batty.pane": "command"], parent: "t1")
        }
        let body = String(decoding: try BelfryJSON.encoder().encode(infos), as: UTF8.self)
        try #require(body.utf8.count > BelfryHTTPReply.maxBytes)
        let terminals = try client(Self.reply(200, body)).0.terminals().get()
        #expect(terminals.count == 600)
        #expect(terminals[0] == BelfryTerminal(id: "t0", command: "make", workingDirectory: "/srv", labels: ["batty.pane": "command"], parent: "t1"))
        #expect(terminals[1].state == .exited(3))
    }

    @Test func outputIsAskedAsBelfryExpects() throws {
        let body = String(decoding: try BelfryJSON.encoder().encode(
            TerminalOutput(id: "A/1", state: .exited(code: 3), lastOutputAt: Date(), truncated: true, text: "a \"b\"\n\tc/d\n")), as: UTF8.self)
        let (client, connection) = client(Self.reply(200, body))
        #expect(try client.output(of: "A/1", lines: 1000).get() == BelfryOutput(truncated: true, text: "a \"b\"\n\tc/d\n"))
        let line = try #require(String(data: connection.sent[0], encoding: .utf8)?.components(separatedBy: "\r\n").first)
        let query = TerminalOutputRequest(lines: 1000, format: .text).query
        #expect(line == "GET \(BelfryPaths.output("A%2F1"))?\(query) HTTP/1.1")
    }

    /// 256 KiB of the characters that JSON makes longest.
    @Test func aLongEscapedOutputIsRead() throws {
        let text = String(repeating: "\"\\/\t", count: TerminalOutputRequest.maxBytes / 4)
        let body = String(decoding: try BelfryJSON.encoder().encode(
            TerminalOutput(id: "a", state: .running, truncated: false, text: text)), as: UTF8.self)
        try #require(body.utf8.count > TerminalOutputRequest.maxBytes)
        let isWhole = try client(Self.reply(200, body)).0.output(of: "a", lines: 1000).get().text == text
        #expect(isWhole)
    }

    @Test func anOutputOverTheLimitFails() {
        let body = #"{"truncated":false,"text":"\#(String(repeating: "x", count: BelfryHTTPReply.maxOutputBytes))"}"#
        // A failure that printed the text would keep the runner's summary busy for minutes.
        let isRefused = client(Self.reply(200, body)).0.output(of: "a", lines: 1000) == .failure(.noReply)
        #expect(isRefused)
    }

    @Test func anUnknownStateIsNotAnExit() throws {
        let body = #"[{"id":"a","state":{"paused":{"code":1}}},{"id":"b","state":{"running":{}},"lastControlledAt":"2026-12-28T00:00:00Z"},{"id":"c","state":{"running":{}},"controller":null}]"#
        let terminals = try client(Self.reply(200, body)).0.terminals().get()
        #expect(terminals.map(\.state) == [.unknown, .running, .running])
        #expect(terminals.map(\.wasControlled) == [false, true, false])
    }

    @Test func aRefusalIsReadAndAServersTroubleIsNot() {
        let limited = client(Self.reply(429, #"{"error":"x","code":"rate_limited","retryAfterSeconds":7}"#, headers: ["Retry-After: 7"])).0
        #expect(limited.terminals() == .failure(.refused(status: 429, code: "rate_limited", limit: nil, retryAfterSeconds: 7)))
        #expect(client(Self.reply(503, "{}")).0.terminals() == .failure(.noReply))
        #expect(client([.end]).0.terminals() == .failure(.noReply))
        #expect(client([.timedOut]).0.terminals() == .failure(.noReply))
        #expect(client(Self.reply(200, "[1]")).0.terminals() == .failure(.noReply))
        #expect(BelfryLocalSocket(secret: "x", connect: { .failure(.connect(2)) }).terminals() == .failure(.unreachable))
        #expect(BelfryLocalSocket(secret: "x", connect: { .failure(.peer) }).terminals() == .failure(.unsafeSocket))
    }

    @Test func theSecretIsNotInItsDescription() {
        #expect("\(client([]).0)" == "BelfryLocalSocket")
    }
}
