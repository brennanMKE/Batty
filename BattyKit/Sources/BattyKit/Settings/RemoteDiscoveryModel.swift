// RemoteDiscoveryModel.swift

import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import Observation

/// Found Nearby and On Your Tailnet in Settings › Advanced › Remote Terminals.
/// Nothing looks for servers until the user presses Find Nearby once
/// (#0674): after that, both run while the section is on screen with the
/// remote terminals gate on, and stop when it closes.
@MainActor
@Observable
final class RemoteDiscoveryModel {
    struct Candidate: Equatable, Identifiable {
        enum Status: Equatable {
            case addable
            case incompatible(String)
            /// Already paired: shown as a hint on its row, not in the list.
            case paired
        }

        var id: String
        var title: String
        var hostLine: String
        var status: Status
        var server: GatewayDiscoveredServer
    }

    /// Bonjour services by id, as the gateway reported them.
    private(set) var nearbyFound: [String: GatewayDiscoveredServer] = [:]
    private(set) var tailnetFound: [GatewayDiscoveredServer] = []
    /// The single line shown instead of tailnet peers: not installed, not running, none found.
    private(set) var tailnetLine: String?
    private(set) var browseFailure: String?
    /// The user pressed Find Nearby, now or in an earlier session.
    private(set) var wantsBrowse: Bool
    /// Bumped by each press, so the browse and tailnet tasks start again.
    private(set) var run = 0
    private(set) var isRefreshingTailnet = false

    @ObservationIgnored private let hub: any RemoteDiscoverySubscribing
    @ObservationIgnored private let tailnet: RemoteTailnetDiscovery
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let flags: FeatureFlags
    @ObservationIgnored let variant: ServiceNames.Variant

    init(
        hub: any RemoteDiscoverySubscribing = RemoteDiscoveryHub.shared,
        tailnet: RemoteTailnetDiscovery = .make(),
        defaults: UserDefaults = .standard,
        flags: FeatureFlags,
        variant: ServiceNames.Variant = ServiceNames.Variant(bundleIdentifier: Bundle.main.bundleIdentifier) ?? .prod
    ) {
        self.hub = hub
        self.tailnet = tailnet
        self.defaults = defaults
        self.flags = flags
        self.variant = variant
        self.wantsBrowse = defaults.bool(forKey: SettingsPreference.remoteDiscoveryUsedKey)
    }

    private var gateOn: Bool {
        SettingsPreference.remoteTerminalsEnabled(flags: flags, defaults: defaults)
    }

    /// The button: the user's consent to look, kept for later sessions.
    func findNearby() {
        defaults.set(true, forKey: SettingsPreference.remoteDiscoveryUsedKey)
        if !wantsBrowse { wantsBrowse = true }
        run += 1
    }

    /// The body of the section's browse task: runs until cancelled.
    func browse() async {
        guard gateOn, wantsBrowse else { return }
        if browseFailure != nil { browseFailure = nil }
        for await event in hub.subscribe() {
            apply(event)
        }
        if !nearbyFound.isEmpty { nearbyFound = [:] }
    }

    func apply(_ event: GatewayDiscoveryEvent) {
        switch event {
        case .found(let server):
            nearbyFound[server.id] = server
            if browseFailure != nil { browseFailure = nil }
        case .lost(let id):
            if nearbyFound[id] != nil { nearbyFound[id] = nil }
        case .failed(let reason):
            nearbyFound = [:]
            browseFailure = String(localized: "Couldn't look for nearby servers: \(reason)", comment: "Settings › Remote Terminals: the Bonjour browse failed")
        case .localNetworkDenied:
            nearbyFound = [:]
            browseFailure = Self.localNetworkDeniedMessage(appName: variant.appProductName)
        }
    }

    func refreshTailnet() async {
        guard gateOn, wantsBrowse, !isRefreshingTailnet else { return }
        isRefreshingTailnet = true
        defer { isRefreshingTailnet = false }
        switch await tailnet.candidates(port: RemoteServerDefaults.apiPort(for: variant)) {
        case .notInstalled:
            setTailnet([], line: String(localized: "Tailscale isn't installed on this Mac.", comment: "Settings › Remote Terminals › On Your Tailnet"))
        case .notRunning:
            setTailnet([], line: String(localized: "Tailscale isn't running or isn't signed in.", comment: "Settings › Remote Terminals › On Your Tailnet"))
        case .failed(let message):
            setTailnet([], line: message)
        case .candidates(let list):
            setTailnet(list, line: list.isEmpty ? String(localized: "No other Macs of yours are online on your tailnet.", comment: "Settings › Remote Terminals › On Your Tailnet") : nil)
        }
    }

