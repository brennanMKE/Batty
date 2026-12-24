// BelfryLocalStatusTests.swift

@testable import BattyKit
import BelfryProtocol
import Darwin
import Foundation
import Testing

nonisolated struct BelfryLocalStatusTests {
    static func report(keyHash: String?, key: Bool = true) -> BelfryStatusReport {
        BelfryStatusReport(
            variant: "beta", name: "gordon", pid: 1, startedAt: Date(timeIntervalSince1970: 0), uptimeSeconds: 1,
            ports: .init(web: nil, tailnet: nil, api: 7632, socket: "/tmp/s"),
            key: key ? .init(pinPrefix: "aa11", protection: "software", keyHash: keyHash) : nil,
            terminals: .init(running: 0, ended: 0, runningByPurpose: [:]),
            limits: .init(server: ServerUsage(active: 0, limit: 64), activePerCreator: 16, agentPerCreator: 16,
                          createsPerMinute: 30, serverCreatesPerMinute: 60, observersPerTerminal: 8),
            devices: nil, pairing: nil, account: .init(enabled: false))
    }

    static func body(_ report: BelfryStatusReport) throws -> Data {
        try BelfryJSON.encoder().encode(report)
    }

    static func response(status: String = "200 OK", body: Data) -> Data {
        var data = Data("HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\n\r\n".utf8)
        data.append(body)
        return data
    }

    @Test func readsTheKeyHashFromAContentLengthResponse() throws {
        let data = Self.response(body: try Self.body(Self.report(keyHash: "aa11bb22")))
        #expect(BelfryLocalStatus.keyHash(fromResponse: data) == "aa11bb22")
    }

    @Test func readsTheKeyHashFromAChunkedResponse() throws {
        let body = try Self.body(Self.report(keyHash: "aa11bb22"))
        let split = body.count / 2
        var data = Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)
        for part in [body.prefix(split), body.dropFirst(split)] {
            data.append(Data("\(String(part.count, radix: 16))\r\n".utf8))
            data.append(part)
            data.append(Data("\r\n".utf8))
        }
        data.append(Data("0\r\n\r\n".utf8))
        #expect(BelfryLocalStatus.keyHash(fromResponse: data) == "aa11bb22")
    }

    @Test func aServerWithoutKeyHashIsNil() throws {
        #expect(BelfryLocalStatus.keyHash(fromResponse: Self.response(body: try Self.body(Self.report(keyHash: nil)))) == nil)
        #expect(BelfryLocalStatus.keyHash(fromResponse: Self.response(body: try Self.body(Self.report(keyHash: "")))) == nil)
    }

    @Test func aNon200ResponseIsNil() throws {
        let data = Self.response(status: "404 Not Found", body: try Self.body(Self.report(keyHash: "aa11bb22")))
        #expect(BelfryLocalStatus.keyHash(fromResponse: data) == nil)
    }

    @Test func aReportWithoutAKeyIsNil() throws {
        #expect(BelfryLocalStatus.keyHash(fromResponse: Self.response(body: try Self.body(Self.report(keyHash: nil, key: false)))) == nil)
    }

    @Test func aTruncatedResponseIsNil() throws {
        let full = Self.response(body: try Self.body(Self.report(keyHash: "aa11bb22")))
        #expect(BelfryLocalStatus.keyHash(fromResponse: full.prefix(full.count - 5)) == nil)
    }

    static func makeFolder(mode: mode_t) throws -> String {
        let folder = NSTemporaryDirectory() + "bls-" + UUID().uuidString.prefix(8)
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false)
        #expect(chmod(folder, mode) == 0)
        return folder
    }

    @Test func refusesASocketInAGroupWritableFolder() async throws {
        let folder = try Self.makeFolder(mode: 0o775)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let server = try OneShotUnixServer(path: folder + "/s.sock", reply: Self.response(body: try Self.body(Self.report(keyHash: "aa11bb22"))))
        #expect(throws: BelfryLocalStatus.Failure.self) { try BelfryLocalStatus.checkFolder(of: server.path) }
        #expect(await BelfryLocalStatus.keyHash(socketPath: server.path) == nil)
        #expect(!server.accepted, "the reader refuses before connecting")
        server.stop()
    }

    @Test func aMissingSocketIsNil() async throws {
        let folder = try Self.makeFolder(mode: 0o700)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        #expect(await BelfryLocalStatus.keyHash(socketPath: folder + "/s.sock") == nil)
        #expect(await BelfryLocalStatus.thisMacsKeyHashes(socketPaths: [folder + "/s.sock"]).isEmpty)
    }

    @Test func readsTheKeyHashOverTheSocket() async throws {
        let folder = try Self.makeFolder(mode: 0o700)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let server = try OneShotUnixServer(path: folder + "/s.sock", reply: Self.response(body: try Self.body(Self.report(keyHash: "aa11bb22"))))
        #expect(await BelfryLocalStatus.thisMacsKeyHashes(socketPaths: [server.path]) == ["aa11bb22"])
        let request = try #require(await server.request.next())
        #expect(request.hasPrefix("GET /v1/local/status HTTP/1.1\r\n"))
        #expect(!request.lowercased().contains("belfry-client"), "read-only: no client name and no secret")
        server.stop()
    }

    @Test func refusesAServerOfAnotherUser() async throws {
        let folder = try Self.makeFolder(mode: 0o700)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let server = try OneShotUnixServer(path: folder + "/s.sock", reply: Self.response(body: try Self.body(Self.report(keyHash: "aa11bb22"))))
        #expect(await BelfryLocalStatus.keyHash(socketPath: server.path, expectedPeerUID: getuid() &+ 1) == nil)
        let request = try #require(await server.request.next(), "the reader connected")
        #expect(request.isEmpty, "refused at the peer check, before sending the request")
        server.stop()
    }

    @Test func aReplyOverTheCapIsNil() async throws {
        let folder = try Self.makeFolder(mode: 0o700)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        // Valid JSON padded with whitespace: under no cap it would decode.
        var body = try Self.body(Self.report(keyHash: "aa11bb22"))
        body.append(Data(repeating: UInt8(ascii: " "), count: BelfryLocalStatus.maxResponseBytes))
        let server = try OneShotUnixServer(path: folder + "/s.sock", reply: Self.response(body: body))
        #expect(await BelfryLocalStatus.keyHash(socketPath: server.path) == nil)
        _ = try #require(await server.request.next())
        server.stop()
    }

    // MARK: - Terminals

    private static let projectID = UUID()

    private static func terminal(_ id: String, project: UUID = projectID) -> TerminalInfo {
        TerminalInfo(id: id, title: "zsh", createdAt: Date(timeIntervalSince1970: 1), columns: 80, rows: 24,
                     creator: .device(name: "MacBook", keyHash: "bb22"), labels: ["batty.project": project.uuidString.lowercased()])
    }

    private static func terminalsBody(_ terminals: [TerminalInfo]) throws -> Data { try BelfryJSON.encoder().encode(terminals) }

    @Test func onlyTheServerWithTheProjectsKeyIsAsked() async throws {
        let folder = try Self.makeFolder(mode: 0o700)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let list = Self.response(body: try Self.terminalsBody([Self.terminal("t1"), Self.terminal("t2", project: UUID())]))
        let other = try OneShotUnixServer(path: folder + "/other", replies: [Self.response(body: try Self.body(Self.report(keyHash: "cc33"))), list])
        let its = try OneShotUnixServer(path: folder + "/its", replies: [Self.response(body: try Self.body(Self.report(keyHash: "aa11"))), list])
        #expect(await BelfryLocalStatus.runningTerminals(serverKeyHash: "aa11", projectID: Self.projectID, socketPaths: [other.path, its.path]) == 1)
        #expect(try #require(await its.request.next()).hasPrefix("GET /v1/local/status "))
        let request = try #require(await its.request.next())
        #expect(request.hasPrefix("GET /v1/terminals HTTP/1.1\r\n"))
        #expect(!request.lowercased().contains("belfry-client"), "read-only: no client name and no secret")
        #expect(await BelfryLocalStatus.runningTerminals(serverKeyHash: "aa11", projectID: Self.projectID, socketPaths: [other.path]) == nil)
        other.stop()
        its.stop()
        #expect(try #require(await other.request.next()).hasPrefix("GET /v1/local/status "))
    }

    @Test func aSocketOfAnotherUserIsNotAsked() async throws {
        let folder = try Self.makeFolder(mode: 0o700)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let server = try OneShotUnixServer(path: folder + "/s", replies: [Self.response(body: try Self.body(Self.report(keyHash: "aa11")))])
        #expect(await BelfryLocalStatus.runningTerminals(
            serverKeyHash: "aa11", projectID: Self.projectID, socketPaths: [server.path], expectedPeerUID: getuid() &+ 1) == nil)
        #expect(try #require(await server.request.next()).isEmpty, "refused before sending a request")
        server.stop()
    }

    @Test func aServerThatHangsDoesNotHoldUpTheOther() async throws {
        let folder = try Self.makeFolder(mode: 0o700)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        // Listens and never answers.
        let hanging = try OneShotUnixServer(path: folder + "/h", replies: [])
        let its = try OneShotUnixServer(path: folder + "/its", replies: [
            Self.response(body: try Self.body(Self.report(keyHash: "aa11"))), Self.response(body: try Self.terminalsBody([Self.terminal("t1")])),
        ])
        #expect(await BelfryLocalStatus.runningTerminals(serverKeyHash: "aa11", projectID: Self.projectID, socketPaths: [hanging.path, its.path]) == 1)
        hanging.stop()
        its.stop()
    }

    @Test func aTerminalThatCannotBeDecodedIsSkipped() throws {
        let good = try #require(String(data: try Self.terminalsBody([Self.terminal("t1")]), encoding: .utf8))
        let body = Data("[{\"id\":7},\(good.dropFirst())".utf8)
        #expect(BelfryLocalStatus.terminals(fromResponse: Self.response(body: body))?.map(\.id) == ["t1"])
        #expect(BelfryLocalStatus.terminals(fromResponse: Self.response(body: Data("{}".utf8))) == nil)
        #expect(BelfryLocalStatus.terminals(fromResponse: Self.response(status: "404 Not Found", body: body)) == nil)
    }

    @Test func aReplyOverTheLimitIsNoAnswer() async throws {
        let folder = try Self.makeFolder(mode: 0o700)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        var body = try Self.terminalsBody([Self.terminal("t1")])
        body.append(Data(repeating: UInt8(ascii: " "), count: BelfryLocalStatus.maxTerminalsBytes))
        let server = try OneShotUnixServer(path: folder + "/s", replies: [
            Self.response(body: try Self.body(Self.report(keyHash: "aa11"))), Self.response(body: body),
        ])
        #expect(await BelfryLocalStatus.runningTerminals(serverKeyHash: "aa11", projectID: Self.projectID, socketPaths: [server.path]) == nil)
        server.stop()
    }

    /// Each read of a reply that trickles in is in time; the whole isn't.
    @Test func aReplyThatTakesTooLongInAllIsGivenUp() async throws {
        let folder = try Self.makeFolder(mode: 0o700)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let server = try OneShotUnixServer(path: folder + "/s", reply: Self.response(body: try Self.body(Self.report(keyHash: "aa11"))))
        #expect(throws: BelfryLocalStatus.Failure.io(ETIMEDOUT)) {
            try BelfryLocalStatus.exchange(
                "/v1/local/status", socketPath: server.path, expectedPeerUID: getuid(), maxBytes: BelfryLocalStatus.maxResponseBytes, replyTimeout: .zero)
        }
        server.stop()
    }

    @Test func refusesASocketInAFolderSomeoneElseOwns() {
        // /usr is root's and 0755, so only the owner rule refuses it.
        var info = stat()
        #expect(stat("/usr", &info) == 0 && info.st_uid != getuid() && info.st_mode & 0o022 == 0)
        do throws(BelfryLocalStatus.Failure) {
            try BelfryLocalStatus.checkFolder(of: "/usr/s.sock")
            Issue.record("a folder owned by another user was accepted")
        } catch {
            guard case .folder = error else {
                Issue.record("expected a folder refusal, got \(error)")
                return
            }
        }
    }
}

