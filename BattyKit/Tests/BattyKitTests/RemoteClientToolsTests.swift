// RemoteClientToolsTests.swift

import BattyChannelCore
import BattyCLICore
import BattyXPCCore
import Foundation
import Testing
@testable import batty
@testable import BattyKit

struct RemoteClientToolsTests {
    /// What Batty 1.6.10 answered: the verbs that later versions added are missing.
    nonisolated static let older: [ChannelVerb] = [
        .hello, .id, .list, .sessionInfo, .notify, .projectCreate, .projectEdit, .sessionRename, .sessionSet, .tabRename,
        .backgroundApply, .backgroundList, .sessionRemind, .reminderList, .reminderCancel, .sessionMute, .sessionUnmute, .terminalShow,
    ]

    nonisolated static func answering(_ verbs: [ChannelVerb], app: String = "Batty/1.6.10") throws -> ScriptedChannelTransport {
        ScriptedChannelTransport(result: try ChannelJSON(encoding: ChannelHello(handled: verbs)), app: app)
    }

    nonisolated static func tools(_ transport: ScriptedChannelTransport) throws -> RemoteClientTools {
        RemoteClientTools(try #require(RemoteClientStatus.report(environment: AgentContextNoteRemoteRefusalTests.belfry, channel: transport)))
    }

    private func payload(_ tools: RemoteClientTools?) -> CapabilitiesPayload {
        CapabilitiesCommand.buildPayload(flags: MCPToolGroupsTests.remoteOn, client: tools)
    }

    private func client(_ payload: CapabilitiesPayload) -> Set<String> {
        Set(payload.verbs.filter { $0.remoteTerminal == .client }.map(\.name))
    }

    /// Every verb of the table that is for the user's Batty.
    private var all: Set<String> { client(payload(nil)) }

    @Test func acceptedVerbsAreClient() throws {
        let marked = payload(try Self.tools(Self.answering(AppStateStore.programRequestVerbs, app: "Batty/1.6.11")))
        #expect(client(marked) == all)
        #expect(marked.verbs == payload(nil).verbs)
        #expect(marked.client == CapabilitiesClientPayload(answers: true, status: "ok", mac: "MacBook", app: "Batty/1.6.11", reason: nil))
    }

    @Test func aVerbTheOldBattyLacksIsRefusedWithItsVersion() throws {
        let marked = payload(try Self.tools(Self.answering(Self.older)))
        let gone: Set<String> = ["tab new", "new", "project list", "project open", "pane focus", "tab focus", "session focus", "pane hide", "pane show",
                                 "session close", "bell list", "bell clear", "bell jump"]
        #expect(all.subtracting(client(marked)) == gone)
        #expect(marked.verbs.filter { gone.contains($0.name) }.allSatisfy { $0.remoteTerminal == .refused })
        let reason = try #require(marked.client?.reason)
        #expect(reason.hasPrefix("Batty 1.6.10 on MacBook can't do these; update it there: "))
        for verb in gone { #expect(reason.contains("`\(verb)`")) }
        #expect(!reason.contains("`remote list`"))
    }

    @Test(arguments: [RemoteChannelOutcome.noClient, .noAnswer, .unknown, .pending, .unreachable, .limited(anotherIsPending: true, retryAfterSeconds: nil), .notPermitted])
    func aSleepingMacKeepsTheWholeList(outcome: RemoteChannelOutcome) throws {
        let marked = payload(try Self.tools(ScriptedChannelTransport(outcome)))
        #expect(client(marked) == all)
        #expect(marked.client?.answers == false)
        #expect(marked.client?.reason?.isEmpty == false && marked.client?.reason?.hasPrefix("batty: ") == false)
    }

    /// What needs nothing of that Batty reads the server's Belfry, so it goes on working.
    private static let needNothing: Set<String> = ["notify", "status", "ping", "pane close", "tab close", "pane wait", "pane state", "pane output",
                                                   "server list", "server wait", "server stop"]

    @Test func neverLeavesWhatNeedsNothing() throws {
        let marked = payload(try Self.tools(ScriptedChannelTransport(status: .off, app: nil, mac: nil)))
        // Never declines `notify` too.
        #expect(client(marked) == Self.needNothing.subtracting(["notify"]))
        #expect(marked.client?.reason == ChannelAnswer(id: nil, status: .off).problem(verb: .hello))
    }

    @Test(arguments: [(RemoteChannelOutcome.hostLacksChannel, "Belfry on cameron can't"), (.clientLacksChannel(app: "Batty/1.6.4"), "Batty 1.6.4 on the Mac")])
    func aTooOldBelfryLeavesNotify(outcome: RemoteChannelOutcome, reason: String) throws {
        let marked = payload(try Self.tools(ScriptedChannelTransport(outcome)))
        #expect(client(marked) == Self.needNothing)
        #expect(marked.client?.reason?.hasPrefix(reason) == true)
    }

    @Test func anAnswerThatCannotBeReadKeepsTheWholeList() throws {
        let marked = payload(try Self.tools(ScriptedChannelTransport()))
        #expect(client(marked) == all)
    }

    @Test func everyClientVerbNamesWhatItNeeds() throws {
        let accepted = Set(AppStateStore.programRequestVerbs.map { $0.rawValue.replacingOccurrences(of: ".", with: " ") })
        for (path, rule) in RemoteVerbTable.rules {
            guard case .client = rule else {
                #expect(RemoteVerbTable.clientNeed(of: path) == nil, "\(path)")
                continue
            }
            let need = try #require(RemoteVerbTable.clientNeed(of: path), "\(path) doesn't say what it needs")
            if case .verb(let name) = need { #expect(accepted.contains(name), "\(path) needs \(name)") }
        }
    }

    @Test func aVerbOfANewerBattyKeepsItsMark() throws {
        let known = try #require(payload(nil).verbs.first { $0.name == "id" })
        let newer = CapabilitiesVerbPayload(name: "later verb", abstract: "", aliases: [], inputSchema: .empty, annotations: known.annotations, remoteTerminal: .client)
        let never = try Self.tools(ScriptedChannelTransport(status: .off))
        #expect(never.place(of: newer, channelIsBuilt: true) == .client)
        // Refused by the table here, but not by the newer one.
        let current = try Self.tools(Self.answering(ChannelVerb.allCases))
        let refused = try #require(payload(nil).verbs.first { $0.name == "remote list" })
        #expect(current.place(of: refused, channelIsBuilt: true) == .refused)
        #expect(current.place(of: refused.placed(.client), channelIsBuilt: true) == .client)
    }
}
