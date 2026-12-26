// BelfryServerCalling.swift

import BelfryClient
import BelfryIdentity
import BelfryProtocol
import Foundation
import GatewayProtocol

/// The REST calls the gateway makes on a paired server. `BelfryClient` in
/// production; a fake in tests.
public nonisolated protocol BelfryServerCalling: Sendable {
    func info() async throws -> ServerInfo
    func device() async throws -> DeviceInfo
    func terminals(labels: [String: String]) async throws -> [TerminalInfo]
    func create(_ request: CreateTerminalRequest) async throws -> CreatedTerminal
    func terminate(_ id: String) async throws
    func forget(_ id: String) async throws
    /// Up to `TerminalStatusRequest.maxIDs` terminals' statuses, in the order asked.
    func terminalStatuses(_ ids: [String]) async throws -> [TerminalRecordStatus]
    /// The last `lines` of a terminal's output as plain text, without attaching.
    func textOutput(_ id: String, lines: Int?) async throws -> TerminalOutput
    /// The last `bytes` of a terminal's output, unaltered, without attaching.
    func rawOutput(_ id: String, bytes: Int) async throws -> GatewayRawOutput
    /// Sets a terminal's description, or clears it when nil; returns the server's value.
    func updateDescription(_ id: String, to description: String?) async throws -> String?
    /// Removes `remove`, then adds `add`; returns the terminal's full tag set.
    func updateTags(_ id: String, add: [String], remove: [String]) async throws -> [String]
    /// The run calls throw `RunRefusal` for a refusal with a code.
    func runs() async throws -> RunList
    func run(_ projectID: String) async throws -> RunStatus
    func startRun(_ projectID: String, _ request: RunStartRequest) async throws -> RunStartResponse
    func endRun(_ projectID: String, membersRevision: UInt64, run: String?) async throws -> RunEndResponse
    func addRunMembers(_ projectID: String, terminals: [String]) async throws -> RunStatus
    func putRunArrangement(_ projectID: String, _ put: RunArrangementPut) async throws -> RunArrangementResult
    func restartRunSlot(_ projectID: String, slot: String, _ request: RunRestartRequest) async throws -> RunStatus
    func removeRunSlot(_ projectID: String, slot: String) async throws -> RunStatus
    /// Opens a terminal stream; the WebSocket connects in the background.
    /// With `ifUncontrolled`, a controller attach is refused (4002) while
    /// another client controls the terminal. With `replay`, the stream opens
    /// with a `replayPosition` frame. With `advertisement` (controllers only),
    /// the server may send `clientRequest` frames for its tokens. `name` is the stream's
    /// (`GatewayStreamName`), for a controller; an older server ignores it.
    func openStream(_ id: String, role: TerminalRole, ifUncontrolled: Bool, replay: StreamReplayRequest?, advertisement: ClientAdvertisement?, name: UUID?) -> any BelfryStreaming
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
    /// As `BelfryStreaming.ping()`.
    func ping() async throws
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
    /// Returns with the server's pong. Throws at once when the task is cancelled or the stream
    /// is over, but sets no limit of its own.
    func ping() async throws
    /// Detaches; the terminal keeps running.
    func close()
}

nonisolated extension BelfryStream: BelfryStreaming {}

nonisolated extension BelfryClient: BelfryServerCalling {
    /// Belfry's `terminals(labels:tags:client:)` has defaulted parameters, so it can't witness
    /// the requirement; this calls the filter overload so it can't resolve to itself.
    public func terminals(labels: [String: String]) async throws -> [TerminalInfo] {
        try await terminals(TerminalFilter(labels: labels))
    }

    public func textOutput(_ id: String, lines: Int?) async throws -> TerminalOutput {
        guard case .text(let output) = try await output(id, lines: lines, format: .text) else {
            throw BelfryClientError.invalidResponse
        }
        return output
    }

    public func rawOutput(_ id: String, bytes: Int) async throws -> GatewayRawOutput {
        guard case .raw(let output) = try await output(id, bytes: bytes, format: .raw) else {
            throw BelfryClientError.invalidResponse
        }
        return GatewayRawOutput(bytes: output.bytes, truncated: output.truncated)
    }

    public func openStream(_ id: String, role: TerminalRole, ifUncontrolled: Bool, replay: StreamReplayRequest?, advertisement: ClientAdvertisement?, name: UUID?) -> any BelfryStreaming {
        stream(id, role: role, ifUncontrolled: ifUncontrolled, replay: replay, advertisement: advertisement, stream: name)
    }

    public func openDataLink() async throws -> any BelfryDataLinking {
        try await openDataConnection()
    }
}

