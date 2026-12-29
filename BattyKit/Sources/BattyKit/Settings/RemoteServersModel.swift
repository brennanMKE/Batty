// RemoteServersModel.swift

import BattyChannelCore
import BattyServe
import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import Observation

protocol GatewayCalling: Sendable {
    func call(_ call: GatewayCall) async throws(GatewayCallError) -> GatewayReply
    /// Whether the helper passes a start's `requestID` on to the server. Nil while none is connected.
    func passesStartIDs() async -> Bool?
    /// Whether the helper passes on that a server left a command untyped. False while none is connected.
    func passesInputNotTyped() async -> Bool
    /// Whether the helper passes a restart's `requestID` and `replaces` on. Nil while none is connected.
    func passesRestartGuards() async -> Bool?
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

    /// What a row offers for its server's account: nothing for a server that isn't bound.
    enum SignInControls: Equatable {
        case none
        case signIn
        case signedIn(displayName: String?)
    }

    private(set) var servers: [Row] = []
    private(set) var loadError: String?
    /// Whether `servers` is a loaded list, so an empty one means that none is paired.
    private(set) var hasLoaded = false
    private(set) var isLoading = false
    private(set) var checkResults: [String: CheckResult] = [:]
    /// The server quick remote creates prefer; device state, never synced.
    private(set) var defaultPin: String?
    /// Pin → what this Mac may do there, from the last `.device` call.
    private(set) var access: [String: RemoteServerAccess] = [:]
    /// Pin → the server's usage for this Mac, from the same call.
    private(set) var usage: [String: TerminalUsage] = [:]
    /// Pin → why the last `.device` call failed.
    private(set) var accessErrors: [String: String] = [:]

    @ObservationIgnored private let calls: any GatewayCalling
    @ObservationIgnored private let pairing: any RemoteServerPairingStarting
    @ObservationIgnored let variant: ServiceNames.Variant
    @ObservationIgnored let localHostName: String
    @ObservationIgnored private let directory: RemoteServerDirectory
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored let signIn: AccountSignInStore
    @ObservationIgnored private let tailscaleInstalled: () -> Bool
    @ObservationIgnored private let onProgramPolicyChange: @MainActor (String, RemoteProgramRequestPolicy) -> Void

    init(
        calls: any GatewayCalling = GatewayClient.shared,
        pairing: any RemoteServerPairingStarting = UnavailableRemoteServerPairing(),
        variant: ServiceNames.Variant = ServiceNames.Variant(bundleIdentifier: Bundle.main.bundleIdentifier) ?? .prod,
        localHostName: String? = nil,
        directory: RemoteServerDirectory = .shared,
        defaults: UserDefaults = .standard,
        signIn: AccountSignInStore = .shared,
        tailscaleInstalled: @escaping () -> Bool = { TailscaleExecutableLocator.locate() != nil },
        onProgramPolicyChange: @escaping @MainActor (String, RemoteProgramRequestPolicy) -> Void = { _, _ in }
    ) {
        self.onProgramPolicyChange = onProgramPolicyChange
        self.signIn = signIn
        self.tailscaleInstalled = tailscaleInstalled
        self.directory = directory
        self.defaults = defaults
        self.defaultPin = RemoteCreateMemory.defaultServerPin(defaults)
        self.calls = calls
        self.pairing = pairing
        self.variant = variant
        self.localHostName = localHostName ?? ServerShortName.thisMacName()
    }

