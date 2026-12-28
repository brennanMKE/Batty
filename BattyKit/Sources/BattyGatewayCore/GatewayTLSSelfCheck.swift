// GatewayTLSSelfCheck.swift

import BelfryIdentity
import Foundation
import Network
import Security

/// `BattyGateway --self-check`: proves the device key can sign and can do
/// mutual TLS as both client and server, in this process with its own
/// signature and hardened runtime (the Secure Enclave path is the one in
/// doubt). Loopback only, which Local Network privacy doesn't cover.
public nonisolated enum GatewayTLSSelfCheck {
    public struct Result: Sendable, Equatable {
        public var pin: String
        public var sign: Bool
        public var tlsAsClient: String
        public var tlsAsServer: String

        public var passed: Bool { sign && tlsAsClient == "ok" && tlsAsServer == "ok" }
    }

    public enum Failure: Error, CustomStringConvertible {
        case listener(String)
        case connection(String)
        case peerPin(expected: String, saw: String?)
        case timedOut

        public var description: String {
            switch self {
            case .listener(let reason): "listener: \(reason)"
            case .connection(let reason): "connection: \(reason)"
            case .peerPin(let expected, let saw): "peer pin \(saw ?? "missing"), expected \(expected)"
            case .timedOut: "timed out"
            }
        }
    }

    public static func run(identity: DeviceIdentity, bound: TimeInterval = 10) async -> Result {
        await run(identity: identity, bound: bound, onListening: { _ in })
    }

    /// `onListening` gets each handshake's port while its listener is up, before the client connects.
    static func run(identity: DeviceIdentity, bound: TimeInterval, onListening: @escaping @Sendable (UInt16) -> Void) async -> Result {
        let sign = signAndVerify(identity.privateKey)
        let asClient: String
        let asServer: String
        do {
            let server = try DeviceIdentity.ephemeral(name: "Batty self-check server")
            try await handshake(server: server, client: identity, bound: bound, onListening: onListening)
            asClient = "ok"
        } catch {
            asClient = "\(error)"
        }
        do {
            let client = try DeviceIdentity.ephemeral(name: "Batty self-check client")
            try await handshake(server: identity, client: client, bound: bound, onListening: onListening)
            asServer = "ok"
        } catch {
            asServer = "\(error)"
        }
        return Result(pin: identity.pin.hex, sign: sign, tlsAsClient: asClient, tlsAsServer: asServer)
    }

    static func signAndVerify(_ key: SecKey) -> Bool {
        let message = Data("Batty gateway self-check".utf8)
        let algorithm = SecKeyAlgorithm.ecdsaSignatureMessageX962SHA256
        guard let publicKey = SecKeyCopyPublicKey(key),
              let signature = SecKeyCreateSignature(key, algorithm, message as CFData, nil) else { return false }
        return SecKeyVerifySignature(publicKey, algorithm, message as CFData, signature, nil)
    }

    /// Passes when both ends reach `.ready` and each saw the other's pin. The
    /// listener is on 127.0.0.1 itself: on every address (`::`), macOS can pick a
    /// port that another program holds on 127.0.0.1, and that one gets the client.
    static func handshake(server: DeviceIdentity, client: DeviceIdentity, bound: TimeInterval, onListening: @escaping @Sendable (UInt16) -> Void) async throws {
        let queue = DispatchQueue(label: "co.sstools.Batty.GatewayTLSSelfCheck")
        let state = HandshakeState()
        let listener: NWListener
        do {
            let local = parameters(identity: server, expectedPeer: client.pin, state: state, side: .server)
            local.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            listener = try NWListener(using: local)
        } catch {
            throw Failure.listener("\(error)")
        }
        defer {
            listener.cancel()
            state.cancelAll()
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            state.begin(continuation)
            queue.asyncAfter(deadline: .now() + bound) { state.finish(.failure(Failure.timedOut)) }
            listener.newConnectionHandler = { connection in
                state.track(connection)
                connection.stateUpdateHandler = { update in
                    switch update {
                    case .ready: state.ready(.server)
                    case .failed(let error), .waiting(let error): state.finish(.failure(Failure.connection("server: \(error)")))
                    default: break
                    }
                }
                connection.start(queue: queue)
            }
            listener.stateUpdateHandler = { update in
                switch update {
                case .ready:
                    guard let port = listener.port else {
                        state.finish(.failure(Failure.listener("no port")))
                        return
                    }
                    onListening(port.rawValue)
                    let connection = NWConnection(host: "127.0.0.1", port: port, using: parameters(identity: client, expectedPeer: server.pin, state: state, side: .client))
                    state.track(connection)
                    connection.stateUpdateHandler = { update in
                        switch update {
                        case .ready: state.ready(.client)
                        case .failed(let error), .waiting(let error): state.finish(.failure(Failure.connection("client: \(error)")))
                        default: break
                        }
                    }
                    connection.start(queue: queue)
                case .failed(let error), .waiting(let error):
                    state.finish(.failure(Failure.listener("\(error)")))
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    enum Side { case client, server }

    private static func parameters(identity: DeviceIdentity, expectedPeer: KeyPin, state: HandshakeState, side: Side) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv13)
        sec_protocol_options_set_peer_authentication_required(options, true)
        if let local = sec_identity_create(identity.secIdentity) {
            sec_protocol_options_set_local_identity(options, local)
        }
        let verifyQueue = DispatchQueue(label: "co.sstools.Batty.GatewayTLSSelfCheck.verify")
        sec_protocol_options_set_verify_block(options, { _, trust, complete in
            let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
            let leaf = (SecTrustCopyCertificateChain(secTrust) as? [SecCertificate])?.first
            let pin = leaf.flatMap { try? KeyPin(certificateDER: SecCertificateCopyData($0) as Data) }
            guard pin == expectedPeer else {
                state.finish(.failure(Failure.peerPin(expected: expectedPeer.hex, saw: pin?.hex)))
                complete(false)
                return
            }
            state.sawPeer(side)
            complete(true)
        }, verifyQueue)
        return NWParameters(tls: tls)
    }
}

nonisolated final class HandshakeState: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, any Error>?
    private var finished = false
    private var readySides: Set<String> = []
    private var verifiedSides: Set<String> = []
    private var connections: [NWConnection] = []

    func begin(_ continuation: CheckedContinuation<Void, any Error>) {
        lock.withLock { self.continuation = continuation }
    }

    func track(_ connection: NWConnection) {
        lock.withLock { connections.append(connection) }
    }

    func sawPeer(_ side: GatewayTLSSelfCheck.Side) {
        lock.withLock { _ = verifiedSides.insert("\(side)") }
        check()
    }

    func ready(_ side: GatewayTLSSelfCheck.Side) {
        lock.withLock { _ = readySides.insert("\(side)") }
        check()
    }

    private func check() {
        let done = lock.withLock { readySides.count == 2 && verifiedSides.count == 2 }
        if done { finish(.success(())) }
    }

    func finish(_ result: Result<Void, any Error>) {
        let continuation: CheckedContinuation<Void, any Error>? = lock.withLock {
            guard !finished else { return nil }
            finished = true
            defer { self.continuation = nil }
            return self.continuation
        }
        continuation?.resume(with: result)
    }

    func cancelAll() {
        let all = lock.withLock { connections }
        all.forEach { $0.cancel() }
    }
}