/// One PIN pairing in progress with a server: `BelfryPINPairingSession` in
/// production; a fake in tests. It must stay alive until
/// `submit` succeeds or `cancel` returns.
public nonisolated protocol GatewayPINPairingSession: AnyObject, Sendable {
    var serverName: String { get }
    /// The key from the TLS handshake, bound into the PIN exchange, so it is
    /// verified once `submit` returns.
    var serverPin: KeyPin { get }
    var expiresAt: Date { get }
    var triesLeft: Int { get }
    /// How many more PINs the server issues in this window, when it says.
    var pinsLeft: Int? { get }
    /// Throws `GatewayPINPairingFailure` (or a transport or Belfry error). After
    /// `.wrongPIN` or `.newPIN` the same session takes another `submit`.
    func submit(pin: String) async throws -> PairedDevice
    func cancel() async
}

/// No token parameter: pairing never sends one (see `GatewayPairings`). Throws
/// `GatewayPINPairingFailure.notOffered` when the server doesn't offer PIN pairing.
public typealias BelfryPINPairingStarter = @Sendable (_ baseURL: URL, _ identity: DeviceIdentity, _ deviceName: String) async throws -> any GatewayPINPairingSession

/// Batty's copy of Belfry's PIN pairing errors, so `GatewayPairings` and its
/// tests never name Belfry's type.
public nonisolated enum GatewayPINPairingFailure: Error, Equatable, Sendable {
    case wrongPIN(triesLeft: Int)
    case newPIN
    case expired
    case notOpen
    case busy
    case notOffered
    case rateLimited
    case storeFailed
    /// The server claimed success, but its confirmation didn't verify.
    case serverConfirmationFailed
    /// The reply's key differs from the handshake's.
    case serverKeyMismatch
    case http(status: Int, reason: String)
}

/// Builds the client for one call. `token` is nil for a server that isn't bound to an account,
/// so its requests carry no bearer token.
public typealias BelfryClientFactory = @Sendable (_ baseURL: URL, _ serverPin: KeyPin, _ identity: DeviceIdentity, _ token: BelfryTokenProvider?) -> any BelfryServerCalling

public nonisolated enum BelfryClients {
    public static let live: BelfryClientFactory = { baseURL, serverPin, identity, token in
        BelfryClient(baseURL: baseURL, serverPin: serverPin, identity: identity, token: token)
    }

    /// Belfry's `BelfryPINPairing`, with its errors as `GatewayPINPairingFailure`.
    /// Network failures (`URLError`) pass through.
    public static let livePINPairing: BelfryPINPairingStarter = { baseURL, identity, deviceName in
        do {
            return BelfryPINPairingSession(try await BelfryPINPairing.start(baseURL: baseURL, identity: identity, deviceName: deviceName))
        } catch let error as BelfryPINPairingError {
            throw GatewayPINPairingFailure(error)
        }
    }
}

/// Belfry's PIN pairing behind the seam: `submit` throws `GatewayPINPairingFailure`
/// in place of Belfry's error.
nonisolated final class BelfryPINPairingSession: GatewayPINPairingSession {
    private let pairing: BelfryPINPairing

    init(_ pairing: BelfryPINPairing) {
        self.pairing = pairing
    }

    var serverName: String { pairing.serverName }
    var serverPin: KeyPin { pairing.serverPin }
    var expiresAt: Date { pairing.expiresAt }
    var triesLeft: Int { pairing.triesLeft }
    var pinsLeft: Int? { pairing.pinsLeft }

    func submit(pin: String) async throws -> PairedDevice {
        do {
            return try await pairing.submit(pin: pin)
        } catch let error as BelfryPINPairingError {
            throw GatewayPINPairingFailure(error)
        }
    }

    func cancel() async {
        await pairing.cancel()
    }
}

extension GatewayPINPairingFailure {
    public nonisolated init(_ error: BelfryPINPairingError) {
        switch error {
        case .wrongPIN(let triesLeft): self = .wrongPIN(triesLeft: triesLeft)
        case .newPIN: self = .newPIN
        case .expired: self = .expired
        case .notOpen: self = .notOpen
        case .busy: self = .busy
        case .notOffered: self = .notOffered
        case .rateLimited: self = .rateLimited
        case .storeFailed: self = .storeFailed
        case .serverConfirmationFailed: self = .serverConfirmationFailed
        case .serverKeyMismatch: self = .serverKeyMismatch
        case .http(let status, let reason): self = .http(status: status, reason: reason)
        }
    }
}
