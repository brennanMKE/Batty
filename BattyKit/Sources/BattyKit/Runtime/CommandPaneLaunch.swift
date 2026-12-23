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

    /// What the exit-reporting wrapper adds around a `-c` command: an
    /// OSC 2 title with `token` and the exit status, which Batty takes out
    /// before it reaches the Tab's title, and, when
    /// `printsExitLine`, a visible `<label> exited N` line on the held screen.
    public struct ExitReport: Equatable, Sendable {
        public let token: UUID
        public let label: String
        public let printsExitLine: Bool

        public init(token: UUID, label: String, printsExitLine: Bool = true) {
            self.token = token
            self.label = label
            self.printsExitLine = printsExitLine
        }
    }

    /// ``commandLine(for:shell:)`` run under a POSIX `/bin/sh` parent that
    /// reports the command's status in-band. The surface's own child is
    /// `/usr/bin/login`, which exits 0 whatever the command did, so the pty
    /// is the only place the status can come from. A title, because libghostty
    /// passes on at most one notification a second and would drop the report
    /// of a command that ends with its own. `trap : INT QUIT` sets a
    /// handler rather than ignoring the signals: handlers reset on `exec`,
    /// so Ctrl-C still reaches the command and the parent survives to
    /// report 130. The label travels as `$0` so it is never spliced into
    /// the script.
    public static func commandLine(for command: String, shell: String, exitReport: ExitReport?) -> String {
        guard let exitReport else { return commandLine(for: command, shell: shell) }
        let inner = loginShellFlagsSupported(shell)
            ? "\(shell) -l -i -c \(shellQuoted(command))"
            : "/bin/bash --noprofile --norc -c \(shellQuoted(command))"
        var script = "trap : INT QUIT; \"$@\"; s=$?; "
        if exitReport.printsExitLine {
            script += "printf '\\r\\n%s exited %d\\r\\n' \"$0\" \"$s\"; "
        }
        script += "printf '\\033]2;\(CommandExitNotice.reportText(token: exitReport.token, status: "%d"))\\007' \"$s\"; exit \"$s\""
        return "/bin/sh -c \(shellQuoted(script)) \(shellQuoted(exitReport.label)) \(inner)"
    }

    public static func shellQuoted(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    public static func loginShellFlagsSupported(_ shell: String) -> Bool {
        wrappedShells.contains(CommandWaitShell.basename(shell))
    }
}
