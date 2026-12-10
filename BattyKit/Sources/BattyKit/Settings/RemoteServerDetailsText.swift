// RemoteServerDetailsText.swift

import BelfryProtocol
import Foundation
import GatewayProtocol

/// The Paired Servers row's text for what a server's `ServerInfo` said. Shows
/// only what the server sent; nothing is guessed.
nonisolated enum RemoteServerDetailsText {
    static func osName(_ os: ServerOS) -> String? {
        switch os {
        case .macOS: "macOS"
        case .linux: "Linux"
        case .other(let raw): raw.isEmpty ? nil : raw
        }
    }

    static func title(shortName: String, details: GatewayServerDetails?) -> String {
        guard let os = details?.platform?.os, let name = osName(os) else { return shortName }
        return "\(shortName) · \(name)"
    }

    static func platformLine(_ details: GatewayServerDetails?) -> String? {
        guard let platform = details?.platform, let name = osName(platform.os) else { return nil }
        return "\(name) \(platform.osVersion), \(platform.architecture)"
    }

    /// The services in the order sent, without duplicates; entries that don't
    /// parse are left out.
    static func servicesLine(_ details: GatewayServerDetails?) -> String? {
        guard let details else { return nil }
        var seen = Set<String>()
        let names = (details.capabilities ?? []).dataCapabilities.map(\.description).filter { seen.insert($0).inserted }
        let list = names.isEmpty ? "terminals only" : names.joined(separator: ", ")
        return "Belfry \(details.serverVersion) · \(list)"
    }
}