    private func setTailnet(_ list: [GatewayDiscoveredServer], line: String?) {
        if tailnetFound != list { tailnetFound = list }
        if tailnetLine != line { tailnetLine = line }
    }

    /// Bonjour services not yet paired, by title.
    func nearby(pairedPins: Set<String>) -> [Candidate] {
        nearbyFound.values.map { Self.candidate($0, pairedPins: pairedPins) }
            .filter { $0.status != .paired }
            .sorted { ($0.title, $0.id) < ($1.title, $1.id) }
    }

    func tailnetPeers(pairedPins: Set<String>) -> [Candidate] {
        tailnetFound.map { Self.candidate($0, pairedPins: pairedPins) }.filter { $0.status != .paired }
    }

    /// Where a paired server was just seen, for its row.
    func hint(pin: String) -> String? {
        let lowered = pin.lowercased()
        let sees: (GatewayDiscoveredServer) -> Bool = { $0.matchedPins.contains { $0.lowercased() == lowered } }
        if let server = nearbyFound.values.sorted(by: { $0.id < $1.id }).first(where: sees) {
            return String(localized: "Found nearby at \(server.host)", comment: "Settings › Paired Servers: the server was seen by Bonjour")
        }
        if let server = tailnetFound.first(where: sees) {
            return String(localized: "On your tailnet as \(server.host)", comment: "Settings › Paired Servers: the server is a peer on the tailnet")
        }
        return nil
    }

    nonisolated static func localNetworkDeniedMessage(appName: String) -> String {
        String(localized: "Local Network access is off for \(appName); turn it on in System Settings › Privacy & Security › Local Network.",
               comment: "Settings › Remote Terminals: macOS refused the Bonjour browse")
    }

    nonisolated static func candidate(_ server: GatewayDiscoveredServer, pairedPins: Set<String>) -> Candidate {
        let lowered = Set(pairedPins.map { $0.lowercased() })
        let status: Candidate.Status
        if server.matchedPins.contains(where: { lowered.contains($0.lowercased()) }) {
            status = .paired
        } else if case .bonjour = server.source {
            if let txt = server.txt {
                let supported = BelfryProtocolVersion.supported
                status = txt.compatible ? .addable : .incompatible(String(
                    localized: "Speaks Belfry protocol \(txt.protocolMin)–\(txt.protocolMax); this Mac speaks \(supported.lowerBound)–\(supported.upperBound).",
                    comment: "Settings › Remote Terminals › Found Nearby: a server this Mac can't talk to"))
            } else {
                status = .incompatible(String(localized: "Its advertisement couldn't be read.", comment: "Settings › Remote Terminals › Found Nearby: a malformed Bonjour record"))
            }
        } else {
            status = .addable
        }
        let title = server.txt?.variant == BelfryVariant.beta.rawValue
            ? String(localized: "\(server.name) (Beta)", comment: "Settings › Remote Terminals: a server running Belfry Beta")
            : server.name
        return Candidate(id: server.id, title: title, hostLine: RemoteServersModel.hostLine(server.address), status: status, server: server)
    }

    /// Add Server… filled in from a candidate: its address, where it was
    /// found, and a name unique among the shown names.
    nonisolated static func prefill(_ server: GatewayDiscoveredServer, localHostName: String, taken: [String]) -> RemoteServerDraft {
        let name = ServerShortName.suggested(host: server.host, port: server.port, localHostName: localHostName,
                                             betaPort: RemoteServerDefaults.betaAPIPort, taken: taken)
            ?? ServerShortName.suggested(serverName: server.name, taken: taken)
        let address = server.address
        return RemoteServerDraft(
            host: server.host, port: String(server.port), shortName: name, deviceName: GatewayPairStart.defaultDeviceName(localHostName: localHostName),
            kind: address.kind, serviceName: address.serviceName, prefilledHost: server.host
        )
    }
}
