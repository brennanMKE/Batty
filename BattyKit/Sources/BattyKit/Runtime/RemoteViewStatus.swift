// RemoteViewStatus.swift

import Foundation

/// How a view Pane that reads a server is doing. Nil on a Pane that reads this Mac.
public nonisolated enum RemoteViewStatus: Sendable, Equatable {
    /// Subscribed; nothing delivered yet.
    case connecting
    case live
    /// The connection dropped. The last snapshot stays, dimmed.
    case interrupted(RemoteTerminalError, lastUpdated: Date?)
    /// Final: not paired, sign-in, refused or unsupported. Nothing retries.
    case stopped(RemoteTerminalError)
    /// The remote views gate is closed; nothing touched the network.
    case gateOff
}

/// A view Pane's content that can read a server.
@MainActor
public protocol RemoteViewStatusReporting: AnyObject {
    var server: RemoteServerRef? { get }
    var remoteStatus: RemoteViewStatus? { get }
}

public nonisolated enum RemoteViewStatusText {
    /// The strip line, or nil when no strip shows (connecting, live, gate off).
    public static func strip(_ status: RemoteViewStatus, server: String,
                             timeStyle: Date.FormatStyle = Date.FormatStyle(date: .omitted, time: .shortened)) -> String? {
        switch status {
        case .connecting, .live, .gateOff:
            return nil
        case .interrupted(_, let lastUpdated?):
            return String(localized: "Can't reach \(server). Updated \(lastUpdated.formatted(timeStyle)).",
                          comment: "Remote view strip: the server is unreachable; the time the last snapshot arrived")
        case .interrupted(_, nil):
            return String(localized: "Can't reach \(server).", comment: "Remote view strip: the server is unreachable")
        case .stopped(let error):
            return error.message
        }
    }

    public static func gateOff(server: String) -> String {
        String(localized: "This view reads \(server). Remote Terminals is off.",
               comment: "Remote view body while the remote views gate is closed")
    }

    /// A folder on a Mac server that macOS guards and the server may not read yet.
    public static func needsPermission(server: String) -> String {
        String(localized: "macOS on \(server) needs to allow Belfry to read this folder. Answer the prompt on \(server)'s screen, or allow it in System Settings \u{203A} Privacy & Security on \(server).",
               comment: "Remote view: a folder on the server needs macOS privacy permission there")
    }

    public static func connecting(server: String) -> String {
        RemoteTabStatusText.strip(.connecting, server: server)
    }
}
