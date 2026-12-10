// GatewayDiscoveryTypes.swift

import Foundation

/// A Belfry server found by Bonjour or on the tailnet. Discovery is never
/// trust: pairing or a call still checks the server's key.
public nonisolated struct GatewayDiscoveredServer: Codable, Sendable, Equatable, Identifiable {
    public enum Source: Codable, Sendable, Equatable {
        case bonjour(serviceName: String, domain: String)
        case tailnet(login: String?)
    }

    /// `bonjour:<name>.<domain>` or `tailnet:<host>`.
    public var id: String
    public var name: String
    public var host: String
    public var port: UInt16
    public var source: Source
    /// Nil for a tailnet peer and for a Bonjour record that couldn't be read.
    public var txt: GatewayDiscoveredTXT?
    /// Hex pins of the paired servers this could be. A hint only.
    public var matchedPins: [String]

    public init(id: String, name: String, host: String, port: UInt16, source: Source, txt: GatewayDiscoveredTXT?, matchedPins: [String]) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.source = source
        self.txt = txt
        self.matchedPins = matchedPins
    }

    public static func bonjourID(name: String, domain: String) -> String { "bonjour:\(name).\(domain)" }
    public static func tailnetID(host: String) -> String { "tailnet:\(host)" }

    /// Where a call or pairing would go.
    public var address: GatewayServerAddress {
        switch source {
        case .bonjour(let serviceName, _): GatewayServerAddress(kind: .bonjour, host: host, port: port, serviceName: serviceName)
        case .tailnet: GatewayServerAddress(kind: .tailnet, host: host, port: port)
        }
    }
}

/// A `_belfry._tcp` TXT record as the gateway read it.
public nonisolated struct GatewayDiscoveredTXT: Codable, Sendable, Equatable {
    public var protocolMin: Int
    public var protocolMax: Int
    public var keyHashPrefix: String
    /// The raw variant; nil when this build doesn't know the value.
    public var variant: String?
    /// The gateway can speak to it.
    public var compatible: Bool

    public init(protocolMin: Int, protocolMax: Int, keyHashPrefix: String, variant: String?, compatible: Bool) {
        self.protocolMin = protocolMin
        self.protocolMax = protocolMax
        self.keyHashPrefix = keyHashPrefix
        self.variant = variant
        self.compatible = compatible
    }
}

/// Pushed by the gateway to an app that asked for discovery.
public nonisolated enum GatewayDiscoveryEvent: Codable, Sendable, Equatable {
    case found(GatewayDiscoveredServer)
    case lost(id: String)
    case failed(reason: String)
    /// macOS refused the browse: Local Network access is off.
    case localNetworkDenied
}

/// The answer to `.tailnetCandidates`.
public nonisolated enum GatewayTailnetCandidates: Codable, Sendable, Equatable {
    case candidates([GatewayDiscoveredServer])
    /// Tailscale is installed but not running or not signed in.
    case notRunning(state: String)
    /// The bytes weren't `tailscale status --json`.
    case unreadable
}
