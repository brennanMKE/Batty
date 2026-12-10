// LogsHistoryText.swift

import BelfryProtocol
import Foundation

/// The Logs Pane's copy for Load Earlier Records: what loaded, and why nothing did. `server` is the
/// server's name, nil for this Mac.
public nonisolated enum LogsHistoryText {
    /// In Belfry's `show` refusal messages, for servers that send no `reason`.
    static let busyMarker = "at once"
    static let tooLargeMarker = "MiB"

    public static func text(for status: LogsHistoryStatus, server: String?) -> String {
        switch status {
        case .loading:
            loading
        case .loaded(let count, let olderLeftOut, let markerFilled):
            loaded(count: count, olderLeftOut: olderLeftOut, markerFilled: markerFilled)
        case .nothingEarlier:
            nothingEarlier
        case .paneFull:
            paneFull
        case .refused(let refusal):
            text(for: refusal, server: server)
        }
    }

    public static func text(for refusal: LogsHistoryRefusal, server: String?) -> String {
        switch refusal {
        case .busy: busy(server: server)
        case .tooLarge: tooLarge(server: server)
        case .timedOut: timedOut(server: server)
        case .badQuery(let message), .failed(let message):
            server.map { RemoteLogsText.onServer(message, server: $0) } ?? message
        case .otherLimit: otherLimit(server: server ?? RemoteTerminalError.genericServerName)
        case .unavailable(let message): message
        }
    }

    public static var loading: String {
        String(localized: "Loading earlier records…", comment: "Logs Pane: status while a Load Earlier Records runs")
    }

    public static func loaded(count: Int, olderLeftOut: UInt64, markerFilled: Bool?) -> String {
        if markerFilled == false {
            return String(localized: "Loaded \(count) records; earlier ones in between weren't loaded.",
                          comment: "Logs Pane: a Load Records in Between that couldn't reach back to the record above the marker; the count loaded")
        }
        let loaded = String(localized: "Loaded \(count) earlier records.",
                            comment: "Logs Pane: records a Load Earlier Records added; the count")
        guard olderLeftOut > 0 else { return loaded }
        let older = String(localized: "\(olderLeftOut) older records weren't loaded.",
                           comment: "Logs Pane: older matching records a Load Earlier Records left out; the count")
        return loaded + " " + older
    }

    public static var nothingEarlier: String {
        let minutes = Int(LogsHistory.windowInterval / 60)
        return String(localized: "No earlier records in the \(minutes) minutes before.",
                      comment: "Logs Pane: a Load Earlier Records found nothing; the window in minutes")
    }

    public static func needsNewerBelfry(server: String) -> String {
        String(localized: "Loading earlier records needs a newer Belfry on \(server).",
               comment: "Remote Logs Pane: the server's Belfry can't answer a bounded log history; the server")
    }

    public static var paneFull: String {
        let most = LogsRing.capacity
        return String(localized: "This Pane already holds its \(most) newest rows. Clear it to load earlier records.",
                      comment: "Logs Pane: Load Earlier Records on a full Pane; the row capacity")
    }

    public static func busy(server: String?) -> String {
        let most = LogsService.maxShowsPerHost
        guard let server else {
            return String(localized: "Batty is already loading this Mac's log for \(most) Logs Panes. Try again when one finishes.",
                          comment: "Logs Pane: too many local Load Earlier Records at once; the limit")
        }
        return String(localized: "\(server) is already loading its log for \(most) other requests. Try again when one finishes.",
                      comment: "Remote Logs Pane: the server runs too many log history requests at once; the server and the limit")
    }

    public static func tooLarge(server: String?) -> String {
        let size = ByteCountFormatter.string(fromByteCount: Int64(LogsService.maxShowOutputBytes), countStyle: .memory)
        guard let server else {
            return String(localized: "This Mac's log for that time is more than \(size). Narrow the predicate.",
                          comment: "Logs Pane: the local log history was too large; the size limit")
        }
        return String(localized: "\(server)'s log since then is more than \(size). Narrow the predicate.",
                      comment: "Remote Logs Pane: the server's log history was too large; the server and the size limit")
    }

    public static func timedOut(server: String?) -> String {
        let seconds = LogsService.showTimeoutSeconds
        guard let server else {
            return String(localized: "This Mac's log took longer than \(seconds) seconds. Narrow the predicate.",
                          comment: "Logs Pane: the local log history timed out; the seconds")
        }
        return String(localized: "\(server)'s log took longer than \(seconds) seconds. Narrow the predicate.",
                      comment: "Remote Logs Pane: the server's log history timed out; the server and the seconds")
    }

    public static func otherLimit(server: String) -> String {
        String(localized: "\(server) is busy. Try again in a moment.",
               comment: "Remote Logs Pane: the server refused a log history request for a limit Batty can't tell apart")
    }
}
