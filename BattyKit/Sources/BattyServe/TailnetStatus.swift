// TailnetStatus.swift

import Foundation

public nonisolated enum TailnetStatus: Equatable, Sendable {
    /// No CLI, or `status --json` failed or couldn't be read.
    case unavailable
    case notRunning(backendState: String)
    case running(dnsName: String, httpsEnabled: Bool)

    public static func parse(_ data: Data) -> TailnetStatus {
        guard let json = try? JSONDecoder().decode(TailscaleStatusJSON.self, from: data) else { return .unavailable }
        guard json.backendState == "Running" else { return .notRunning(backendState: json.backendState) }
        var dns = json.selfNode?.DNSName ?? ""
        while dns.hasSuffix(".") { dns.removeLast() }
        guard !dns.isEmpty else { return .notRunning(backendState: "NoDNSName") }
        return .running(dnsName: dns, httpsEnabled: (json.certDomains ?? []).contains(dns))
    }
}

public nonisolated enum TailnetError: Error, Equatable, Sendable {
    case notInstalled
    case statusUnreadable
    case loggedOut
    case notRunning(String)
    case noDNSName
    case httpsDisabled
    case portTaken(UInt16)
    case notOurs(UInt16)
    case commandFailed(String)
    case timedOut(String)
    case notApplied

    public var message: String {
        switch self {
        case .notInstalled: return "Tailscale isn't installed (no tailscale command found)"
        case .statusUnreadable: return "couldn't read tailscale status --json"
        case .loggedOut: return "Tailscale is logged out; log in, then try again"
        case .notRunning(let state): return "Tailscale isn't running (state: \(state))"
        case .noDNSName: return "Tailscale reports no MagicDNS name for this Mac; turn on MagicDNS in the admin console"
        case .httpsDisabled: return "HTTPS certificates aren't enabled for this tailnet; turn them on in the Tailscale admin console (DNS › HTTPS Certificates), then try again"
        case .portTaken(let port): return "tailnet port \(port) is already served by a mapping Batty didn't make; Batty won't replace it (see tailscale serve status)"
        case .notOurs(let port): return "this tailnet mapping on port \(port) wasn't created by Batty; remove it with tailscale \(TailscaleArgs.serveOff(port: port).joined(separator: " "))"
        case .commandFailed(let message): return "tailscale serve failed: \(message)"
        case .timedOut(let output): return "tailscale serve didn't finish within 20 s: \(output)"
        case .notApplied: return "tailscale serve exited 0 but serve status doesn't show the mapping"
        }
    }
}
