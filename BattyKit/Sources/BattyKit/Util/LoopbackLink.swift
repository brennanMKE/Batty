// LoopbackLink.swift

import Darwin
import Foundation

/// A web or ftp link to the computer that printed it: `localhost` and every
/// address that means the same. Never looks a name up.
nonisolated struct LoopbackLink: Equatable, Sendable {
    private enum Host: Equatable {
        /// `localhost`, 127.0.0.1, 0.0.0.0 or `::`: what `tailscale serve` can stand in for.
        case plain
        /// Reaches the same computer, but maybe another page there.
        case other
    }

    private static let maximumAddressLength = 40

    private let components: URLComponents
    /// The port in the link, else its scheme's own.
    let port: Int
    /// Whether the server's tailnet address can show the same page.
    let canUseTailnet: Bool

    /// Nil unless `url` is an http, https or ftp link to a loopback host.
    init?(_ url: URL) {
        guard let scheme = url.scheme?.lowercased(), let defaultPort = Self.defaultPorts[scheme],
              let name = url.host(percentEncoded: false), let host = Self.loopback(name),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        self.components = components
        let port = url.port ?? defaultPort
        self.port = port
        canUseTailnet = host == .plain && scheme != "ftp" && (1...65535).contains(port)
            && components.user == nil && components.password == nil
    }

    private static let defaultPorts = ["http": 80, "https": 443, "ftp": 21]

    /// `batty server share` maps to an http server, so it can't share an https one.
    var canBeShared: Bool { canUseTailnet && components.scheme?.lowercased() == "http" }

    /// The encoded host and the port as written, for notices. A long one keeps its end, which
    /// says what it is.
    var address: String {
        let host = components.encodedHost ?? ""
        let text = components.port.map { "\(host):\($0)" } ?? host
        guard text.count > Self.maximumAddressLength else { return text }
        return "\u{2026}" + text.suffix(Self.maximumAddressLength - 1)
    }

    /// The same page at the server's tailnet name.
    func url(onTailnetHost host: String) -> URL? {
        guard canUseTailnet else { return nil }
        var components = components
        components.scheme = "https"
        components.host = host
        components.port = port
        return components.url
    }

    /// Whether a sign-in page sends the browser back to localhost when it is done.
    static func returnsToLoopback(_ url: URL) -> Bool {
        let names: Set<String> = ["redirect_uri", "redirect_url", "callback", "callback_url"]
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return items.contains { item in
            guard names.contains(item.name.lowercased()), let value = item.value, let target = URL(string: value),
                  let scheme = target.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
            return LoopbackLink(target) != nil
        }
    }

    private static func loopback(_ decoded: String) -> Host? {
        if decoded.contains(":") { return loopbackIPv6(decoded) }
        // Every full stop browsers read as a dot. Mapping refuses two in a row at the end.
        var host = String(decoded.map { "\u{3002}\u{FF0E}\u{FF61}".contains($0) ? "." : $0 })
        while host.hasSuffix(".") { host.removeLast() }
        // A percent-encoded host skips the mapping browsers do, such as full-width letters to ASCII.
        if !host.utf8.allSatisfy({ $0 < 0x80 }), let mapped = URL(string: "http://\(host)/")?.host(percentEncoded: false) {
            host = mapped
        }
        host = host.lowercased()
        while host.hasSuffix(".") { host.removeLast() }
        if host == "localhost" { return .plain }
        if host.hasSuffix(".localhost") { return .other }
        // Browsers read the same short, octal, hex and single-number forms, and a bare `0x` as 0,
        // which `inet_aton` refuses in the last part.
        let parts = host.split(separator: ".", omittingEmptySubsequences: false).map { $0 == "0x" ? "0" : $0 }
        var address = in_addr()
        guard inet_aton(parts.joined(separator: "."), &address) == 1 else { return nil }
        return loopbackIPv4(UInt32(bigEndian: address.s_addr))
    }

    private static func loopbackIPv4(_ address: UInt32) -> Host? {
        if address == 0x7F00_0001 || address == 0 { return .plain }
        return address >> 24 == 127 ? .other : nil
    }

    private static func loopbackIPv6(_ host: String) -> Host? {
        var address = in6_addr()
        guard inet_pton(AF_INET6, String(host.prefix { $0 != "%" }), &address) == 1 else { return nil }
        let bytes = withUnsafeBytes(of: &address) { Array($0) }
        if bytes.allSatisfy({ $0 == 0 }) { return .plain }
        guard bytes[..<10].allSatisfy({ $0 == 0 }) else { return nil }
        let last = bytes[12...].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        switch (bytes[10], bytes[11]) {
        case (0, 0): return last == 1 || loopbackIPv4(last) != nil ? .other : nil
        case (0xFF, 0xFF): return loopbackIPv4(last) != nil ? .other : nil
        default: return nil
        }
    }
}
