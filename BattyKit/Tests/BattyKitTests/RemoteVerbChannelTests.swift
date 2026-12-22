// RemoteVerbChannelTests.swift

@testable import BattyChannelCore
import BattyCLICore
import Testing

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
            guard case .notBuilt = route else {
                Issue.record("\(path) is built without a channel verb")
                continue
            }
        }
    }
}
