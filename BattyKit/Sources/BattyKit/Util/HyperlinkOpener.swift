// HyperlinkOpener.swift

import AppKit
import Foundation
import GhosttyTerminal
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "HyperlinkOpener")

protocol URLOpening {
    func open(_ url: URL) -> Bool
}

extension NSWorkspace: URLOpening {}

enum HyperlinkOpener {
    static let allowedSchemes: Set<String> = ["http", "https", "file", "mailto", "ftp"]

    static func open(_ urlString: String, workspace: some URLOpening = NSWorkspace.shared) {
        guard let url = URL(string: urlString) else {
            logger.warning("rejected unparseable hyperlink: \(urlString, privacy: .public)")
            return
        }
        let scheme = url.scheme?.lowercased() ?? ""
        guard allowedSchemes.contains(scheme) else {
            logger.warning("rejected hyperlink with disallowed scheme \(scheme, privacy: .public): \(urlString, privacy: .public)")
            return
        }
        _ = workspace.open(url)
    }

    /// Opens a link a remote program asked for; only http and https.
    static func openRemoteLink(_ url: URL, workspace: some URLOpening = NSWorkspace.shared) -> Bool {
        let scheme = url.scheme?.lowercased() ?? ""
        guard scheme == "http" || scheme == "https" else {
            logger.warning("rejected remote link with disallowed scheme")
            return false
        }
        return workspace.open(url)
    }

    static func copyToPasteboard(_ urlString: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(urlString, forType: .string)
    }
}

/// What a ⌘-click on a link in a remote Tab does. The text comes from the
/// server, and a path in it names a file there, never one on this Mac.
enum RemoteTabLink: Equatable {
    /// Parsed here, so the text never reaches `HyperlinkOpener.open`, which
    /// logs what it rejects.
    case open(URL)
    /// The server's own localhost, which on this Mac is another computer's.
    case localhost(LoopbackLink, URL)
    case copyPath(String)
    case refuse

    static let maximumPathBytes = 4096

    static func remoteTabLink(_ text: String, kind: TerminalOpenURLKind) -> RemoteTabLink {
        switch kind {
        // Files Ghostty itself writes on this Mac, not server paths.
        case .text, .html: return .refuse
        // Detected in the text, or printed by a program with OSC 8.
        case .unknown, .osc8: break
        }
        guard let scheme = scheme(of: text) else {
            // The text itself: `URL.path` drops anything after `#` or `?`.
            return text.contains("/") ? copy(text) : .refuse
        }
        switch scheme {
        case "file":
            guard let url = URL(string: text) else { return .refuse }
            return copy(url.path(percentEncoded: false))
        case let other where HyperlinkOpener.allowedSchemes.contains(other):
            guard let url = URL(string: text), url.scheme?.lowercased() == other else { return .refuse }
            guard other != "mailto" else { return .open(url) }
            // Browsers repair `http:/localhost/` into a link with a host.
            guard let host = url.host(percentEncoded: false), !host.isEmpty else { return .refuse }
            return LoopbackLink(url).map { .localhost($0, url) } ?? .open(url)
        default:
            return .refuse
        }
    }

    /// Read from the text, not from `URL`, so text `URL` can't parse is
    /// still told apart from a bare path.
    private static func scheme(of text: String) -> String? {
        guard let match = text.prefixMatch(of: /([A-Za-z][A-Za-z0-9+.\-]*):/) else { return nil }
        return match.1.lowercased()
    }

    /// Refuses a path that could run something, or read as another path,
    /// once pasted.
    private static func copy(_ path: String) -> RemoteTabLink {
        guard !path.isEmpty, path.utf8.count <= maximumPathBytes,
              !path.unicodeScalars.contains(where: isUnsafe) else { return .refuse }
        return .copyPath(path)
    }

    private static func isUnsafe(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x2028, 0x2029: true
        default: scalar.properties.isBidiControl || scalar.properties.generalCategory == .control
        }
    }
}
