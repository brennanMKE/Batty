// CommandShell.swift

import Foundation

/// How the shell of a `--command` Pane is started, in a local Pane and in a remote terminal.
public nonisolated enum CommandShell {
    /// Shells known to accept `-l -i -c`. csh and tcsh accept `-l` only as
    /// the sole flag; others are unverified and keep the direct command.
    static let wrappedShells: Set<String> = ["zsh", "bash", "fish", "sh", "dash"]

    public static func acceptsLoginFlags(_ shell: String) -> Bool {
        guard let first = shell.split(whereSeparator: \.isWhitespace).first else { return false }
        var token = String(first)
        if token.hasPrefix("-") { token.removeFirst() }
        return wrappedShells.contains((token as NSString).lastPathComponent)
    }

    /// The program and arguments that run `command` as one argument, so nothing quotes it. Without
    /// one, a login shell. With `notice`, a parent that says how the command ended: in a visible line
    /// and as a notification, which every Mac that shows the terminal finds in its output.
    public static func launch(_ command: String?, shell: String, notice: Bool = false) -> (path: String, arguments: [String]) {
        guard let command else { return (shell, ["-" + (shell as NSString).lastPathComponent]) }
        let launch = acceptsLoginFlags(shell)
            ? (path: shell, arguments: [shell, "-l", "-i", "-c", command])
            : (path: "/bin/bash", arguments: ["/bin/bash", "--noprofile", "--norc", "-c", command])
        guard notice else { return launch }
        return ("/bin/sh", ["/bin/sh", "-c", noticeScript, noticeLabel(for: command)] + launch.arguments)
    }

    /// `trap :` and not `trap ''`: a handler is reset by `exec`, so Ctrl-C ends the command and not
    /// this shell. The label is `$0`, never part of the script.
    static let noticeScript = #"trap : INT QUIT; "$@"; s=$?; printf '\r\n%s exited %d\r\n' "$0" "$s"; printf '\033]777;notify;%s exited %d;\007' "$0" "$s"; exit "$s""#

    /// Cut so that the title fits with " exited 255".
    static func noticeLabel(for command: String) -> String {
        let text = TerminalNotification.clean(label(for: command)).replacingOccurrences(of: ";", with: ",")
        return text.isEmpty ? "command" : TerminalNotification.cut(text, toBytes: TerminalNotification.titleByteLimit - " exited 255".utf8.count)
    }

    static let maxLabelLength = 60

    /// The basename of the first word that isn't a `NAME=value` assignment.
    public static func label(for command: String) -> String {
        let words = command.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard let first = words.first(where: { !isAssignment($0) }) else { return "command" }
        let unquoted = first.trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
        let base = (unquoted as NSString).lastPathComponent
        guard !base.isEmpty else { return "command" }
        return String(base.prefix(maxLabelLength))
    }

    private static func isAssignment(_ word: String) -> Bool {
        word.range(of: "^[A-Za-z_][A-Za-z0-9_]*=", options: .regularExpression) != nil
    }
}
