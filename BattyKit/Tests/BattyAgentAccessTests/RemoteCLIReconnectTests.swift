// RemoteCLIReconnectTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

private typealias F = RemoteCLIFixture

@MainActor
private func fixture(agentControl: Bool = false) -> RemoteCLIFixture {
    let f = RemoteCLIFixture(agentControl: agentControl)
    f.store.belfryClientName = "batty"
    return f
}

private extension Result {
    var failure: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}

@MainActor
struct RemoteCLIListTests {
    @Test func jsonCarriesClientTagsOwnDisconnected() async throws {
        let f = fixture()
        defer { f.tearDown() }
        f.list([
            F.terminal("mine", purpose: .interactive, tags: ["build"]),
            F.terminal("theirs", creator: .device(name: "Joe", keyHash: "dd44"), purpose: .interactive),
        ])
        f.device()
        let reply = try await f.store.remoteListForCLI(RemoteListRequest(server: "gordon")).get()
        let mine = try #require(reply.terminals.first { $0.id == "mine" })
        #expect(mine.client == "batty")
        #expect(mine.tags == ["build"])
        #expect(mine.own == true)
        #expect(mine.disconnected == true)
        let theirs = try #require(reply.terminals.first { $0.id == "theirs" })
        #expect(theirs.own == nil)
        #expect(theirs.disconnected == nil)
        #expect(theirs.tags == nil)

        let plain = RemoteTerminalPayload(
            server: "gordon", id: "t1", title: "zsh", workingDirectory: nil, command: nil, state: "running", exitCode: nil,
            purpose: "interactive", creator: nil, controlledHere: false, controlled: false, observerCount: 0,
            createdAt: "2026-12-10T00:00:00Z", lastOutputAt: nil, lastInputAt: nil, lastAttentionAt: nil, attention: "none", labels: [:], openTabID: nil)
        let keys = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(plain)) as? [String: Any]).keys
        for key in ["client", "tags", "own", "disconnected"] {
            #expect(!keys.contains(key))
        }
    }

    @Test func disconnectedFilterMatchesPopoverRule() async throws {
        let f = fixture()
        defer { f.tearDown() }
        let mine = TerminalCreator.device(name: "Batty", keyHash: F.me)
        let fixtures = [
            F.terminal("in-free", purpose: .interactive),
            F.terminal("in-stale", controlledBy: mine, purpose: .interactive),
            F.terminal("out-agent", purpose: .agent),
            F.terminal("out-exited", state: .exited(code: 0), purpose: .interactive),
            F.terminal("out-controlled", purpose: .interactive, controller: "Joe's Mac"),
            F.terminal("out-shown", purpose: .interactive),
            F.terminal("out-other-key", creator: .device(name: "Joe", keyHash: "dd44"), purpose: .interactive),
            F.terminal("out-other-client", client: "agora", purpose: .interactive),
        ]
        let shown = RemoteServerRef(pin: F.gordon.pin, name: "gordon")
        _ = try #require(f.store.openRemoteTerminal(f.store.remoteTabSpecFactory(shown, .attach(terminalID: "out-shown", role: .observer)), inPaneID: f.pane.id))
        f.list(fixtures)
        f.device()
        let reply = try await f.store.remoteListForCLI(RemoteListRequest(server: "gordon", disconnected: true)).get()
        let ids = Set(reply.terminals.map(\.id))
        #expect(ids == ["in-free", "in-stale"])
        let byRule = fixtures.filter {
            RemoteTerminalOwnership.listsAsDisconnected($0, myKeyHash: F.me, myClient: "batty", shownHere: $0.id == "out-shown")
        }
        #expect(ids == Set(byRule.map(\.id)))
        let open = f.store.remoteCLIOpenTabs()
        #expect(ids == Set(AppStateStore.remoteCLIDisconnected(fixtures, pin: F.gordon.pin, keyHash: F.me, client: "batty", open: open).map(\.id)))
    }

    @Test func ownFilterKeepsOnlyOwn() async throws {
        let f = fixture()
        defer { f.tearDown() }
        f.list([F.terminal("mine"), F.terminal("theirs", creator: .device(name: "Joe", keyHash: "dd44"))])
        f.device()
        let reply = try await f.store.remoteListForCLI(RemoteListRequest(server: "gordon", own: true)).get()
        #expect(reply.terminals.map(\.id) == ["mine"])
    }

    @Test func tagFilterNeedsEveryTag() async throws {
        let f = fixture()
        defer { f.tearDown() }
        f.list([F.terminal("abc", tags: ["a", "b", "c"]), F.terminal("a", tags: ["a"]), F.terminal("none")])
        let reply = try await f.store.remoteListForCLI(RemoteListRequest(server: "gordon", tags: ["a", "b"])).get()
        #expect(reply.terminals.map(\.id) == ["abc"])
    }

    @Test func filtersKeepServerErrors() async throws {
        let f = fixture()
        defer { f.tearDown() }
        f.list([F.terminal("t1", purpose: .interactive)])
        f.device()
        f.calls.answer("terminals", pin: F.joe.pin, with: .failure(.transport(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost, message: "refused")))
        let reply = try await f.store.remoteListForCLI(RemoteListRequest(disconnected: true)).get()
        #expect(reply.terminals.map(\.id) == ["t1"])
        #expect(reply.errors.map(\.server) == ["joe"])
    }
}

