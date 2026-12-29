// RemoteLocalNetworkHint.swift

import BattyServe
import Foundation

/// Why a server can't be reached when every address recorded for it is a
/// `.local` (Bonjour) name, which resolves only on the server's own network.
public nonisolated struct RemoteLocalNetworkHint: Sendable, Equatable {
    public let host: String
    public let suggestsTailscale: Bool

    public init(host: String, suggestsTailscale: Bool) {
        self.host = host
        self.suggestsTailscale = suggestsTailscale
    }

    /// Nil unless `hosts` is non-empty and every host ends in `.local`.
    public static func make(hosts: [String], tailscaleInstalled: Bool) -> RemoteLocalNetworkHint? {
        guard let first = hosts.first, hosts.allSatisfy(isLocalName) else { return nil }
        return RemoteLocalNetworkHint(host: trimmingDot(first), suggestsTailscale: tailscaleInstalled)
    }

    public var text: String {
        guard let suggestion else { return reason }
        return "\(reason) \(suggestion)"
    }

    public var reason: String {
        String(localized: "Its address, \(host), works only on the same local network.",
               comment: "Remote terminal errors: why a server known only by a .local name can't be reached")
    }

    /// Nil unless Tailscale is installed on this Mac.
    public var suggestion: String? {
        guard suggestsTailscale else { return nil }
        return String(localized: "If both Macs use Tailscale, pair again using its Tailscale name in Settings \u{203A} Remote Terminals.",
                      comment: "Remote terminal errors: suggestion after a .local-only server can't be reached, shown only when Tailscale is installed")
    }

    /// `tailscaleInstalled` runs only when the server's hosts qualify.
    @MainActor
    public static func forServer(pin: String, directory: RemoteServerDirectory = .shared,
                                 tailscaleInstalled: () -> Bool = { TailscaleExecutableLocator.locate() != nil }) -> RemoteLocalNetworkHint? {
        let hosts = directory.hostnames[pin] ?? []
        guard !hosts.isEmpty, hosts.allSatisfy(isLocalName) else { return nil }
        return make(hosts: hosts, tailscaleInstalled: tailscaleInstalled())
    }

    private static func trimmingDot(_ host: String) -> String {
        host.hasSuffix(".") ? String(host.dropLast()) : host
    }

    private static func isLocalName(_ host: String) -> Bool {
        trimmingDot(host).lowercased().hasSuffix(".local")
    }
}
