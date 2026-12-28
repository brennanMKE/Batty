// CommandExitNotice.swift

import BattyCLICore
import Foundation
import HostProtocol

/// The words of a `--notify` exit report (#0709): a short label for the
/// command and the message its Bell Feed entry carries.
public nonisolated enum CommandExitNotice {
    static let reportPrefix = TerminalAlertScanner.exitReportPrefix

    /// What the exit-reporting wrapper sends as an OSC 2 title. The token
    /// keeps a title the command sets on its own from passing for the report.
    /// `status` is a number, or the wrapper's `printf` placeholder for it.
    public static func reportText(token: UUID, status: String) -> String {
        "\(reportPrefix)\(token.uuidString);\(status)"
    }

    /// The report `title` is, or nil for any other title. Accepts nothing
    /// but the exact form, so a real title is never taken for one.
    static func parseReport(_ title: String) -> (token: UUID, status: Int)? {
        guard title.hasPrefix(reportPrefix) else { return nil }
        let parts = title.dropFirst(reportPrefix.count).split(separator: ";", omittingEmptySubsequences: false)
        guard parts.count == 2, let token = UUID(uuidString: String(parts[0])),
              !parts[1].isEmpty, parts[1].utf8.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }),
              let status = Int(parts[1])
        else { return nil }
        return (token, status)
    }

    public static func label(for command: String) -> String { CommandShell.label(for: command) }

    public static func message(label: String, exitCode: Int?) -> String {
        guard let exitCode else { return "\(label) finished" }
        return "\(label) exited \(exitCode)"
    }
}