/// Accepts one connection on a Unix socket for each reply, records its request
/// head and answers with it. Listening before init returns is the readiness
/// signal: a connect after that is queued by the kernel.
nonisolated final class OneShotUnixServer: @unchecked Sendable {
    let path: String
    let request = AsyncMailbox<String>()
    private let fd: Int32
    private let lock = NSLock()
    private var didAccept = false
    private var unanswered: Int

    var accepted: Bool { lock.withLock { didAccept } }

    convenience init(path: String, reply: Data) throws { try self.init(path: path, replies: [reply]) }

    init(path: String, replies: [Data]) throws {
        self.path = path
        unanswered = replies.count
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: bytes)
            buffer[bytes.count] = 0
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(fd, 4) == 0 else {
            close(fd)
            throw POSIXError(.EADDRINUSE)
        }
        let fd = fd
        let mailbox = request
        Thread.detachNewThread { [weak self] in for reply in replies {
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            var noSigPipe: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            if let self { lock.withLock { didAccept = true; unanswered -= 1 } }
            var head = Data()
            var byte = [UInt8](repeating: 0, count: 1024)
            while !head.contains(Data("\r\n\r\n".utf8)) {
                let count = read(client, &byte, byte.count)
                if count <= 0 { break }
                head.append(contentsOf: byte[0..<count])
            }
            // Stops when the reader closes early (EPIPE; SIGPIPE is off).
            var sent = 0
            while sent < reply.count {
                let written = reply.withUnsafeBytes { write(client, $0.baseAddress!.advanced(by: sent), reply.count - sent) }
                if written < 0, errno == EINTR { continue }
                if written <= 0 { break }
                sent += written
            }
            close(client)
            mailbox.put(String(decoding: head, as: UTF8.self))
        } }
    }

    /// Ends each pending accept with a connection of its own, then removes
    /// the socket.
    func stop() {
        for _ in 0..<lock.withLock({ unanswered }) {
            if let client = Self.connect(path) { close(client) }
        }
        close(fd)
        unlink(path)
    }

    private static func connect(_ path: String) -> Int32? {
        let client = socket(AF_UNIX, SOCK_STREAM, 0)
        guard client >= 0 else { return nil }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: bytes)
            buffer[bytes.count] = 0
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(client, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else {
            close(client)
            return nil
        }
        return client
    }
}

nonisolated private extension Data {
    func contains(_ other: Data) -> Bool { range(of: other) != nil }
}
