// CommandPaneLaunch.swift

import Foundation

/// The `command = …` line for a `--command` Tab. libghostty runs the value
/// through `/bin/bash --noprofile --norc -c "exec -l <value>"`, so the
/// command is POSIX-quoted for that bash and handed to the user's shell as
/// one `-c` argument, run as a login, interactive shell so the profile and
/// rc PATH apply.
public nonisolated enum CommandPaneLaunch {
    /// Shells known to accept `-l -i -c`. csh and tcsh accept `-l` only as
    /// the sole flag; others are unverified and keep the direct command.
    static let wrappedShells: Set<String> = ["zsh", "bash", "fish", "sh", "dash"]

    public static func commandLine(for command: String, shell: String) -> String {
        guard loginShellFlagsSupported(shell) else { return command }
        return "\(shell) -l -i -c \(shellQuoted(command))"
    }

    public static func shellQuoted(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    public static func loginShellFlagsSupported(_ shell: String) -> Bool {
        wrappedShells.contains(CommandWaitShell.basename(shell))
    }
}
