// RemoteLinkRequest.swift

import Foundation

/// A program in a controlled remote terminal asking this Mac to open a web
/// link. Checked here even though the server checks too: only http and
/// https, a host, no userinfo, no control characters or whitespace, and a
/// length cap.
nonisolated struct RemoteLinkRequest: Sendable, Equatable {
    static let token = "open/1"
    static let maxLength = 2048

    let id: String
    let url: URL

    init?(id: String, urlString: String) {
        guard urlString.utf8.count <= Self.maxLength,
              !urlString.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || CharacterSet.whitespacesAndNewlines.contains($0) }),
              let components = URLComponents(string: urlString),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              let url = components.url
        else { return nil }
        self.id = id
        self.url = url
    }
}

/// Batty's answer to a link request. The server answers no-answer itself
/// when Batty doesn't reply in time.
nonisolated enum RemoteLinkAnswer: Sendable, Equatable {
    case opened, declined, unsupported
}

/// A link request waiting for the user, shown in a popover on its Tab's chip.
struct RemoteLinkOffer: Equatable, Identifiable {
    /// Made by this Mac, never the request's: a server can repeat a request's id.
    let id: String
    let url: URL
    let serverName: String

    /// Scheme, host and a shortened path; the full URL goes in help text.
    /// The host stays encoded (Punycode, percent-escapes) so a look-alike
    /// or `%40` host can't pass for another site in the consent prompt.
    var displayString: String {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.absoluteString }
        let scheme = components.scheme ?? ""
        let host = components.encodedHost ?? ""
        var path = components.percentEncodedPath
        if components.percentEncodedQuery != nil || components.percentEncodedFragment != nil { path += "\u{2026}" }
        let limit = 60
        if path.count > limit { path = String(path.prefix(limit)) + "\u{2026}" }
        return "\(scheme)://\(host)\(path)"
    }
}
