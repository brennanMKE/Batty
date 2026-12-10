// RemoteServersModel.swift

import BattyXPCCore
import Foundation
import GatewayProtocol
import Observation
import SystemConfiguration

protocol GatewayCalling: Sendable {
    func call(_ call: GatewayCall) async throws(GatewayCallError) -> GatewayReply
}

extension GatewayClient: GatewayCalling {}

nonisolated struct RemoteServerPairingRequest: Sendable, Equatable {
    var shortName: String?
    var address: GatewayServerAddress
    /// What the server's user sees this Mac called.
    var deviceName: String
    /// Pin → the name each paired server shows, so a suggested name is unique.
    var knownNames: [String: String] = [:]
}

nonisolated enum RemoteServerPairingOutcome: Sendable, Equatable {
    case paired
    case cancelled
    case failed(String)
    case unavailable
}

/// Where Add Server… hands off to pairing (#0831).
@MainActor
protocol RemoteServerPairingStarting {
    func startPairing(_ request: RemoteServerPairingRequest) async -> RemoteServerPairingOutcome
}

/// Until pairing exists, Add Server… says so.
struct UnavailableRemoteServerPairing: RemoteServerPairingStarting {
    func startPairing(_ request: RemoteServerPairingRequest) async -> RemoteServerPairingOutcome {
        .unavailable
    }
}

/// The Paired Servers list in Settings › Advanced › Remote Terminals. Every
/// change goes through the gateway; nothing here opens a Belfry connection.
@MainActor
@Observable
final class RemoteServersModel {
    struct Row: Equatable, Identifiable {
        var pin: String
        var shortName: String
        var hostLine: String?
        var lastConnectedAt: Date?
        var advertisedName: String
        var details: GatewayServerDetails? = nil
        var id: String { pin }
    }

    enum CheckResult: Equatable {
        case ok(String)
        case failed(String)
    }

    enum DefaultControls: Equatable {
        case none, makeDefault, clearDefault
    }

    private(set) var servers: [Row] = []
    private(set) var loadError: String?
    private(set) var isLoading = false
    private(set) var checkResults: [String: CheckResult] = [:]
    /// The server quick remote creates prefer; device state, never synced.
    private(set) var defaultPin: String?

    @ObservationIgnored private let calls: any GatewayCalling
    @ObservationIgnored private let pairing: any RemoteServerPairingStarting
    @ObservationIgnored let variant: ServiceNames.Variant
    @ObservationIgnored let localHostName: String
    @ObservationIgnored private let directory: RemoteServerDirectory
    @ObservationIgnored private let defaults: UserDefaults

    init(
        calls: any GatewayCalling = GatewayClient.shared,
        pairing: any RemoteServerPairingStarting = UnavailableRemoteServerPairing(),
        variant: ServiceNames.Variant = ServiceNames.Variant(bundleIdentifier: Bundle.main.bundleIdentifier) ?? .prod,
        localHostName: String? = nil,
        directory: RemoteServerDirectory = .shared,
        defaults: UserDefaults = .standard
    ) {
        self.directory = directory
        self.defaults = defaults
        self.defaultPin = RemoteCreateMemory.defaultServerPin(defaults)
        self.calls = calls
        self.pairing = pairing
        self.variant = variant
        self.localHostName = localHostName ?? Self.thisMacName()
    }

    var defaultPort: UInt16 { RemoteServerDefaults.apiPort(for: variant) }

    var takenNames: [String] { servers.map(\.shortName) }

    func reload() async {
        isLoading = true
        defer { isLoading = false }
        do {
            guard case .servers(let list) = try await calls.call(.servers) else {
                loadError = "The background helper sent an unexpected reply."
                return
            }
            let names = ServerShortName.displayNames(for: list, localHostName: localHostName, betaPort: RemoteServerDefaults.betaAPIPort)
            servers = list.map { server in
                Row(
                    pin: server.pin,
                    shortName: names[server.pin] ?? server.name,
                    hostLine: (server.lastWorkingAddress ?? server.addresses.first).map(Self.hostLine),
                    lastConnectedAt: server.lastConnectedAt,
                    advertisedName: server.name,
                    details: server.details
                )
            }
            loadError = nil
            directory.replace(with: list)
        } catch {
            loadError = Self.message(for: error)
        }
    }

    /// Returns the line to show in the sheet, or nil when renamed.
    func rename(pin: String, to text: String) async -> String? {
        let name = text.trimmingCharacters(in: .whitespaces).lowercased()
        guard ServerShortName.isValid(name) else { return Self.invalidNameMessage }
        if servers.contains(where: { $0.pin != pin && $0.shortName.lowercased() == name }) {
            return Self.takenMessage(name)
        }
        do {
            _ = try await calls.call(.rename(pin: pin, shortName: name))
        } catch {
            return Self.message(for: error)
        }
        await reload()
        return nil
    }

