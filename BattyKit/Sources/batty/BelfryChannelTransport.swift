// BelfryChannelTransport.swift

import BattyChannelCore
import BattyCLICore
import BattyXPCCore
import Foundation
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "BelfryChannelTransport")

/// Sends one request over Belfry's local socket: one POST, never repeated. The connection stays
/// open until the outcome, because closing it withdraws the request.
///
/// Belfry's own error text is neither printed nor logged, and the terminal's secret leaves this
/// type only in its header.
nonisolated struct BelfryChannelTransport: RemoteChannelTransport, CustomStringConvertible {
    static let socketKey = "BELFRY_SOCKET"
    /// Belfry takes either for a request, so the one that can do less goes first.
    static let secretKeys = ["BELFRY_STATUS_SECRET", "BELFRY_CONTROL_SECRET"]
    /// The longest `wait` Belfry takes.
    static let maxWaitSeconds = 120

    private let secret: String
    /// Nil when nothing trustworthy answers.
    private let connect: @Sendable () -> (any BelfryConnection)?
    private let now: @Sendable () -> ContinuousClock.Instant

    init(
        secret: String, connect: @escaping @Sendable () -> (any BelfryConnection)?,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) {
        self.secret = secret
        self.connect = connect
        self.now = now
    }

    var description: String { "BelfryChannelTransport" }

    /// Nil without Belfry's socket or a secret of the terminal.
    static func make(environment: [String: String]) -> BelfryChannelTransport? {
        guard let path = environment[socketKey], !path.isEmpty, let secret = secret(in: environment) else { return nil }
        return BelfryChannelTransport(secret: secret, connect: { BelfrySocketConnection.open(path: path) })
    }

    /// Anything but visible ASCII can't be a secret of Belfry's, and could end the header early.
    static func secret(in environment: [String: String]) -> String? {
        secretKeys.lazy.compactMap { environment[$0] }
            .first { !$0.isEmpty && $0.utf8.allSatisfy { (0x21...0x7E).contains($0) } }
    }

    func send(_ body: Data, for context: BelfryTerminalContext, limit: Duration, total: Duration) -> RemoteChannelOutcome {
        let deadline = now() + total
        guard let connection = connect() else { return .unreachable }
        defer { connection.close() }
        let request = request(body, terminalID: context.terminalID, limit: limit)
        // After a partial write a reply may still come: Belfry can refuse a request it hasn't read to the end.
        guard connection.send(request, until: deadline) > 0 else { return .unreachable }

        var received = Data()
        while true {
            let ended: Bool
            switch connection.receive(until: deadline) {
            case .bytes(let bytes):
                received.append(bytes)
                ended = false
            case .end:
                ended = true
            case .timedOut:
                logger.notice("request: no outcome in time")
                return .unknown
            case .failed:
                logger.notice("request: the connection was lost")
                return .unknown
            }
            switch BelfryHTTPReply.read(received, ended: ended) {
            case .incomplete:
                continue
            case .unreadable:
                logger.notice("request: unreadable reply, \(received.count, privacy: .public) bytes")
                return .unknown
            case .complete(let reply):
                let outcome = Self.outcome(of: reply)
                if outcome == .unknown { logger.notice("request: unexpected reply, status \(reply.status, privacy: .public)") }
                return outcome
            }
        }
    }

    // MARK: - Request

    private struct Envelope: Encodable {
        let kind: String
        let body: String
        let wait: Int
    }

    private func request(_ body: Data, terminalID: String, limit: Duration) -> Data {
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let id = terminalID.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let wait = min(max(Int((limit / .seconds(1)).rounded(.up)), 1), Self.maxWaitSeconds)
        // Encoding two strings and a number can't fail; Belfry refuses an empty body unread.
        let envelope = (try? encoder.encode(
            Envelope(kind: ChannelLimits.token, body: String(decoding: body, as: UTF8.self), wait: wait))) ?? Data()
        let head = [
            "POST /v1/local/terminals/\(id)/request HTTP/1.1",
            "Host: localhost",
            "Belfry-Client: batty",
            "Belfry-Secret: \(secret)",
            "Content-Type: application/json",
            "Content-Length: \(envelope.count)",
            "Connection: close",
        ].joined(separator: "\r\n")
        return Data("\(head)\r\n\r\n".utf8) + envelope
    }

    // MARK: - Reply

    /// Belfry's outcome for a request it took.
    private struct Response: Decodable {
        let answer: String
        let kind: String
        let received: Bool
        let body: String?
        let app: String?
    }

    private struct Problem: Decodable {
        let code: String?
        let reason: String?
    }

    /// Every reply not listed here is `unknown`, never "nothing was done".
    static func outcome(of reply: BelfryHTTPReply) -> RemoteChannelOutcome {
        guard reply.status != 200 else { return outcome(ofAnswer: reply.body) }
        let problem: Problem
        if reply.body.isEmpty {
            problem = Problem(code: nil, reason: nil)
        } else if let decoded = try? JSONDecoder().decode(Problem.self, from: reply.body) {
            problem = decoded
        } else {
            return .unknown
        }
        return switch (reply.status, problem.code) {
        case (404, nil): .hostLacksChannel
        case (404, "not_found"): .refused(.unknownTerminal)
        case (409, "not_in_terminal"): .notPermitted
        case (409, "not_permitted"): .refused(.wrongSecret)
        case (409, "conflict"): .refused(.terminalEnded)
        case (400, nil), (400, "invalid_request"): .refused(.invalidRequest)
        case (413, nil), (413, "too_large"): .refused(.tooLarge)
        case (429, "rate_limited"):
            switch problem.reason {
            case "pending": .limited(anotherIsPending: true, retryAfterSeconds: reply.retryAfterSeconds)
            case "rate": .limited(anotherIsPending: false, retryAfterSeconds: reply.retryAfterSeconds)
            default: .unknown
            }
        default: .unknown
        }
    }

    /// `received` has to agree with the answer: it says whether anything can have been done.
    private static func outcome(ofAnswer body: Data) -> RemoteChannelOutcome {
        guard let response = try? JSONDecoder().decode(Response.self, from: body), response.kind == ChannelLimits.token else { return .unknown }
        return switch (response.answer, response.received) {
        case ("done", true): .answer(Data((response.body ?? "").utf8))
        case ("noClient", false): .noClient
        case ("unsupported", false): .clientLacksChannel(app: response.app)
        case ("noAnswer", false): .noAnswer
        case ("pending", true): .pending
        case ("declined", _): .declined
        default: .unknown
        }
    }
}
