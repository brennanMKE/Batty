// RemoteCLIAgentsTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
@testable import batty
import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// `batty remote list --agents` (#1311).
@MainActor
struct RemoteCLIAgentsTests {
    private typealias F = RemoteCLIFixture
    private typealias A = RemoteNamedAgentFixtures

    private static let now = RemoteTerminalListModelFixtures.now

    private func list(_ f: RemoteCLIFixture, _ request: RemoteListRequest = RemoteListRequest(server: "gordon", agents: true)) async throws -> RemoteListReply {
        try await f.store.remoteListForCLI(request, now: Self.now).get()
    }

    private func keys(_ terminal: RemoteTerminalPayload) throws -> Set<String> {
        Set(try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(terminal)) as? [String: Any]).keys)
    }

    @Test func agentsListsOnlyAgents() async throws {
        let f = F()
        defer { f.tearDown() }
        f.list([F.terminal("plain"), A.agent("unnamed", name: nil), A.agent("theirs", mine: false), A.agent("orphan", parent: nil),
                A.agent("aws"), A.agent("done", name: "Homelab", state: .exited(code: 1))])
        f.device()
        let reply = try await list(f)
        #expect(reply.terminals.map(\.id) == ["aws", "done"])
        #expect(reply.terminals.map(\.agent) == ["AWS", "Homelab"])
        #expect(reply.errors.isEmpty)
        #expect(try await list(f, RemoteListRequest(server: "gordon")).terminals.count == 6)
    }

    @Test func allServersAndTheirErrorsStay() async throws {
        let f = F()
        defer { f.tearDown() }
        f.list([A.agent("aws")])
        f.device()
        f.calls.answer("terminals", pin: F.joe.pin, with: .failure(.transport(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost, message: "refused")))
        let reply = try await list(f, RemoteListRequest(agents: true))
        #expect(reply.terminals.map(\.id) == ["aws"])
        #expect(reply.errors.map(\.server) == ["joe"])
    }

    /// Without this Mac's key an empty list would say that there are none.
    @Test func withoutTheKeyItSaysSo() async throws {
        let f = F()
        defer { f.tearDown() }
        f.list([A.agent("aws")])
        f.calls.answer("device", pin: F.gordon.pin, with: .failure(.transport(domain: NSURLErrorDomain, code: NSURLErrorTimedOut, message: "late")))
        let reply = try await list(f)
        #expect(reply.terminals.isEmpty)
        #expect(reply.errors.map(\.server) == ["gordon"])
        #expect(try await list(f, RemoteListRequest(server: "gordon")).errors.isEmpty)
    }

    @Test func theJSONHasNameAndState() async throws {
        let f = F()
        defer { f.tearDown() }
        var busy = A.agent("busy", name: "Batty", lastOutput: -5)
        busy.status = TerminalStatus(schema: RemoteAgentStatus.schema, body: RemoteAgentStatusTests.body("busy", -60))
        var idle = A.agent("idle", name: "Website", lastOutput: -5)
        idle.status = TerminalStatus(schema: RemoteAgentStatus.schema, body: RemoteAgentStatusTests.body("idle", -60))
        f.list([busy, idle, A.agent("asks", attention: .init(level: .approval, reason: "push to main?")), A.agent("quiet", name: "Quiet")])
        f.device()
        let reply = try await list(f)
        let byID = Dictionary(uniqueKeysWithValues: reply.terminals.map { ($0.id, $0) })
        #expect(byID["busy"].map { [$0.agent, $0.agentState, $0.attentionReason] } == ["Batty", "busy", nil])
        #expect(byID["idle"].map { [$0.agent, $0.agentState, $0.attentionReason] } == ["Website", "idle", nil])
        #expect(byID["asks"].map { [$0.agent, $0.agentState, $0.attention, $0.attentionReason] } == ["AWS", nil, "approval", "push to main?"])
        #expect(byID["quiet"].map { [$0.agent, $0.agentState, $0.attentionReason] } == ["Quiet", nil, nil])
        #expect(try keys(#require(byID["quiet"])).isDisjoint(with: ["agentState", "attentionReason"]))
        #expect(reply.note == RemoteListReply.agentNote)
    }

    /// Busy and what the reason was belong to one that runs.
    @Test func anEndedAgentAsksForNothing() async throws {
        let f = F()
        defer { f.tearDown() }
        f.list([A.agent("done", state: .exited(code: 1), attention: .init(level: .approval, reason: "push?"))])
        f.device()
        let reply = try await list(f)
        #expect(reply.terminals.map(\.attentionReason) == [nil])
        #expect(RemoteCLI.agentsText(reply) == "gordon\tdone\texited(1)\t-\tAWS\t/Developer/AWS\t-\t-\n")
    }

    @Test func aPlainTerminalGetsNoNewKeys() async throws {
        let f = F()
        defer { f.tearDown() }
        var asking = F.terminal("plain")
        asking.attention = .init(level: .question, reason: "why?")
        asking.status = TerminalStatus(schema: RemoteAgentStatus.schema, body: #"{"state":"idle"}"#)
        asking.labels = [RemoteNamedAgent.label: "AWS"]
        f.list([asking])
        f.device()
        let reply = try await list(f, RemoteListRequest(server: "gordon"))
        #expect(try keys(#require(reply.terminals.first)).isDisjoint(with: ["agent", "agentState", "attentionReason"]))
        #expect(reply.note == nil)
        let json = try #require(RemoteCLI.jsonText(reply))
        #expect(!json.contains("\"note\""))
    }

    @Test func theAgentsWordsAreCleanedAndComeLast() async throws {
        let f = F()
        defer { f.tearDown() }
        var hostile = A.agent("a1", name: "AWS\u{1B}[2J\n\u{202E}\u{200B}", attention: .init(level: .question, reason: "a\tb\ngordon\ta2\u{2028}\u{7}"), controller: "Joe's Mac")
        hostile.workingDirectory = "/src\u{1B}]0;x\u{7}\n"
        f.list([hostile])
        f.device()
        let reply = try await list(f)
        #expect(reply.terminals.first?.agent == "AWS[2J")
        #expect(reply.terminals.first?.attentionReason == "a b gordon a2")
        #expect(RemoteCLI.agentsText(reply) == "gordon\ta1\trunning\tother\tAWS[2J\t/src]0;x\tquestion\ta b gordon a2\n")
    }

    @Test func theFlagIsSentAndAnOlderAppIsNoticed() throws {
        let command = try RemoteListCommand.parse(["--agents"])
        #expect(command.request == RemoteListRequest(agents: true))
        #expect(try RemoteListCommand.parse([]).request.agents == nil)
        let plain = RemoteTerminalPayload(
            server: "gordon", id: "t1", title: "zsh", workingDirectory: nil, command: nil, state: "running", exitCode: nil,
            purpose: "interactive", creator: nil, controlledHere: false, controlled: false, observerCount: 0,
            createdAt: "2026-12-10T00:00:00Z", lastOutputAt: nil, lastInputAt: nil, lastAttentionAt: nil, attention: "none", labels: [:], openTabID: nil)
        let reply = RemoteListReply(terminals: [plain], errors: [])
        #expect(RemoteListCommand.ignoredAgentsError(request: command.request, reply: reply) == "this Batty ignored --agents; update Batty")
        #expect(RemoteListCommand.ignoredAgentsError(request: RemoteListRequest(), reply: reply) == nil)
        #expect(RemoteListCommand.ignoredAgentsError(request: command.request, reply: RemoteListReply(terminals: [], errors: [])) == nil)
    }
}
