// BelfryLocalClient.swift

import BattyCLICore
import BattyXPCCore
import Foundation
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "BelfryLocalClient")

/// Why a call to this server's Belfry has no result.
nonisolated enum BelfryCallFailure: Error, Equatable, Sendable {
    /// Nothing was sent.
    case unreachable
    /// The socket can't be trusted with the terminal's secret, so nothing was sent.
    case unsafeSocket
    /// It was sent, but whether it was done isn't known.
    case noReply
    /// Belfry's own refusal: nothing was done.
    case refused(status: Int, code: String?, limit: Int?, retryAfterSeconds: Int?)
}

/// Who controls a terminal, and what it takes.
nonisolated struct BelfryController: Decodable, Equatable, Sendable {
    var controlled: Bool
    var accepts: [String]
    var app: String?
}

/// What Batty reads of a terminal in Belfry's list.
nonisolated struct BelfryTerminal: Decodable, Equatable, Sendable {
    enum State: Equatable, Sendable {
        case running
        case exited(Int)
        /// One from a newer Belfry. Not known to have ended.
        case unknown
    }

    var id: String
    var command: String?
    var workingDirectory: String?
    var labels: [String: String]
    var parent: String?
    var state: State
    /// A client controls it, or did.
    var wasControlled: Bool

    init(
        id: String, command: String? = nil, workingDirectory: String? = nil, labels: [String: String] = [:], parent: String? = nil,
        state: State = .running, wasControlled: Bool = false
    ) {
        self.id = id
        self.command = command
        self.workingDirectory = workingDirectory
        self.labels = labels
        self.parent = parent
        self.state = state
        self.wasControlled = wasControlled
    }

    private enum CodingKeys: String, CodingKey {
        case id, command, workingDirectory, labels, parent, state, controller, controlledBy, lastControlledAt
    }

    private struct Exited: Decodable { let code: Int }
    private struct StateKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        command = try values.decodeIfPresent(String.self, forKey: .command)
        workingDirectory = try values.decodeIfPresent(String.self, forKey: .workingDirectory)
        labels = try values.decodeIfPresent([String: String].self, forKey: .labels) ?? [:]
        parent = try values.decodeIfPresent(String.self, forKey: .parent)
        func has(_ key: CodingKeys) throws -> Bool { try values.contains(key) && !values.decodeNil(forKey: key) }
        wasControlled = try has(.controller) || has(.controlledBy) || has(.lastControlledAt)
        let state = try values.nestedContainer(keyedBy: StateKey.self, forKey: .state)
        if state.contains(StateKey(stringValue: "running")) {
            self.state = .running
        } else if let exited = try state.decodeIfPresent(Exited.self, forKey: StateKey(stringValue: "exited")) {
            self.state = .exited(exited.code)
        } else {
            self.state = .unknown
        }
    }
}

/// A terminal's last lines as plain text. The text is whatever its programs printed.
nonisolated struct BelfryOutput: Decodable, Equatable, Sendable {
    /// Earlier output exists, or existed, that isn't in `text`.
    var truncated: Bool
    var text: String
}

/// What became of a link that a client was asked to open.
nonisolated struct BelfryOpened: Decodable, Equatable, Sendable {
    /// `opened`, `declined`, `unsupported`, `noClient`, `noAnswer`, or one from a newer Belfry.
    var answer: String
    /// The app that can't open links.
    var client: String?
}

/// A terminal to start as the Mac that opened the calling one (`belfry create --as-parent`).
nonisolated struct BelfryCreate: Encodable, Equatable, Sendable {
    var id: String
    var arguments: [String]
    var environment: [String: String]
    var workingDirectory: String?
    var displayName: String
    var labels: [String: String]
    var columns = 80
    var rows = 24
    var pixelWidth = 0
    var pixelHeight = 0
    var kind = "terminal"
    var controllerPolicy = "any"
    var exportSecrets = ["status"]
    var purpose = "interactive"
    var asParent = true
}

/// The calls of the `pane` verbs and the `server` verbs to the Belfry that runs the
/// calling terminal. Each is made once.
nonisolated protocol BelfryLocalClient: Sendable {
    /// What this Belfry can do.
    func capabilities() -> Result<Set<String>, BelfryCallFailure>
    /// `terminalID` must be the calling terminal.
    func controller(of terminalID: String) -> Result<BelfryController, BelfryCallFailure>
    func terminals() -> Result<[BelfryTerminal], BelfryCallFailure>
    /// The last `lines` lines, also of a terminal that has ended.
    func output(of terminalID: String, lines: Int) -> Result<BelfryOutput, BelfryCallFailure>
    func create(_ terminal: BelfryCreate) -> Result<Void, BelfryCallFailure>
    /// Asks the client that controls the calling terminal to open a link, as `belfry open` does.
    func open(_ url: String, from terminalID: String) -> Result<BelfryOpened, BelfryCallFailure>
    /// Ends a running terminal. One that isn't there counts as ended.
    func end(_ terminalID: String) -> Result<Void, BelfryCallFailure>
    /// The same client, with calls that take no longer than `limit`.
    func within(_ limit: Duration) -> any BelfryLocalClient
}

extension BelfryLocalClient {
    nonisolated func within(_ limit: Duration) -> any BelfryLocalClient { self }
}