    func remove(pin: String) async {
        do {
            _ = try await calls.call(.remove(pin: pin))
            checkResults[pin] = nil
            if defaultPin == pin { setDefault(pin: nil) }
        } catch {
            loadError = Self.message(for: error)
            return
        }
        await reload()
    }

    func setDefault(pin: String?) {
        RemoteCreateMemory.setDefaultServerPin(pin, defaults: defaults)
        let stored = RemoteCreateMemory.defaultServerPin(defaults)
        if defaultPin != stored { defaultPin = stored }
    }

    /// With one server it is the default implicitly, so nothing shows.
    nonisolated static func defaultControls(rowPin: String, defaultPin: String?, serverCount: Int) -> DefaultControls {
        guard serverCount > 1 else { return .none }
        return rowPin == defaultPin ? .clearDefault : .makeDefault
    }

    func check(pin: String) async {
        do {
            let reply = try await calls.call(.info(GatewayServerTarget(pin: pin)))
            if case .info(let info) = reply {
                checkResults[pin] = .ok("Reachable: \(info.name), Belfry \(info.serverVersion)")
                await reload()
            } else {
                checkResults[pin] = .failed("The background helper sent an unexpected reply.")
            }
        } catch {
            checkResults[pin] = .failed(Self.message(for: error))
        }
    }

    /// Returns the line to show in the sheet, or nil when the server was paired.
    func addServer(_ draft: RemoteServerDraft) async -> String? {
        let address: GatewayServerAddress
        switch draft.parsedAddress() {
        case .success(let parsed): address = parsed
        case .failure(.emptyHost): return "Enter the server's address."
        case .failure(.invalidHost): return "That address isn't valid."
        case .failure(.invalidPort): return "Enter a port from 1 to 65535."
        }
        let typed = draft.shortName.trimmingCharacters(in: .whitespaces).lowercased()
        var shortName: String?
        if !typed.isEmpty {
            guard ServerShortName.isValid(typed) else { return Self.invalidNameMessage }
            if servers.contains(where: { $0.shortName.lowercased() == typed }) { return Self.takenMessage(typed) }
            shortName = typed
        }
        let typedDevice = draft.deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let deviceName = typedDevice.isEmpty ? String(localHostName.prefix(64)) : typedDevice
        guard (1...64).contains(deviceName.count) else { return "This Mac's name must be 1 to 64 characters." }
        let known = Dictionary(servers.map { ($0.pin, $0.shortName) }, uniquingKeysWith: { first, _ in first })
        switch await pairing.startPairing(RemoteServerPairingRequest(shortName: shortName, address: address, deviceName: deviceName, knownNames: known)) {
        case .paired:
            await reload()
            return nil
        case .cancelled:
            return nil
        case .failed(let message):
            return message
        case .unavailable:
            return "Pairing with a server isn't available in this build yet."
        }
    }

    static let invalidNameMessage = "Use 1 to 32 lowercase letters, digits and hyphens, starting and ending with a letter or digit."

    static func takenMessage(_ name: String) -> String {
        "Another server is already called \(name)."
    }

    static func hostLine(_ address: GatewayServerAddress) -> String {
        let host = address.host.contains(":") ? "[\(address.host)]" : address.host
        return "\(host):\(address.port)"
    }

    // A plain fallback until #0829 provides the one mapping for gateway errors.
    static func message(for error: GatewayCallError) -> String {
        switch error {
        case .gatewayUnavailable: "The background helper isn't connected."
        case .transport(_, _, let message): "Not reachable (\(message))"
        case .belfry(.http(_, let message)): "The server refused: \(message)"
        case .belfry(.protocolMismatch): "The server's Belfry version doesn't match this Mac's."
        case .belfry(.unauthorized): "The server needs you to sign in again."
        case .belfry(let other): String(describing: other)
        case .pairing: "Pairing with the server didn't finish."
        case .keyUnavailable(let reason): "This Mac's key couldn't be read: \(reason)"
        case .storeUnreadable(let reason), .storeUnwritable(let reason): reason
        case .notPaired: "This server isn't paired."
        case .noAddress: "No address is recorded for this server."
        case .nameTaken(let name): takenMessage(name)
        case .invalidName: invalidNameMessage
        case .responseTooLarge: "The server's reply was too large."
        case .dataRequestFailed(let error): "The server couldn't answer: \(error.code.rawValue)"
        case .dataSubscriptionNotLive: "The server isn't connected right now."
        case .other(let message): message
        }
    }

    /// The computer name from System Settings › General › Sharing; no DNS lookup.
    static func thisMacName() -> String {
        if let name = SCDynamicStoreCopyComputerName(nil, nil) as String? { return name }
        return String(ProcessInfo.processInfo.hostName.split(separator: ".").first ?? "")
    }
}
