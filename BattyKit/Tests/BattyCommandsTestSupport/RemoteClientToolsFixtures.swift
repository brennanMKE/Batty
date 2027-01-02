// RemoteClientToolsFixtures.swift

import BattyChannelCore
import BattyCLICore
@testable import BattyCLITestSupport
import Foundation
import Testing
@testable import batty

nonisolated enum RemoteClientToolsFixtures {
    /// What Batty 1.6.10 answered: the verbs that later versions added are missing.
    static let older: [ChannelVerb] = [
        .hello, .id, .list, .sessionInfo, .notify, .projectCreate, .projectEdit, .sessionRename, .sessionSet, .tabRename,
        .backgroundApply, .backgroundList, .sessionRemind, .reminderList, .reminderCancel, .sessionMute, .sessionUnmute, .terminalShow,
    ]

    static func answering(_ verbs: [ChannelVerb], app: String = "Batty/1.6.10") throws -> ScriptedChannelTransport {
        ScriptedChannelTransport(result: try ChannelJSON(encoding: ChannelHello(handled: verbs)), app: app)
    }

    static func tools(_ transport: ScriptedChannelTransport) throws -> RemoteClientTools {
        RemoteClientTools(try #require(RemoteClientStatus.report(environment: AgentContextNoteFixtures.belfry, channel: transport)))
    }
}