@MainActor
struct RemoteCLIAttachTests {
    @Test func lastPicksNewestDisconnected() async throws {
        let f = fixture(agentControl: true)
        defer { f.tearDown() }
        let base = F.now
        f.list([
            F.terminal("input", purpose: .interactive, lastInputAt: base.addingTimeInterval(60), lastOutputAt: base),
            F.terminal("busy", purpose: .interactive, controller: "Joe's Mac", lastInputAt: base.addingTimeInterval(600)),
        ])
        f.list([
            F.terminal("output", purpose: .interactive, lastInputAt: nil, lastOutputAt: base.addingTimeInterval(30)),
            // Newer output, but its input is older: input counts first.
            F.terminal("typed-earlier", purpose: .interactive, lastInputAt: base.addingTimeInterval(10), lastOutputAt: base.addingTimeInterval(300)),
        ], on: F.joe)
        f.device()
        f.device(on: F.joe)
        let reply = try await f.store.remoteAttachForCLI(RemoteAttachRequest(terminalID: nil, observe: false, paneID: f.pane.id, last: true)).get()
        #expect(reply.terminalID == "input")
        #expect(reply.role == "controller")
        #expect(f.specs.last?.0.pin == F.gordon.pin)
        #expect(f.specs.last?.1 == .attach(terminalID: "input", role: .controller))
    }

    @Test func lastWithNothingDisconnectedFails() async {
        let f = fixture(agentControl: true)
        defer { f.tearDown() }
        f.list([F.terminal("agent", purpose: .agent)])
        f.list([], on: F.joe)
        f.device()
        let refusal = await f.store.remoteAttachForCLI(RemoteAttachRequest(terminalID: nil, observe: false, paneID: f.pane.id, last: true)).failure
        #expect(refusal?.kind == RemoteErrorPayload.nothingToReconnectKind)
        #expect(refusal?.exitCode == 4)
        #expect(f.specs.isEmpty)
    }

    @Test func lastRefusesAnUnknownKindTerminal() async {
        let f = fixture(agentControl: true)
        defer { f.tearDown() }
        var terminal = F.terminal("svc", purpose: .interactive, lastInputAt: F.now)
        terminal.kind = .unknown("service")
        f.list([terminal])
        f.list([], on: F.joe)
        f.device()
        f.device(on: F.joe)
        let refusal = await f.store.remoteAttachForCLI(RemoteAttachRequest(terminalID: nil, observe: false, paneID: f.pane.id, last: true)).failure
        #expect(refusal?.kind == RemoteErrorPayload.notAttachableKind)
        #expect(f.specs.isEmpty)
    }

