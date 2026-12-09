// GatewayService.swift

import BattyXPCCore
import Darwin
import Foundation
import GatewayProtocol
import HostProtocol
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "GatewayService")

/// The gateway's side of each app channel. All state lives on `queue`.
///
/// The key is loaded on the first `hello` and kept once it is ready; while it
/// has failed, each later `hello` tries again, so fixing the file recovers
/// without restarting the helper.
public nonisolated final class GatewayService: @unchecked Sendable {
    public let queue = DispatchQueue(label: "co.sstools.Batty.GatewayService")
    private let keyStatus: @Sendable () -> GatewayKeyStatus
    private let onIdle: @Sendable () -> Void
    private let pid: Int32
    private var cachedKey: GatewayKeyStatus?
    private var clients: [Int32: Client] = [:]

    private final class Client {
        let fd: Int32
        let source: DispatchSourceRead
        var decoder = GatewayFrameDecoder()
        var greeted = false

        init(fd: Int32, source: DispatchSourceRead) {
            self.fd = fd
            self.source = source
        }
    }

    public init(pid: Int32 = getpid(), keyStatus: @escaping @Sendable () -> GatewayKeyStatus, onIdle: @escaping @Sendable () -> Void) {
        self.pid = pid
        self.keyStatus = keyStatus
        self.onIdle = onIdle
    }

    /// Takes ownership of `fd`.
    public func addClient(fd: Int32) {
        queue.async { [self] in
            SIGPIPESuppression.apply(to: fd)
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            let client = Client(fd: fd, source: source)
            source.setEventHandler { [weak self] in self?.readAvailable(fd: fd) }
            source.setCancelHandler { Darwin.close(fd) }
            clients[fd] = client
            source.resume()
        }
    }

    private func readAvailable(fd: Int32) {
        guard let client = clients[fd] else { return }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        if count < 0, errno == EAGAIN || errno == EINTR { return }
        guard count > 0 else {
            remove(client)
            return
        }
        let frames: [GatewayFrame]
        do {
            frames = try client.decoder.append(Data(buffer[0..<count]))
        } catch {
            reject(client, .malformed, "bad frame: \(error)")
            return
        }
        for frame in frames {
            guard clients[fd] != nil else { return }
            guard let message = try? GatewayMessage(frame: frame) else {
                reject(client, .malformed, "malformed \(frame.type)")
                return
            }
            handle(message, from: client)
        }
    }

    private func handle(_ message: GatewayMessage, from client: Client) {
        guard case .hello(let hello) = message else {
            if !client.greeted { reject(client, .helloRequired, "the first frame must be hello") }
            return
        }
        guard hello.protocolVersion == GatewayProtocolVersion.current else {
            reject(client, .protocolMismatch, "gateway speaks \(GatewayProtocolVersion.current), app sent \(hello.protocolVersion)")
            return
        }
        client.greeted = true
        let key = currentKey()
        logger.info("hello from \(hello.clientKind, privacy: .public); key ready=\(key.isReady, privacy: .public)")
        send(.helloAck(GatewayHelloAck(protocolVersion: GatewayProtocolVersion.current, gatewayVersion: GatewayProtocolVersion.gatewayVersion, pid: pid, key: key)), to: client)
    }

    private func currentKey() -> GatewayKeyStatus {
        if let cachedKey, cachedKey.isReady { return cachedKey }
        let status = keyStatus()
        cachedKey = status
        return status
    }

    private func reject(_ client: Client, _ code: GatewayErrorReply.Code, _ message: String) {
        logger.error("closing a client: \(code.rawValue, privacy: .public) \(message, privacy: .public)")
        send(.error(GatewayErrorReply(code: code, message: message)), to: client)
        remove(client)
    }

    /// Frames here are small; a socket that can't take one is closed.
    private func send(_ message: GatewayMessage, to client: Client) {
        var data = message.encoded()
        while !data.isEmpty {
            let written = data.withUnsafeBytes { Darwin.write(client.fd, $0.baseAddress, $0.count) }
            if written > 0 {
                data.removeFirst(written)
            } else if written < 0, errno == EINTR {
                continue
            } else {
                remove(client)
                return
            }
        }
    }

    private func remove(_ client: Client) {
        guard clients.removeValue(forKey: client.fd) != nil else { return }
        client.source.cancel()
        if clients.isEmpty {
            logger.info("last client closed")
            onIdle()
        }
    }
}
