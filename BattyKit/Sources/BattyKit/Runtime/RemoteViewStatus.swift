// RemoteViewStatus.swift

import Foundation

/// How a view Pane that reads a server is doing. Nil on a Pane that reads this Mac.
public nonisolated enum RemoteViewStatus: Sendable, Equatable {
    /// Subscribed; nothing delivered yet.
    case connecting
    case live
    /// The connection dropped. The last snapshot stays, dimmed.
    case interrupted(RemoteTerminalError, lastUpdated: Date?)
    /// Not paired, sign-in, refused or unsupported. Nothing retries, but it goes
    /// live again once the user has signed in or paired again, and so does a
    /// not-permitted refusal if the server grants the permission.
    case stopped(RemoteTerminalError)
    /// The remote views gate is closed; nothing touched the network.
    case gateOff

    /// Interrupted, but the server answers: the view comes back by itself when
    /// the server lets it.
    public var isWaitingForServer: Bool {
        guard case .interrupted(let error, _) = self else { return false }
        return error.kind == .serverBusy || error.kind == .rateLimited
    }
}

/// A view Pane's content that can read a server.
@MainActor
public protocol RemoteViewStatusReporting: AnyObject {
    var server: RemoteServerRef? { get }
    var remoteStatus: RemoteViewStatus? { get }
}

public nonisolated enum RemoteViewStatusText {
    /// The view Pane header glyph's tooltip and accessibility label.
    public static func header(server: String) -> String {
        String(localized: "on \(server)", comment: "View Pane header tooltip and accessibility label: the server the view reads")
    }

    /// The strip line, or nil when no strip shows (connecting, live, gate off).
    public static func strip(_ status: RemoteViewStatus, server: String,
                             timeStyle: Date.FormatStyle = Date.FormatStyle(date: .omitted, time: .shortened)) -> String? {
        switch status {
        case .connecting, .live, .gateOff:
            return nil
        case .interrupted(let error, let lastUpdated?) where error.kind == .serverBusy:
            return String(localized: "Reconnecting to \(server)\u{2026} Updated \(lastUpdated.formatted(timeStyle)).",
                          comment: "Remote view strip: the server isn't ready for a new connection yet; the time the last snapshot arrived")
        case .interrupted(let error, nil) where error.kind == .serverBusy:
            return String(localized: "Reconnecting to \(server)\u{2026}",
                          comment: "Remote view strip: the server isn't ready for a new connection yet")
        case .interrupted(let error, let lastUpdated?) where error.kind == .rateLimited:
            return String(localized: "This view is waiting for \(server). Updated \(lastUpdated.formatted(timeStyle)).",
                          comment: "Remote view strip: too many views opened at once, so this one waits its turn; the time the last snapshot arrived")
        case .interrupted(let error, nil) where error.kind == .rateLimited:
            return String(localized: "This view is waiting for \(server).",
                          comment: "Remote view strip: too many views opened at once, so this one waits its turn")
        case .interrupted(let error, let lastUpdated?) where error.kind == .signInUnavailable || error.kind == .notPaired:
            return String(localized: "\(error.message) Updated \(lastUpdated.formatted(timeStyle)).",
                          comment: "Remote view strip: why the server can't be used for now (no sign-in, or this Mac isn't paired), a whole sentence; the time the last snapshot arrived")
        case .interrupted(let error, nil) where error.kind == .signInUnavailable || error.kind == .notPaired:
            return error.message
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

    /// A restored view whose server is no longer paired; only its key pin
    /// was saved, so it has no name to show.
    public static func restoredNotPaired() -> String {
        String(localized: "This Mac isn't paired with this view's server.",
               comment: "Restored remote view body when its server is no longer paired")
    }

    public static func connecting(server: String) -> String {
        RemoteTabStatusText.strip(.connecting, server: server)
    }
}

/// How a remote System Metrics Pane's process list is doing. Separate from
/// `RemoteViewStatus`: a refused list never hides or dims the host figures.
public nonisolated enum RemoteProcessListStatus: Sendable, Equatable {
    case waiting
    case listed
    /// The device may only observe the server.
    case notPermitted
    /// The server's Belfry doesn't offer `processes/1`.
    case unsupported
    case unavailable(RemoteTerminalError)
}

public nonisolated enum RemoteProcessListText {
    public static func scope(server: String) -> String {
        String(localized: "Only processes of Belfry's user on \(server).",
               comment: "Remote process list: the list shows only the server user's processes")
    }

    public static func count(shown: Int, total: Int, server: String, locale: Locale = .current) -> String {
        let totalText = total.formatted(.number.locale(locale))
        guard total > shown else {
            return String(localized: "\(totalText) total", comment: "Process list header: how many processes")
        }
        let shownText = shown.formatted(.number.locale(locale))
        return String(localized: "Showing \(shownText) of \(totalText) processes on \(server).",
                      comment: "Remote process list header when the server capped its list")
    }

    public static func observer(server: String) -> String {
        String(localized: "This Mac can only observe \(server), so its processes aren't listed.",
               comment: "Remote process list: the device is an observer")
    }

    public static func unsupported(server: String) -> String {
        String(localized: "\(server)'s processes aren't listed here.",
               comment: "Remote System Metrics: the server can't list processes")
    }

    public static func waiting(server: String) -> String {
        String(localized: "Listing \(server)'s processes\u{2026}",
               comment: "Remote process list: waiting for the first list")
    }
}