    @Test func lastRespectsServer() async throws {
        let f = fixture(agentControl: true)
        defer { f.tearDown() }
        f.list([F.terminal("gordon-new", purpose: .interactive, lastInputAt: F.now.addingTimeInterval(600))])
        f.list([F.terminal("joe-old", purpose: .interactive)], on: F.joe)
        f.device()
        f.device(on: F.joe)
        let reply = try await f.store.remoteAttachForCLI(RemoteAttachRequest(server: "joe", terminalID: nil, observe: false, paneID: f.pane.id, last: true)).get()
        #expect(reply.terminalID == "joe-old")
        #expect(reply.server == "joe")
    }

    @Test func lastControllerNeedsAgentControl() async throws {
        let f = fixture(agentControl: false)
        defer { f.tearDown() }
        f.list([F.terminal("t1", purpose: .interactive)])
        f.list([], on: F.joe)
        f.device()
        let refusal = await f.store.remoteAttachForCLI(RemoteAttachRequest(terminalID: nil, observe: false, paneID: f.pane.id, last: true)).failure
        #expect(refusal?.kind == RemoteErrorPayload.agentControlOffKind)
        #expect(f.specs.isEmpty)
        let reply = try await f.store.remoteAttachForCLI(RemoteAttachRequest(terminalID: nil, observe: true, paneID: f.pane.id, last: true)).get()
        #expect(reply.role == "observer")
        #expect(f.specs.last?.1 == .attach(terminalID: "t1", role: .observer))
    }

    @Test func idAndLastTogetherRefused() async {
        let f = fixture(agentControl: true)
        defer { f.tearDown() }
        let both = await f.store.remoteAttachForCLI(RemoteAttachRequest(terminalID: "t1", observe: true, last: true)).failure
        #expect(both?.kind == "invalid-request")
        #expect(both?.message == "give a terminal id or --last, not both")
        let neither = await f.store.remoteAttachForCLI(RemoteAttachRequest(terminalID: nil, observe: true)).failure
        #expect(neither?.kind == "invalid-request")
        #expect(f.calls.calls.isEmpty)
    }
}

@MainActor
struct RemoteCLIOpenTests {
    @Test func rejectsInvalidTagBeforeCreate() async {
        let thirtyThree = (0..<33).map { "t\($0)" }
        let thirtyOne = (0..<31).map { "t\($0)" }
        let cases: [RemoteOpenRequest] = [
            RemoteOpenRequest(server: "gordon", tags: ["Bad Tag"]),
            RemoteOpenRequest(server: "gordon", tags: thirtyThree),
            RemoteOpenRequest(server: "gordon", agentTerminal: ["name": "x", "agent": "codex"], tags: thirtyOne),
        ]
        for request in cases {
            let f = fixture(agentControl: true)
            let refusal = await f.store.remoteOpenForCLI(request).failure
            #expect(refusal?.kind == "invalid-request")
            #expect(refusal?.message.hasPrefix("--tag: ") == true)
            #expect(!f.calls.calls.contains { $0.kind == "create" })
            #expect(f.calls.calls.isEmpty)
            #expect(f.specs.isEmpty)
            f.tearDown()
        }
    }

    @Test func sendsUserTagsWithAgentTags() async throws {
        for (request, expected) in [
            (RemoteOpenRequest(server: "gordon", agentTerminal: ["name": "x", "agent": "codex"], tags: ["build"]), ["agent", "agent.codex", "build"]),
            (RemoteOpenRequest(server: "gordon", tags: ["build"]), ["build"]),
        ] {
            let f = fixture(agentControl: true)
            f.calls.answer("create", pin: F.gordon.pin, with: .success(.created(F.terminal("t5"), usage: nil)))
            var request = request
            request.paneID = f.pane.id
            _ = try await f.store.remoteOpenForCLI(request).get()
            guard case .create(_, let body)? = f.calls.calls.last else {
                Issue.record("no create call")
                f.tearDown()
                continue
            }
            #expect(body.tags == expected)
            f.tearDown()
        }
    }
}
