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
    /// The last `lines` of a terminal's output as plain text, without attaching.
    func textOutput(_ id: String, lines: Int?) async throws -> TerminalOutput
    /// Opens a terminal stream; the WebSocket connects in the background.
    /// With `ifUncontrolled`, a controller attach is refused (4002) while
    /// another client controls the terminal. With `replay`, the stream opens
    /// with a `replayPosition` frame.
    func openStream(_ id: String, role: TerminalRole, ifUncontrolled: Bool, replay: StreamReplayRequest?) -> any BelfryStreaming
    /// Opens a new `/v1/connect` data connection and waits for the server's
    /// `hello`. Not Belfry's `openDataConnection()`: same job, another type.
    func openDataLink() async throws -> any BelfryDataLinking
}

/// One data connection to a server: `BelfryDataConnection` in production.
public nonisolated protocol BelfryDataLinking: Sendable {
    var epoch: String { get }
    var limits: DataLimits { get }
    /// Throws `BelfryDataError.refused` when the server refuses, and
    /// `.disconnected` when the connection ends first.
    func open(_ open: DataOpen) async throws -> any BelfryDataSubscribing
    /// Whether the server's `hello` offers this device `open`'s service and major version.
    func offers(_ open: DataOpen) -> Bool
    /// Returns once the connection has ended, with why.
    func ended() async -> BelfryDataConnectionEnd
    func close()
}

/// One subscription on a data connection, with raw JSON payloads:
/// `BelfryDataSubscription<Data>` in production.
public nonisolated protocol BelfryDataSubscribing: Sendable {
    var opened: DataOpened { get }
    var updates: AsyncThrowingStream<BelfryDataUpdate<Data>, any Error> { get }
    func pause() async
    func resume() async
    func close() async
    func request(_ request: DataRequest) async throws -> JSONValue
}

nonisolated extension BelfryDataConnection: BelfryDataLinking {
    public func open(_ open: DataOpen) async throws -> any BelfryDataSubscribing {
        try await subscribe(open)
    }

    public func offers(_ open: DataOpen) -> Bool {
        capabilities.contains { $0.name == open.service && $0.major == open.version }
    }
}

nonisolated extension BelfryDataSubscription: BelfryDataSubscribing where Value == Data {}

/// A terminal stream: `BelfryStream` in production.
public nonisolated protocol BelfryStreaming: Sendable {
    var frames: AsyncThrowingStream<StreamFrame, any Error> { get }
    func send(_ frame: StreamFrame) async throws
    /// Detaches; the terminal keeps running.
    func close()
}

nonisolated extension BelfryStream: BelfryStreaming {}

nonisolated extension BelfryClient: BelfryServerCalling {
    public func textOutput(_ id: String, lines: Int?) async throws -> TerminalOutput {
        guard case .text(let output) = try await output(id, lines: lines, format: .text) else {
            throw BelfryClientError.invalidResponse
        }
        return output
    }

    public func openStream(_ id: String, role: TerminalRole, ifUncontrolled: Bool, replay: StreamReplayRequest?) -> any BelfryStreaming {
        stream(id, role: role, ifUncontrolled: ifUncontrolled, replay: replay)
    }

    public func openDataLink() async throws -> any BelfryDataLinking {
        try await openDataConnection()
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

/// No token parameter: pairing never sends one (see `GatewayPairings`).
public typealias BelfryPairingStarter = @Sendable (_ baseURL: URL, _ identity: DeviceIdentity, _ deviceName: String) async throws -> any GatewayPairingSession

/// Builds the client for one call. `token` is nil for a server that isn't bound to an account,
/// so its requests carry no bearer token.
public typealias BelfryClientFactory = @Sendable (_ baseURL: URL, _ serverPin: KeyPin, _ identity: DeviceIdentity, _ token: BelfryTokenProvider?) -> any BelfryServerCalling

public nonisolated enum BelfryClients {
    public static let live: BelfryClientFactory = { baseURL, serverPin, identity, token in
        BelfryClient(baseURL: baseURL, serverPin: serverPin, identity: identity, token: token)
    }

    public static let livePairing: BelfryPairingStarter = { baseURL, identity, deviceName in
        try await BelfryPairing.start(baseURL: baseURL, identity: identity, deviceName: deviceName, token: nil)
    }
}