/// The real one. Belfry's own error text is neither printed nor logged, and the terminal's secret
/// leaves this type only in its header.
nonisolated struct BelfryLocalSocket: BelfryLocalClient, CustomStringConvertible {
    static let limit = Duration.seconds(10)
    /// Belfry gives the client 10 s to answer.
    static let openLimit = Duration.seconds(15)

    private let secret: String
    private let connect: @Sendable () -> Result<any BelfryConnection, BelfrySocketConnection.Failure>
    private var limit = Self.limit

    init(secret: String, connect: @escaping @Sendable () -> Result<any BelfryConnection, BelfrySocketConnection.Failure>) {
        self.secret = secret
        self.connect = connect
    }

    var description: String { "BelfryLocalSocket" }

    func within(_ limit: Duration) -> any BelfryLocalClient {
        var client = self
        client.limit = limit
        return client
    }

    /// Nil without Belfry's socket or a secret of the terminal.
    static func make(environment: [String: String]) -> BelfryLocalSocket? {
        guard BelfryTerminalContext.hasChannel(in: environment), let path = environment[BelfryTerminalContext.socketKey],
              let secret = BelfryTerminalContext.channelSecret(in: environment) else { return nil }
        return BelfryLocalSocket(secret: secret, connect: { BelfrySocketConnection.open(path: path) })
    }

    static func pathPart(_ id: String) -> String {
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return id.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
    }

    private struct Info: Decodable { let capabilities: [String]? }

    func capabilities() -> Result<Set<String>, BelfryCallFailure> {
        read("/v1/info").map { (info: Info) in Set(info.capabilities ?? []) }
    }

    func controller(of terminalID: String) -> Result<BelfryController, BelfryCallFailure> {
        read("/v1/local/terminals/\(Self.pathPart(terminalID))/controller")
    }

    func terminals() -> Result<[BelfryTerminal], BelfryCallFailure> {
        read("/v1/terminals", maxBytes: BelfryHTTPReply.maxListBytes)
    }

    func output(of terminalID: String, lines: Int) -> Result<BelfryOutput, BelfryCallFailure> {
        read("/v1/terminals/\(Self.pathPart(terminalID))/output?lines=\(lines)&format=text", maxBytes: BelfryHTTPReply.maxOutputBytes)
    }

    func create(_ terminal: BelfryCreate) -> Result<Void, BelfryCallFailure> {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // Strings and numbers only, so it can't fail; Belfry refuses an empty body.
        let body = (try? encoder.encode(terminal)) ?? Data()
        return call("POST", "/v1/local/terminals", body: body).map { _ in }
    }

    func open(_ url: String, from terminalID: String) -> Result<BelfryOpened, BelfryCallFailure> {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let body = (try? encoder.encode(["url": url])) ?? Data()
        return Self.decoded(call("POST", "/v1/local/terminals/\(Self.pathPart(terminalID))/open", body: body, limit: Self.openLimit))
    }

    func end(_ terminalID: String) -> Result<Void, BelfryCallFailure> {
        let result = call("DELETE", "/v1/terminals/\(Self.pathPart(terminalID))").map { _ in }
        if case .failure(.refused(status: 404, _, _, _)) = result { return .success(()) }
        return result
    }

    private func read<Value: Decodable>(_ path: String, maxBytes: Int = BelfryHTTPReply.maxBytes) -> Result<Value, BelfryCallFailure> {
        Self.decoded(call("GET", path, maxBytes: maxBytes))
    }

    private static func decoded<Value: Decodable>(_ answer: Result<Data, BelfryCallFailure>) -> Result<Value, BelfryCallFailure> {
        answer.flatMap { data in
            guard let value = try? JSONDecoder().decode(Value.self, from: data) else {
                logger.notice("unreadable answer, \(data.count, privacy: .public) bytes")
                return .failure(.noReply)
            }
            return .success(value)
        }
    }

    private struct Problem: Decodable {
        let code: String?
        let limit: Int?
    }

    private func call(_ method: String, _ path: String, body: Data? = nil, maxBytes: Int = BelfryHTTPReply.maxBytes, limit: Duration? = nil) -> Result<Data, BelfryCallFailure> {
        let deadline = ContinuousClock.now + (limit ?? self.limit)
        let connection: any BelfryConnection
        switch connect() {
        case .success(let opened): connection = opened
        case .failure(.connect): return .failure(.unreachable)
        case .failure(.folder), .failure(.peer): return .failure(.unsafeSocket)
        }
        defer { connection.close() }
        guard connection.send(Self.request(method, path, secret: secret, body: body), until: deadline) > 0 else { return .failure(.unreachable) }

        var received = Data()
        while true {
            var ended = false
            switch connection.receive(until: deadline) {
            case .bytes(let bytes): received.append(bytes)
            case .end: ended = true
            case .timedOut, .failed: return .failure(.noReply)
            }
            switch BelfryHTTPReply.read(received, ended: ended, maxBytes: maxBytes) {
            case .incomplete: continue
            case .unreadable: return .failure(.noReply)
            case .complete(let reply) where (200...299).contains(reply.status): return .success(reply.body)
            case .complete(let reply):
                logger.notice("\(method, privacy: .public): refused, status \(reply.status, privacy: .public)")
                // A server's own trouble says nothing about what it did.
                guard (400...499).contains(reply.status) else { return .failure(.noReply) }
                let problem = try? JSONDecoder().decode(Problem.self, from: reply.body)
                return .failure(.refused(status: reply.status, code: problem?.code, limit: problem?.limit, retryAfterSeconds: reply.retryAfterSeconds))
            }
        }
    }

    /// Belfry refuses the client name `batty` for a create, and any name but `belfry` in a terminal
    /// that a program with that name started, such as a split Pane.
    static func request(_ method: String, _ path: String, secret: String, body: Data?) -> Data {
        var head = ["\(method) \(path) HTTP/1.1", "Host: localhost", "Belfry-Client: belfry", "Belfry-Secret: \(secret)"]
        if body != nil { head.append("Content-Type: application/json") }
        head += ["Content-Length: \(body?.count ?? 0)", "Connection: close"]
        return Data("\(head.joined(separator: "\r\n"))\r\n\r\n".utf8) + (body ?? Data())
    }
}
