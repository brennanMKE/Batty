// BelfryServerCalling.swift

import BelfryClient
import BelfryIdentity
import BelfryProtocol
import Foundation

/// The REST calls the gateway makes on a paired server. `BelfryClient` in
/// production; a fake in tests.
public nonisolated protocol BelfryServerCalling: Sendable {
    func info() async throws -> ServerInfo
    func device() async throws -> DeviceInfo
    func terminals(labels: [String: String]) async throws -> [TerminalInfo]
    func create(_ request: CreateTerminalRequest) async throws -> CreatedTerminal
    func terminate(_ id: String) async throws
    func forget(_ id: String) async throws
    /// Opens a terminal stream; the WebSocket connects in the background.
    func openStream(_ id: String, role: TerminalRole) -> any BelfryStreaming
}

/// A terminal stream: `BelfryStream` in production.
public nonisolated protocol BelfryStreaming: Sendable {
    var frames: AsyncThrowingStream<StreamFrame, any Error> { get }
    func send(_ frame: StreamFrame) async throws
    /// Detaches; the terminal keeps running.
    func close()
}

nonisolated extension BelfryStream: BelfryStreaming {}

nonisolated extension BelfryClient: BelfryServerCalling {
    public func openStream(_ id: String, role: TerminalRole) -> any BelfryStreaming {
        stream(id, role: role)
    }
}

/// One pairing in progress with a server. `BelfryPairing` in production; a
/// fake in tests. The session must stay alive until `confirm` or `cancel`
/// returns: releasing a `BelfryPairing` invalidates its URL session.
public nonisolated protocol GatewayPairingSession: AnyObject, Sendable {
    var serverName: String { get }
    var serverPin: KeyPin { get }
    var code: String { get }
    var expiresAt: Date { get }
    func confirm() async throws -> PairedDevice
    func cancel() async
}

extension BelfryPairing: GatewayPairingSession {}

public typealias BelfryPairingStarter = @Sendable (_ baseURL: URL, _ identity: DeviceIdentity, _ deviceName: String) async throws -> any GatewayPairingSession

/// Builds the client for one call. No token parameter: every request goes out
/// with a nil token provider.
public typealias BelfryClientFactory = @Sendable (_ baseURL: URL, _ serverPin: KeyPin, _ identity: DeviceIdentity) -> any BelfryServerCalling

public nonisolated enum BelfryClients {
    /// No token provider until the account step-up work (#0835).
    public static let live: BelfryClientFactory = { baseURL, serverPin, identity in
        BelfryClient(baseURL: baseURL, serverPin: serverPin, identity: identity, token: nil)
    }

    /// No pairing token until account-bound servers (#0835).
    public static let livePairing: BelfryPairingStarter = { baseURL, identity, deviceName in
        try await BelfryPairing.start(baseURL: baseURL, identity: identity, deviceName: deviceName, token: nil)
    }
}
