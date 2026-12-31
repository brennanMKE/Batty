// BelfrySocketConnectionTests.swift

import BattyCLICore
import Darwin
import Foundation
import Testing
@testable import batty

/// A listener in a temporary folder of its own, driven by the test. The kernel queues a connection
/// and its bytes, so nothing here needs a second thread.
private nonisolated final class SocketListener {
    let folder: String
    let path: String
    private let fd: Int32
    private var clients: [Int32] = []

    init() throws {
        folder = NSTemporaryDirectory() + "bsc-" + UUID().uuidString.prefix(8)
        path = folder + "/s.sock"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard fd >= 0, bound == 0, listen(fd, 4) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw POSIXError(.EIO) }
    }

    deinit {
        clients.forEach { close($0) }
        close(fd)
        try? FileManager.default.removeItem(atPath: folder)
    }

    /// Nil when nobody has connected.
    func accept() -> Int32? {
        let client = Darwin.accept(fd, nil, nil)
        guard client >= 0 else { return nil }
        // A hang guard only: every read below has its bytes, or the end, waiting.
        var guardTime = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &guardTime, socklen_t(MemoryLayout<timeval>.size))
        _ = fcntl(client, F_SETFL, 0)
        clients.append(client)
        return client
    }

    /// Empty at the end of the stream; nil on an error.
    func read(_ client: Int32) -> Data? {
        var buffer = [UInt8](repeating: 0, count: 1024)
        let count = Darwin.read(client, &buffer, buffer.count)
        return count < 0 ? nil : Data(buffer[0..<count])
    }

    func hangUp(_ client: Int32) {
        clients.removeAll { $0 == client }
        close(client)
    }
}

nonisolated struct BelfrySocketConnectionTests {
    /// A hang guard, never waited for.
    private static var later: ContinuousClock.Instant { .now + .seconds(30) }

    private static func failure(_ path: String, expectedPeerUID: uid_t = getuid()) -> BelfrySocketConnection.Failure? {
        do throws(BelfrySocketConnection.Failure) {
            _ = try BelfrySocketConnection(path: path, expectedPeerUID: expectedPeerUID)
            return nil
        } catch {
            return error
        }
    }

    @Test(arguments: [0o770, 0o707] as [mode_t])
    func aFolderOthersCanWriteToIsRefusedBeforeSending(mode: mode_t) throws {
        let listener = try SocketListener()
        #expect(chmod(listener.folder, mode) == 0)
        #expect(Self.failure(listener.path) == .folder)
        guard case .failure(.folder) = BelfrySocketConnection.open(path: listener.path) else {
            Issue.record("expected the folder to be refused")
            return
        }
        #expect(listener.accept() == nil)
    }

    @Test func aFolderOfAnotherUserIsRefused() {
        // /usr is root's and not writable by others, so only the owner rule refuses it.
        #expect(Self.failure("/usr/s.sock") == .folder)
    }

    @Test func anotherUsersServerIsRefusedBeforeSending() throws {
        let listener = try SocketListener()
        #expect(Self.failure(listener.path, expectedPeerUID: getuid() + 1) == .peer)
        let client = try #require(listener.accept())
        #expect(listener.read(client) == Data())
    }

    @Test func bytesGoBothWaysUntilTheEnd() throws {
        let listener = try SocketListener()
        let connection = try BelfrySocketConnection(path: listener.path)
        #expect(connection.send(Data("ask".utf8), until: Self.later) == 3)
        let client = try #require(listener.accept())
        #expect(listener.read(client) == Data("ask".utf8))
        #expect(write(client, "yes", 3) == 3)
        #expect(connection.receive(until: Self.later) == .bytes(Data("yes".utf8)))
        listener.hangUp(client)
        #expect(connection.receive(until: Self.later) == .end)
    }

    @Test func closingIsSeenByTheServer() throws {
        let listener = try SocketListener()
        let connection = try BelfrySocketConnection(path: listener.path)
        #expect(connection.send(Data("ask".utf8), until: Self.later) == 3)
        let client = try #require(listener.accept())
        #expect(listener.read(client) == Data("ask".utf8))
        connection.close()
        #expect(listener.read(client) == Data())
        #expect(connection.send(Data("again".utf8), until: Self.later) == 0)
        #expect(connection.receive(until: Self.later) == .failed)
    }

    @Test func aServerThatHungUpTakesNothing() throws {
        let listener = try SocketListener()
        let connection = try BelfrySocketConnection(path: listener.path)
        listener.hangUp(try #require(listener.accept()))
        #expect(connection.send(Data("ask".utf8), until: Self.later) == 0)
    }

    /// Nothing reads the other end, so only the deadline can end these.
    @Test func aPassedDeadlineEndsBoth() throws {
        let listener = try SocketListener()
        let connection = try BelfrySocketConnection(path: listener.path)
        #expect(connection.receive(until: .now) == .timedOut)
        #expect(connection.send(Data("ask".utf8), until: .now) == 0)
    }

    @Test func aLongPathIsUnreachable() {
        let path = NSTemporaryDirectory() + String(repeating: "x", count: 120)
        #expect(Self.failure(path) == .connect(ENAMETOOLONG))
        #expect(Self.failure(NSTemporaryDirectory() + "no-such-\(UUID().uuidString.prefix(8))") == .connect(ENOENT))
        let transport = BelfryChannelTransport.make(environment: ["BELFRY_SOCKET": path, "BELFRY_STATUS_SECRET": "a"])
        #expect(transport?.send(Data(), for: BelfryTerminalContext(terminalID: "t", host: nil), limit: .seconds(1), total: .seconds(1)) == .unreachable)
    }

    /// The transport as `batty` makes it, against a server that answers once.
    @Test func theWholeExchangeOverARealSocket() async throws {
        let folder = NSTemporaryDirectory() + "bsc-" + UUID().uuidString.prefix(8)
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let body = #"{"answer":"noClient","kind":"batty/1","received":false}"#
        let server = try OneShotUnixServer(
            path: folder + "/s.sock", reply: Data("HTTP/1.1 200 OK\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)".utf8))
        let transport = try #require(BelfryChannelTransport.make(environment: ["BELFRY_SOCKET": server.path, "BELFRY_CONTROL_SECRET": "abc"]))
        let outcome = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: transport.send(
                    Data("{}".utf8), for: BelfryTerminalContext(terminalID: "t1", host: nil), limit: .seconds(10), total: .seconds(30)))
            }
        }
        #expect(outcome == .noClient)
        let request = try #require(await server.request.next())
        #expect(request.hasPrefix("POST /v1/local/terminals/t1/request HTTP/1.1\r\n"))
        #expect(request.contains("\r\nBelfry-Secret: abc\r\n"))
        server.stop()
    }
}
