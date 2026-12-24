// RemoteVerbChannelTests.swift

import ArgumentParser
@testable import BattyChannelCore
import BattyCLICore
import Testing
@testable import batty

/// Holds the remote-terminal table and the channel's verbs to each other.
nonisolated struct RemoteVerbChannelTests {
    /// `terminal show` gets its command with #1234 part C.
    @Test func everyChannelVerbIsAClientVerb() {
        for verb in ChannelVerb.allCases where verb != .hello && verb != .terminalShow {
            guard case .client = RemoteVerbTable.rules[verb.commandPath] else {
                Issue.record("\(verb.commandPath) is not a client verb")
                continue
            }
        }
    }

    @Test func terminalShowIsNotOfferedYet() {
        #expect(RemoteVerbTable.rules["terminal show"] == nil)
        #expect(!CapabilitiesCommand.verbs().contains { $0.name.hasPrefix("terminal") })
    }

    @Test func everyClientVerbHasAChannelVerbOrIsMarkedNotBuilt() {
        let channel = Set(ChannelVerb.allCases.map(\.commandPath))
        for (path, rule) in RemoteVerbTable.rules {
            guard case let .client(route) = rule, !channel.contains(path) else { continue }
            guard case .notBuilt = route else {
                Issue.record("\(path) is built without a channel verb")
                continue
            }
        }
    }

    @MainActor private func leaves(_ type: ParsableCommand.Type) -> [ParsableCommand.Type] {
        let children = type.configuration.subcommands
        return children.isEmpty ? [type] : children.flatMap(leaves)
    }

    @Test @MainActor func everyChannelRouteHasACommandThatSendsIt() throws {
        for type in leaves(BattyCLI.self) {
            let path = try #require(RemoteTerminalRouter.verbPath(of: type))
            // The one verb that is sent in only one of its forms.
            let arguments = path == "project create" ? ["--from-session"] : RemoteTerminalRouterTests.arguments[path] ?? []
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
        }
    }
}
