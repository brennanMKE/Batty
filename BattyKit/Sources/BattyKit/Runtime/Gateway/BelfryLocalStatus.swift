// BelfryLocalStatus.swift

import BelfryProtocol
import Darwin
import Foundation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "BelfryLocalStatus")

/// Asks this Mac's own Belfry servers over their local tier's Unix socket: for
/// the key hash (`GET /v1/local/status`), so a Project whose server is this
/// Mac opens here, and for the terminals (`GET /v1/terminals`), to see whether
/// it already runs there. Read-only: only GETs, no secret, no client name.
/// A reply is trusted only from a socket in a folder this user owns and
/// no one else can write, served by a process of this user.
nonisolated enum BelfryLocalStatus {
    /// Caps the reply; a status report is a few KiB.
    static let maxResponseBytes = 256 * 1024
    /// Caps the list of terminals, which holds the ended ones too.
    static let maxTerminalsBytes = 4 * 1024 * 1024
    /// A hang guard on each socket read and write, not a wait.
    static let ioTimeoutSeconds = 2
    /// The same for a whole reply, which could come in a byte at a time.
    static let replyTimeout: Duration = .seconds(5)

    enum Failure: Error, Equatable {
        case folder(String)
        case connect(Int32)
        case peer
        case io(Int32)
        case tooLarge
    }

    /// The key hashes of the Belfry servers running here, prod and beta.
    /// Empty when none answered with one (none running, or older ones).
    static func thisMacsKeyHashes(socketPaths: [String] = BelfryVariant.allCases.map(\.socketPath)) async -> Set<String> {
        var hashes = Set<String>()
        for path in socketPaths {
            if let hash = await keyHash(socketPath: path) { hashes.insert(hash) }
        }
        return hashes
    }

    /// Off the main actor; nil on any failure, logged with the reason.
    /// `expectedPeerUID` is the uid the serving process must run as.
    static func keyHash(socketPath: String, expectedPeerUID: uid_t = getuid()) async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: readKeyHash(socketPath: socketPath, expectedPeerUID: expectedPeerUID))
            }
        }
    }

    /// How many live terminals of the Project `projectID` the server with
    /// `serverKeyHash` runs here (`BelfryProjectMatch`). Nil when no server
    /// with that key answered; another server isn't asked for its terminals.
    /// The servers are asked side by side, so one that hangs doesn't hold up
    /// the other's answer.
    static func runningTerminals(
        serverKeyHash: String, projectID: UUID, socketPaths: [String] = BelfryVariant.allCases.map(\.socketPath),
        expectedPeerUID: uid_t = getuid()
    ) async -> Int? {
        let (answers, answer) = AsyncStream<Int?>.makeStream()
        for path in socketPaths {
            DispatchQueue.global(qos: .userInitiated).async {
                answer.yield(readRunningTerminals(
                    serverKeyHash: serverKeyHash, projectID: projectID, socketPath: path, expectedPeerUID: expectedPeerUID))
            }
        }
        var waiting = socketPaths.count
        guard waiting > 0 else { return nil }
        for await count in answers {
            if let count { return count }
            waiting -= 1
            if waiting == 0 { break }
        }
        return nil
    }

    private static func readRunningTerminals(serverKeyHash: String, projectID: UUID, socketPath: String, expectedPeerUID: uid_t) -> Int? {
        guard readKeyHash(socketPath: socketPath, expectedPeerUID: expectedPeerUID) == serverKeyHash else { return nil }
        let response: Data
        do throws(Failure) {
            response = try exchange(BelfryPaths.terminals, socketPath: socketPath, expectedPeerUID: expectedPeerUID, maxBytes: maxTerminalsBytes)
        } catch {
            logger.notice("local Belfry terminals unreadable at \(socketPath, privacy: .private): \(String(describing: error), privacy: .public)")
            return nil
        }
        guard let terminals = terminals(fromResponse: response) else {
            logger.notice("local Belfry at \(socketPath, privacy: .private) didn't list its terminals")
            return nil
        }
        let count = BelfryProjectMatch.running(terminals, projectID: projectID)
        logger.notice("local Belfry runs \(count, privacy: .public) terminals of project=\(projectID, privacy: .public)")
        return count
    }

    private static func readKeyHash(socketPath: String, expectedPeerUID: uid_t) -> String? {
        let response: Data
        do throws(Failure) {
            response = try exchange(BelfryLocalPaths.serverStatus, socketPath: socketPath, expectedPeerUID: expectedPeerUID, maxBytes: maxResponseBytes)
        } catch .connect(let code) where code == ENOENT || code == ECONNREFUSED {
            logger.debug("no local Belfry at \(socketPath, privacy: .private)")
            return nil
        } catch {
            logger.notice("local Belfry status unreadable at \(socketPath, privacy: .private): \(String(describing: error), privacy: .public)")
            return nil
        }
        guard let hash = keyHash(fromResponse: response) else {
            logger.notice("local Belfry at \(socketPath, privacy: .private) reported no key hash")
            return nil
        }
        // The hash itself stays out of the log.
        logger.notice("local Belfry at \(socketPath, privacy: .private) reported its key hash")
        return hash
    }

    /// The socket's folder must be this user's and writable by no one else,
    /// as Belfry's own client requires.
    static func checkFolder(of socketPath: String) throws(Failure) {
        let folder = (socketPath as NSString).deletingLastPathComponent
        var info = stat()
        guard stat(folder.isEmpty ? "." : folder, &info) == 0 else {
            throw .connect(errno)
        }
        guard info.st_uid == getuid(), info.st_mode & 0o022 == 0 else {
            throw .folder("its folder must be yours and writable only by you")
        }
    }

    static func exchange(
        _ path: String, socketPath: String, expectedPeerUID: uid_t, maxBytes: Int, replyTimeout: Duration = BelfryLocalStatus.replyTimeout
    ) throws(Failure) -> Data {
        try checkFolder(of: socketPath)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw .connect(errno) }
        defer { close(fd) }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: ioTimeoutSeconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        guard pathBytes.count < MemoryLayout.size(ofValue: address.sun_path) else { throw .connect(ENAMETOOLONG) }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: pathBytes)
            buffer[pathBytes.count] = 0
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { throw .connect(errno) }

        var peerUID: uid_t = 0
        var peerGID: gid_t = 0
        guard getpeereid(fd, &peerUID, &peerGID) == 0, peerUID == expectedPeerUID else { throw .peer }

        let request = Data("GET \(path) HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n".utf8)
        var sent = 0
        while sent < request.count {
            let written = request.withUnsafeBytes { buffer in
                write(fd, buffer.baseAddress!.advanced(by: sent), request.count - sent)
            }
            if written < 0 {
                if errno == EINTR { continue }
                throw .io(errno)
            }
            sent += written
        }

        let deadline = ContinuousClock.now + replyTimeout
        var response = Data()
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let count = read(fd, &chunk, chunk.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw .io(errno)
            }
            if count == 0 { break }
            response.append(contentsOf: chunk[0..<count])
            if response.count > maxBytes { throw .tooLarge }
            if ContinuousClock.now >= deadline { throw .io(ETIMEDOUT) }
        }
        return response
    }

    /// The full key hash in an HTTP/1.1 status reply, or nil: not a 200,
    /// unreadable, from an older Belfry without `keyHash`, or no key.
    static func keyHash(fromResponse data: Data) -> String? {
        guard let body = body(ofResponse: data),
              let report = try? BelfryJSON.decoder().decode(BelfryStatusReport.self, from: body),
              let hash = report.key?.keyHash, !hash.isEmpty else { return nil }
        return hash
    }

    /// The terminals in an HTTP/1.1 reply, or nil when it isn't a 200 with a
    /// list. One that this Batty can't decode is left out.
    static func terminals(fromResponse data: Data) -> [TerminalInfo]? {
        struct Entry: Decodable {
            var terminal: TerminalInfo?
            init(from decoder: any Decoder) throws { terminal = try? TerminalInfo(from: decoder) }
        }
        guard let body = body(ofResponse: data) else { return nil }
        return (try? BelfryJSON.decoder().decode([Entry].self, from: body))?.compactMap(\.terminal)
    }

    private static func body(ofResponse data: Data) -> Data? {
        let separator = Data("\r\n\r\n".utf8)
        guard let headerEnd = data.range(of: separator) else { return nil }
        guard let head = String(data: data[data.startIndex..<headerEnd.lowerBound], encoding: .utf8) else { return nil }
        var lines = head.components(separatedBy: "\r\n")
        let statusLine = lines.removeFirst().split(separator: " ")
        guard statusLine.count >= 2, statusLine[0].hasPrefix("HTTP/1."), statusLine[1] == "200" else { return nil }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let rest = Data(data[headerEnd.upperBound...])
        if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
            return dechunk(rest)
        } else if let length = headers["content-length"].flatMap({ Int($0) }) {
            guard length >= 0, rest.count >= length else { return nil }
            return rest.prefix(length)
        }
        return rest
    }

    private static func dechunk(_ data: Data) -> Data? {
        var body = Data()
        var index = data.startIndex
        let crlf = Data("\r\n".utf8)
        while index < data.endIndex {
            guard let lineEnd = data.range(of: crlf, in: index..<data.endIndex),
                  let sizeLine = String(data: data[index..<lineEnd.lowerBound], encoding: .ascii),
                  let size = Int(sizeLine.split(separator: ";").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? "", radix: 16)
            else { return nil }
            index = lineEnd.upperBound
            if size == 0 { return body }
            guard data.distance(from: index, to: data.endIndex) >= size + 2 else { return nil }
            let end = data.index(index, offsetBy: size)
            body.append(data[index..<end])
            index = data.index(end, offsetBy: 2)
        }
        return nil
    }
}
