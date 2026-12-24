// HelpRouting.swift

import ArgumentParser
import BattyXPCCore

/// Rewrites help requests into `<path…> --help` before ArgumentParser sees
/// argv. AP's built-in `help` subcommand exists only at the root, silently
/// falls back to the deepest matching command, and treats a help flag before
/// a verb as an argument for `defaultSubcommand` (`new`), so `batty --help
/// pane split` printed `new`'s help. Once the walk reaches a leaf every token
/// is left to AP, which keeps `pane split -h` meaning `--horizontal`.
nonisolated enum HelpRouting {
    enum Route: Equatable {
        case passThrough
        case help([String])
        case unknownCommand(String)
        case unknownOption(String)
        /// A noun this build doesn't list, with the message to print.
        case unavailable(String)
    }

    static let remoteUnavailableMessage = "batty: remote terminals aren't available in this build; to open a folder named remote, run batty new remote"

    static let terminalShowUnavailableMessage = "batty: `terminal show` isn't available in this build"

    private static let helpFlags: Set<String> = ["--help", "-h", "-help"]

    static func unknownCommandMessage(_ name: String) -> String {
        "batty: unknown command '\(name)'; see `batty capabilities`"
    }

    static func unknownOptionMessage(_ option: String) -> String {
        "batty: unknown option '\(option)'; see `batty capabilities`"
    }

    static func route(_ arguments: [String], root: ParsableCommand.Type = BattyCLI.self, flags: FeatureFlags = .current) -> Route {
        let words = arguments.filter { $0 != "help" && !helpFlags.contains($0) }
        if !flags.listsTerminalShow, words.starts(with: ["terminal", "show"]) {
            return .unavailable(terminalShowUnavailableMessage)
        }
        // Without this, `remote` would fall through to `new` and open a Session.
        if !flags.listsRemoteCLI, words.first == "remote" {
            return .unavailable(remoteUnavailableMessage)
        }
        var node = root
        var path: [String] = []
        var index = 0
        while index < arguments.count {
            let children = node.configuration.subcommands
            if children.isEmpty { return .passThrough }
            let token = arguments[index]
            if token == "help" {
                let words = arguments[(index + 1)...]
                    .filter { !helpFlags.contains($0) }
                    .flatMap { $0.split(whereSeparator: \.isWhitespace).map(String.init) }
                return resolve(words, from: node, path: path)
            }
            if token == "--help" || token == "-h" {
                let rest = Array(arguments[(index + 1)...])
                if rest.isEmpty { return .passThrough }
                return resolve(rest.filter { !helpFlags.contains($0) }, from: node, path: path)
            }
            guard let child = child(named: token, of: node) else { return .passThrough }
            node = child
            path.append(token)
            index += 1
        }
        return .passThrough
    }

    private static func resolve(_ words: [String], from start: ParsableCommand.Type, path: [String]) -> Route {
        var node = start
        var resolved = path
        for word in words {
            if word.hasPrefix("-") {
                return .unknownOption(word)
            }
            guard let child = child(named: word, of: node) else {
                return .unknownCommand((path + words).joined(separator: " "))
            }
            node = child
            resolved.append(word)
        }
        return .help(resolved + ["--help"])
    }

    private static func child(named name: String, of node: ParsableCommand.Type) -> ParsableCommand.Type? {
        node.configuration.subcommands.first { sub in
            let config = sub.configuration
            return (config.commandName ?? "") == name || config.aliases.contains(name)
        }
    }
}
