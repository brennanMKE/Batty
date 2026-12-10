// ServerShortName.swift

import Foundation
import SystemConfiguration

/// The user's short name for a paired server: `[a-z0-9-]`, 1–32 characters,
/// starting and ending with a letter or digit, unique case-insensitively.
public nonisolated enum ServerShortName {
    public static let maxLength = 32

    public static func normalized(_ text: String) -> String {
        var result = ""
        for scalar in text.lowercased().unicodeScalars {
            let allowed = ("a"..."z").contains(scalar) || ("0"..."9").contains(scalar)
            if allowed {
                result.unicodeScalars.append(scalar)
            } else if !result.hasSuffix("-") {
                result.append("-")
            }
        }
        result = trimHyphens(result)
        if result.count > maxLength { result = trimHyphens(String(result.prefix(maxLength))) }
        return result
    }

    public static func isValid(_ name: String) -> Bool {
        guard (1...maxLength).contains(name.count) else { return false }
        let scalars = Array(name.unicodeScalars)
        func alphanumeric(_ scalar: Unicode.Scalar) -> Bool {
            ("a"..."z").contains(scalar) || ("0"..."9").contains(scalar)
        }
        guard alphanumeric(scalars[0]), alphanumeric(scalars[scalars.count - 1]) else { return false }
        return scalars.allSatisfy { alphanumeric($0) || $0 == "-" }
    }

    public static func isIPLiteral(_ host: String) -> Bool {
        if host.contains(":") { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { UInt8($0) != nil }
    }

    public static func isLocalhost(_ host: String) -> Bool {
        ["localhost", "127.0.0.1", "::1"].contains(host.lowercased())
    }

    /// A name for a server at `host:port`, or nil for an IP address.
    public static func suggested(host: String, port: UInt16, localHostName: String, betaPort: UInt16, taken: some Collection<String>) -> String? {
        let base: String
        if isLocalhost(host) {
            base = normalized(firstLabel(localHostName))
        } else if isIPLiteral(host) {
            return nil
        } else {
            base = normalized(firstLabel(host))
        }
        guard !base.isEmpty else { return nil }
        let name = port == betaPort ? suffixed(base, "-beta") : base
        return unique(name, taken: taken)
    }

    /// A name from the server's advertised name, for when the address gives none.
    public static func suggested(serverName: String, taken: some Collection<String>) -> String {
        let base = normalized(serverName)
        return unique(base.isEmpty ? "server" : base, taken: taken)
    }

    /// Pin → the name shown for each server: the stored short name, else one
    /// suggested from its address, else its advertised name. Unique, in
    /// `pairedAt` order.
    public static func displayNames(for servers: [GatewayPairedServer], localHostName: String = "", betaPort: UInt16 = 0) -> [String: String] {
        var taken = Set(servers.compactMap { $0.shortName?.lowercased() })
        var names: [String: String] = [:]
        for server in servers.sorted(by: { $0.pairedAt < $1.pairedAt }) {
            if let stored = server.shortName {
                names[server.pin] = stored
                continue
            }
            var name: String?
            if let address = server.lastWorkingAddress ?? server.addresses.first {
                name = suggested(host: address.host, port: address.port, localHostName: localHostName, betaPort: betaPort, taken: taken)
            }
            if name == nil {
                let advertised = normalized(server.name)
                name = unique(advertised.isEmpty ? "server" : advertised, taken: taken)
            }
            let chosen = name ?? "server"
            taken.insert(chosen.lowercased())
            names[server.pin] = chosen
        }
        return names
    }

    /// The computer name from System Settings › General › Sharing; no DNS lookup.
    public static func thisMacName() -> String {
        if let name = SCDynamicStoreCopyComputerName(nil, nil) as String? { return name }
        return String(ProcessInfo.processInfo.hostName.split(separator: ".").first ?? "")
    }

    private static func firstLabel(_ host: String) -> String {
        String(host.split(separator: ".").first ?? "")
    }

    private static func trimHyphens(_ text: String) -> String {
        var text = Substring(text)
        while text.hasPrefix("-") { text = text.dropFirst() }
        while text.hasSuffix("-") { text = text.dropLast() }
        return String(text)
    }

    private static func suffixed(_ base: String, _ suffix: String) -> String {
        trimHyphens(String(base.prefix(maxLength - suffix.count))) + suffix
    }

    private static func unique(_ name: String, taken: some Collection<String>) -> String {
        let lowered = Set(taken.map { $0.lowercased() })
        guard lowered.contains(name) else { return name }
        var number = 2
        while true {
            let candidate = suffixed(name, "-\(number)")
            if !lowered.contains(candidate) { return candidate }
            number += 1
        }
    }
}
