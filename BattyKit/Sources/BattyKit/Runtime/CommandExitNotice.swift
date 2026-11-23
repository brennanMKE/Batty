// CommandExitNotice.swift

import Foundation

/// The words of a `--notify` exit report (#0709): a short label for the
/// command and the message its Bell Feed entry carries.
public nonisolated enum CommandExitNotice {
    static let maxLabelLength = 60

    /// The OSC 777 title the exit-reporting wrapper sends, so a notification
    /// a command emits on its own can't pass for the report.
    public static let titlePrefix = "batty-exit-"

    public static func reportTitle(token: UUID) -> String {
        titlePrefix + token.uuidString
    }

    /// The basename of the first word that isn't a `NAME=value` assignment.
    public static func label(for command: String) -> String {
        let words = command.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard let first = words.first(where: { !isAssignment($0) }) else { return "command" }
        let unquoted = first.trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
        let base = (unquoted as NSString).lastPathComponent
        guard !base.isEmpty else { return "command" }
        return String(base.prefix(maxLabelLength))
    }

    public static func message(label: String, exitCode: Int?) -> String {
        guard let exitCode else { return "\(label) finished" }
        return "\(label) exited \(exitCode)"
    }

    private static func isAssignment(_ word: String) -> Bool {
        word.range(of: "^[A-Za-z_][A-Za-z0-9_]*=", options: .regularExpression) != nil
    }
}
