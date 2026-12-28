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
    /// one, a login shell.
    public static func launch(_ command: String?, shell: String) -> (path: String, arguments: [String]) {
        guard let command else { return (shell, ["-" + (shell as NSString).lastPathComponent]) }
        guard acceptsLoginFlags(shell) else { return ("/bin/bash", ["/bin/bash", "--noprofile", "--norc", "-c", command]) }
        return (shell, [shell, "-l", "-i", "-c", command])
    }
}
