// GatewayService.swift

import BattyXPCCore
import BelfryIdentity
import Darwin
import Foundation
import GatewayProtocol
import HostProtocol
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "GatewayService")

/// The key's status as reported to the app, and the identity calls use.
public nonisolated struct GatewayLoadedKey: Sendable {
    public var status: GatewayKeyStatus
    public var identity: DeviceIdentity?

    public init(status: GatewayKeyStatus, identity: DeviceIdentity?) {
        self.status = status
        self.identity = identity
    }
}

/// The gateway's side of each app channel. All state lives on `queue`.
///
/// The key is loaded on the first `hello` and kept once it is ready; while it
/// has failed, each later `hello` or call tries again, so fixing the file
/// recovers without restarting the helper. The paired-server store is opened
/// on the first call and retried the same way while it can't be read.
public nonisolated final class GatewayService: @unchecked Sendable {
    public let queue = DispatchQueue(label: "co.sstools.Batty.GatewayService")
    private let loadKey: @Sendable () -> GatewayLoadedKey
    private let openStore: @Sendable () -> Result<PairedServerStore, GatewayCallError>
    private let makeClient: BelfryClientFactory
    private let pairings: GatewayPairings
    private let now: @Sendable () -> Date
    private let maxResponseLength: Int
    private let onIdle: @Sendable () -> Void
    private let pid: Int32
    private var cachedKey: GatewayLoadedKey?
    private var store: PairedServerStore?
    private var clients: [UInt64: Client] = [:]
    private var nextClientID: UInt64 = 0

    private final class Client {
        // Keyed by this, not the fd: a reused fd must never get another client's responses.
        let id: UInt64
        let fd: Int32
        let source: DispatchSourceRead
        let writer: GatewaySocketWriter
        var decoder = GatewayFrameDecoder()
        var greeted = false
        var calls: [UInt64: Task<Void, Never>] = [:]

        init(id: UInt64, fd: Int32, source: DispatchSourceRead, writer: GatewaySocketWriter) {
            self.id = id
            self.fd = fd
            self.source = source
            self.writer = writer
        }
    }

    /// `maxResponseLength` bounds a response frame; tests lower it.
    public init(
        pid: Int32 = getpid(),
        loadKey: @escaping @Sendable () -> GatewayLoadedKey,
        openStore: @escaping @Sendable () -> Result<PairedServerStore, GatewayCallError>,
        makeClient: @escaping BelfryClientFactory = BelfryClients.live,
        startPairing: @escaping BelfryPairingStarter = BelfryClients.livePairing,
        now: @escaping @Sendable () -> Date = Date.init,
        maxResponseLength: Int = Int(GatewayFrame.maxFrameLength),
        onIdle: @escaping @Sendable () -> Void
    ) {
        self.pid = pid
        self.loadKey = loadKey
        self.openStore = openStore
        self.makeClient = makeClient
        pairings = GatewayPairings(startPairing: startPairing, now: now)
        self.now = now
        self.maxResponseLength = maxResponseLength
        self.onIdle = onIdle
    }

    /// Takes ownership of `fd`.
    public func addClient(fd: Int32) {
        queue.async { [self] in
            SIGPIPESuppression.apply(to: fd)
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            nextClientID += 1
            let id = nextClientID
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            let writer = GatewaySocketWriter(fd: fd, queue: queue) { [weak self] in
                guard let self, let client = clients[id] else { return }
                logger.error("closing a client: it isn't reading")
                remove(client)
            }
            let client = Client(id: id, fd: fd, source: source, writer: writer)
            source.setEventHandler { [weak self] in self?.readAvailable(id: id) }
            source.setCancelHandler { Darwin.close(fd) }
            clients[id] = client
            source.resume()
        }
    }

    private func readAvailable(id: UInt64) {
        guard let client = clients[id] else { return }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        let count = buffer.withUnsafeMutableBytes { Darwin.read(client.fd, $0.baseAddress, $0.count) }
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
            guard clients[id] != nil else { return }
            guard let message = try? GatewayMessage(frame: frame) else {
                reject(client, .malformed, "malformed \(frame.type)")
                return
            }
            handle(message, from: client)
        }
    }

    private func handle(_ message: GatewayMessage, from client: Client) {
        switch message {
        case .hello(let hello):
            guard hello.protocolVersion == GatewayProtocolVersion.current else {
                reject(client, .protocolMismatch, "gateway speaks \(GatewayProtocolVersion.current), app sent \(hello.protocolVersion)")
                return
            }
            client.greeted = true
            let key = currentKey().status
            logger.info("hello from \(hello.clientKind, privacy: .public); key ready=\(key.isReady, privacy: .public)")
            send(.helloAck(GatewayHelloAck(protocolVersion: GatewayProtocolVersion.current, gatewayVersion: GatewayProtocolVersion.gatewayVersion, pid: pid, key: key)), to: client)
        case .request(let request) where client.greeted:
            start(request, for: client)
        default:
            if !client.greeted { reject(client, .helloRequired, "the first frame must be hello") }
        }
    }

    private func start(_ request: GatewayRequest, for client: Client) {
        let key = currentKey()
        guard let identity = key.identity else {
            let reason = switch key.status {
            case .failed(let reason): reason
            case .ready: "the key's identity couldn't be built"
            }
            respond(request.id, .failure(.keyUnavailable(reason: reason)), to: client)
            return
        }
        let store: PairedServerStore
        switch currentStore() {
        case .failure(let error):
            respond(request.id, .failure(error), to: client)
            return
        case .success(let opened):
            store = opened
        }
        let relay = GatewayRelay(identity: identity, store: store, makeClient: makeClient, now: now)
        let pairings = pairings
        let clientID = client.id
        let requestID = request.id
        let call = request.call
        client.calls[requestID]?.cancel()
        client.calls[requestID] = Task { [weak self] in
            // A pairing spans several calls, so GatewayPairings holds it; the relay keeps no state.
            let result = switch call {
            case .pairStart(let start):
                await pairings.start(start, clientID: clientID, identity: identity, store: store)
            case .pairConfirm(let handle, let shortName):
                await pairings.confirm(handle: handle, shortName: shortName, clientID: clientID, store: store)
            case .pairCancel(let handle):
                await pairings.cancel(handle: handle, clientID: clientID)
            default:
                await relay.perform(call)
            }
            guard let self else { return }
            queue.async { self.finish(clientID: clientID, requestID: requestID, result: result) }
        }
    }

    private func finish(clientID: UInt64, requestID: UInt64, result: GatewayResult) {
        guard let client = clients[clientID], client.calls.removeValue(forKey: requestID) != nil else { return }
        respond(requestID, result, to: client)
    }

    private func respond(_ id: UInt64, _ result: GatewayResult, to client: Client) {
        var frame: GatewayFrame
        do {
            frame = try GatewayMessage.response(GatewayResponse(id: id, result: result)).frame()
        } catch {
            logger.error("couldn't encode a response: \(String(describing: error), privacy: .public)")
            guard let fallback = try? GatewayMessage.response(GatewayResponse(id: id, result: .failure(.other("the gateway couldn't encode the response")))).frame() else { return }
            frame = fallback
        }
        let length = 1 + frame.payload.count
        if length > maxResponseLength {
            logger.error("response of \(length, privacy: .public) bytes is over the limit")
            guard let tooLarge = try? GatewayMessage.response(GatewayResponse(id: id, result: .failure(.responseTooLarge(bytes: length)))).frame() else { return }
            frame = tooLarge
        }
        client.writer.enqueue(frame.encoded())
    }

    private func currentKey() -> GatewayLoadedKey {
        if let cachedKey, cachedKey.status.isReady { return cachedKey }
        let key = loadKey()
        cachedKey = key
        return key
    }

    private func currentStore() -> Result<PairedServerStore, GatewayCallError> {
        if let store { return .success(store) }
        let result = openStore()
        if case .success(let opened) = result { store = opened }
        return result
    }

    private func reject(_ client: Client, _ code: GatewayErrorReply.Code, _ message: String) {
        logger.error("closing a client: \(code.rawValue, privacy: .public) \(message, privacy: .public)")
        send(.error(GatewayErrorReply(code: code, message: message)), to: client)
        remove(client)
    }

    private func send(_ message: GatewayMessage, to client: Client) {
        client.writer.enqueue(message.encoded())
    }

    private func remove(_ client: Client) {
        guard clients.removeValue(forKey: client.id) != nil else { return }
        pairings.cancelAll(clientID: client.id)
        client.calls.values.forEach { $0.cancel() }
        client.calls.removeAll()
        client.writer.cancel()
        client.source.cancel()
        if clients.isEmpty {
            logger.info("last client closed")
            onIdle()
        }
    }
}
