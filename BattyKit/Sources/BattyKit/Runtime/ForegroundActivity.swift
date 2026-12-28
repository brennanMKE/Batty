// ForegroundActivity.swift

import Foundation

/// Whether a program runs in a terminal, as far as the process in front tells.
nonisolated enum ForegroundActivity: Equatable, Sendable {
    /// A shell at its prompt, or nothing at all.
    case idle
    /// `program` is nil when it has no name to show.
    case running(program: String?)
    /// It can't be told, so a close has to ask.
    case unknown

    /// Judges the leader of the terminal's foreground process group. `shells`
    /// are the names that count as shells. `arguments` start with the program;
    /// nil when they can't be read or were cut.
    ///
    /// Only a shell without a command and without a script is at its prompt. The
    /// options that take a value after a space (`--rcfile x`) count as running:
    /// the value looks like a script.
    static func of(name: String?, arguments: [String]?, shells: Set<String>) -> ForegroundActivity {
        guard let name, !name.isEmpty else { return .unknown }
        guard shells.contains(name) else { return .running(program: name) }
        guard let arguments, !arguments.isEmpty else { return .unknown }
        var options = Array(arguments.dropFirst())
        if options.starts(with: libghosttyNushellOptions) { options.removeFirst(libghosttyNushellOptions.count) }
        return options.contains(where: givesWork) ? .running(program: name) : .idle
    }

    /// What libghostty's shell integration starts Nushell with. The shell is at
    /// its prompt after that.
    private static let libghosttyNushellOptions = ["--execute", "use ghostty *"]

    private static func givesWork(_ argument: String) -> Bool {
        if argument.hasPrefix("--") { return argument.contains("command") }
        if argument.hasPrefix("-") { return argument.contains("c") }
        return !argument.hasPrefix("+")
    }
}
