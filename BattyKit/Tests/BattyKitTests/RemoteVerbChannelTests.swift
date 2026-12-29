// RemoteVerbChannelTests.swift

import ArgumentParser
@testable import BattyChannelCore
import BattyCLICore
import Testing
@testable import batty

/// Holds the remote-terminal table and the channel's verbs to each other.
nonisolated struct RemoteVerbChannelTests {
    @Test func everyChannelVerbIsAClientVerb() {
        for verb in ChannelVerb.allCases where verb != .hello {
            guard case .client = RemoteVerbTable.rules[verb.commandPath] else {
                Issue.record("\(verb.commandPath) is not a client verb")
                continue
            }
        }
    }

    @Test func everyClientVerbHasAChannelVerbOrIsMarkedNotBuilt() {
        let channel = Set(ChannelVerb.allCases.map(\.commandPath))
        for (path, rule) in RemoteVerbTable.rules {
            guard case let .client(route) = rule, !channel.contains(path) else { continue }
            switch route {
            // `pane split` sends `terminal.show`, `tab close` the verb of `pane close`; the others ask only the server. `status` and `ping` send `hello`.
            case .notBuilt, .pane, .hello: continue
            default: Issue.record("\(path) is built without a channel verb")
            }
        }
    }

    @MainActor private func leaves(_ type: ParsableCommand.Type) -> [ParsableCommand.Type] {
        let children = type.configuration.subcommands
        return children.isEmpty ? [type] : children.flatMap(leaves)
    }

    @Test @MainActor func everyChannelRouteHasACommandThatSendsIt() throws {
        for type in leaves(BattyCLI.self) {
            // A hidden command has no path.
            guard let path = RemoteTerminalRouter.verbPath(of: type) else {
                #expect(!type.configuration.shouldDisplay, "\(type)")
                continue
            }
            // The verbs that aren't sent in every form.
            let arguments = switch path {
            case "project create": ["--from-session"]
            case "bell clear": [String]()
            default: RemoteTerminalRouterTests.arguments[path] ?? []
            }
            let command = try #require(try BattyCLI.parseAsRoot(path.split(separator: " ").map(String.init) + arguments) as ParsableCommand?)
            let isSent = switch RemoteVerbTable.rules[path] {
            case .client(.channel), .client(.terminalOutput): true
            default: false
            }
            if isSent {
                #expect(try (command as? any ChannelCommand)?.channelRequest().verb.commandPath == path)
            } else {
                #expect(!(command is any ChannelCommand), "\(path)")
            }
            #expect((command is any RemotePaneCommand) == RemoteVerbTableTests.paneClient.contains(path), "\(path)")
        }
    }
}