    /// Under Paired Servers while the list is empty. Never invites to pair before the list has
    /// loaded; an error has its own line.
    var emptyCaption: String? {
        guard servers.isEmpty else { return nil }
        if hasLoaded { return "No paired servers. Add one with its address; it must have pairing open." }
        return loadError == nil ? "Paired servers appear here once the background helper is connected." : nil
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
            hasLoaded = true
            directory.replace(with: list)
            RemoteCreateMemory.mirrorDefault(from: list, defaults: defaults)
            publishDefault()
        } catch {
            loadError = Self.message(for: error, call: .servers, serverName: RemoteTerminalError.genericServerName)
        }
    }

    /// Asks each paired server what this Mac may do there and how many
    /// terminals it has, all at once. Runs after `reload` while the section is open.
    func loadAccess() async {
        let rows = servers
        let calls = calls
        let results = await withTaskGroup(of: (String, String, Result<DeviceInfo, GatewayCallError>).self) { group in
            for row in rows {
                group.addTask {
                    do throws(GatewayCallError) {
                        guard case .device(let info) = try await calls.call(.device(GatewayServerTarget(pin: row.pin))) else {
                            return (row.pin, row.shortName, .failure(.other("unexpected reply")))
                        }
                        return (row.pin, row.shortName, .success(info))
                    } catch {
                        return (row.pin, row.shortName, .failure(error))
                    }
                }
            }
            var collected: [(String, String, Result<DeviceInfo, GatewayCallError>)] = []
            for await result in group { collected.append(result) }
            return collected
        }
        var access = access, usage = usage, errors = accessErrors
        for (pin, name, result) in results {
            switch result {
            case .success(let info):
                let granted = RemoteServerAccess(server: nil, device: info)
                access[pin] = granted
                usage[pin] = info.usage
                errors[pin] = nil
                directory.noteAccess(pin: pin, access: granted)
            case .failure(let error):
                access[pin] = nil
                usage[pin] = nil
                errors[pin] = Self.message(for: error, call: .device(GatewayServerTarget(pin: pin)), serverName: name, hint: hint(pin: pin))
            }
        }
        if self.access != access { self.access = access }
        if self.usage != usage { self.usage = usage }
        if accessErrors != errors { accessErrors = errors }
    }

    /// The access line for a row: one fact per item, or why it couldn't be read.
    func accessLine(pin: String) -> String? {
        if let error = accessErrors[pin] { return error }
        guard let lines = access[pin]?.settingsLines, !lines.isEmpty else { return nil }
        return lines.joined(separator: " · ")
    }

    /// The account the row's server is bound to, from its stored details.
    func account(pin: String) -> AccountRequirements? {
        servers.first { $0.pin == pin }?.details?.account
    }

    func signInControls(pin: String) -> SignInControls {
        guard let account = account(pin: pin) else { return .none }
        switch signIn.state(for: account) {
        case .signedIn(let name, _): return .signedIn(displayName: name)
        case .signedOut, .signingIn, .failed: return .signIn
        }
    }

    /// "Sign-in required" while signed out, "Signed in as …" while signed in, or why the last
    /// sign-in failed; nil for a server that isn't bound.
    func signInLine(pin: String) -> String? {
        guard let account = account(pin: pin) else { return nil }
        switch signIn.state(for: account) {
        case .signedOut:
            return String(localized: "Sign-in required", comment: "Settings: a paired server is bound to an account and needs a sign-in")
        case .signingIn:
            return String(localized: "Signing in\u{2026}", comment: "Settings: a sign-in to a paired server's account is in progress")
        case .signedIn(let name?, _):
            return String(localized: "Signed in as \(name)", comment: "Settings: the account this Mac signed in to for a paired server")
        case .signedIn(nil, _):
            return String(localized: "Signed in", comment: "Settings: this Mac signed in to a paired server's account")
        case .failed(let message):
            return message
        }
    }

    /// Sign In… on a row: shows the issuer's sign-in page. Call from the button's action.
    func signIn(pin: String) async {
        guard let account = account(pin: pin) else { return }
        if await signIn.signIn(account: account, serverName: shortName(pin: pin), recent: false) {
            await loadAccess()
        }
    }

    func signOut(pin: String) async {
        guard let account = account(pin: pin) else { return }
        await signIn.signOut(account: account)
    }

    /// "gordon: 3 of 16 agent terminals, 5 of 32 total"
    nonisolated static func usageLine(name: String, usage: TerminalUsage) -> String {
        String(localized: "\(name): \(usage.agentActive) of \(usage.agentLimit) agent terminals, \(usage.active) of \(usage.activeLimit) total",
               comment: "Settings › Paired Servers: a server's terminal usage for this Mac")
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
            return Self.message(for: error, call: .rename(pin: pin, shortName: name), serverName: name)
        }
        await reload()
        return nil
    }

    func remove(pin: String) async {
        do {
            _ = try await calls.call(.remove(pin: pin))
            checkResults[pin] = nil
            RemoteHostRequestPolicyStore.removeAll(pin: pin, defaults: defaults)
            linkPolicyChanges.removeValue(forKey: pin)
            programPolicyChanges.removeValue(forKey: pin)
        } catch {
            loadError = Self.message(for: error, call: .remove(pin: pin), serverName: shortName(pin: pin))
            return
        }
        await reload()
    }

    /// Makes `pin` the default in the shared Belfry client store, for every client on this
    /// Mac, or clears it when nil; the app's pin mirrors it once the gateway has saved it.
    func setDefault(pin: String?) async {
        do {
            _ = try await calls.call(.setDefault(pin: pin))
        } catch {
            loadError = Self.message(for: error, call: .setDefault(pin: pin), serverName: pin.map(shortName(pin:)) ?? RemoteTerminalError.genericServerName)
            return
        }
        RemoteCreateMemory.setDefaultServerPin(pin, defaults: defaults)
        publishDefault()
        await reload()
    }

    /// Set links, so the picker redraws; reads fall back to the store.
    private(set) var linkPolicyChanges: [String: RemoteHostRequestPolicy] = [:]

    /// What Batty does with links programs on server `pin` open.
    func linkPolicy(pin: String) -> RemoteHostRequestPolicy {
        linkPolicyChanges[pin] ?? RemoteHostRequestPolicyStore.policy(.openLink, pin: pin, defaults: defaults)
    }

    /// Event-origin only (the Settings picker).
    func setLinkPolicy(_ policy: RemoteHostRequestPolicy, pin: String) {
        RemoteHostRequestPolicyStore.setPolicy(policy, kind: .openLink, pin: pin, defaults: defaults)
        if linkPolicyChanges[pin] != policy { linkPolicyChanges[pin] = policy }
    }

    /// Whether the server can ask this Mac to open links (Belfry `open/1`).
    nonisolated static func offersLinkRequests(_ row: Row) -> Bool {
        row.details?.capabilities?.contains(ServerCapability.openLink) ?? false
    }

    /// Set policies, so the picker redraws; reads fall back to the store.
    private(set) var programPolicyChanges: [String: RemoteProgramRequestPolicy] = [:]

    /// What Batty does with requests from programs on server `pin`.
    func programPolicy(pin: String) -> RemoteProgramRequestPolicy {
        programPolicyChanges[pin] ?? RemoteHostRequestPolicyStore.programPolicy(pin: pin, defaults: defaults)
    }

    /// Call from the picker's setter only.
    func setProgramPolicy(_ policy: RemoteProgramRequestPolicy, pin: String) {
        RemoteHostRequestPolicyStore.setProgramPolicy(policy, pin: pin, defaults: defaults)
        if programPolicyChanges[pin] != policy { programPolicyChanges[pin] = policy }
        onProgramPolicyChange(pin, policy)
    }

    /// Whether programs on the server can send this Batty requests: the server must pass them on
    /// (`client.requests`; it never lists `batty/1` itself) and this Batty must take them, or the
    /// setting would do nothing.
    nonisolated static func offersProgramRequests(
        _ row: Row, accepted: [String] = RemoteTerminalBridge.controllerAdvertisement.accepts
    ) -> Bool {
        accepted.contains(ChannelLimits.token) && row.details?.capabilities?.contains(ServerCapability.clientRequests) ?? false
    }

    private func publishDefault() {
        let stored = RemoteCreateMemory.defaultServerPin(defaults)
        if defaultPin != stored { defaultPin = stored }
    }

    /// With one server it is the default implicitly, so nothing shows.
    nonisolated static func defaultControls(rowPin: String, defaultPin: String?, serverCount: Int) -> DefaultControls {
        guard serverCount > 1 else { return .none }
        return rowPin == defaultPin ? .clearDefault : .makeDefault
    }

    func check(pin: String) async {
        let call = GatewayCall.info(GatewayServerTarget(pin: pin))
        do {
            let reply = try await calls.call(call)
            if case .info(let info) = reply {
                checkResults[pin] = .ok("Reachable: \(info.name), Belfry \(info.serverVersion)")
                await reload()
            } else {
                checkResults[pin] = .failed("The background helper sent an unexpected reply.")
            }
        } catch {
            checkResults[pin] = .failed(Self.message(for: error, call: call, serverName: shortName(pin: pin), hint: hint(pin: pin)))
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
        let typedRaw = draft.deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let deviceName = typedRaw.isEmpty ? GatewayPairStart.defaultDeviceName(localHostName: localHostName) : GatewayPairStart.cleanedDeviceName(typedRaw)
        if deviceName.isEmpty { return Self.unshowableDeviceNameMessage }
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

    static let unshowableDeviceNameMessage = "This Mac's name has no characters a server can show. Type a different name."
    static let invalidNameMessage = "Use 1 to 32 lowercase letters, digits and hyphens, starting and ending with a letter or digit."

    static func takenMessage(_ name: String) -> String {
        "Another server is already called \(name)."
    }

    nonisolated static func hostLine(_ address: GatewayServerAddress) -> String {
        let host = address.host.contains(":") ? "[\(address.host)]" : address.host
        return "\(host):\(address.port)"
    }

    private func shortName(pin: String) -> String {
        servers.first { $0.pin == pin }?.shortName ?? RemoteTerminalError.genericServerName
    }

    static func message(for error: GatewayCallError, call: GatewayCall, serverName: String, hint: RemoteLocalNetworkHint? = nil) -> String {
        RemoteTerminalError(error, operation: RemoteOperation(call), serverName: serverName).explaining(hint, serverName: serverName).message
    }

    private func hint(pin: String) -> RemoteLocalNetworkHint? {
        RemoteLocalNetworkHint.forServer(pin: pin, directory: directory, tailscaleInstalled: tailscaleInstalled)
    }
}
