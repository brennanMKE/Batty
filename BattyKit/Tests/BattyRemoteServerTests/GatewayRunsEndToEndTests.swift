// GatewayRunsEndToEndTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BattyGatewayCore
import BelfryIdentity
import BelfryProtocol
import BelfryServer
import Foundation
import GatewayProtocol
import Testing

/// The run calls through the real gateway against a `BelfryServer` that keeps runs, on 127.0.0.1.
nonisolated struct GatewayRunsEndToEndTests {
    static let serverTab = "11111111-1111-4111-8111-111111111111"
    static let testsTab = "22222222-2222-4222-8222-222222222222"
    static let shellTab = "33333333-3333-4333-8333-333333333333"
    static let project = BelfryProject(id: "0B8F3C1E-6A55-4C0E-9D0C-3F5A7C1B2D4E", name: "Web", folder: "/", tabs: [
        BelfryProject.Tab(id: serverTab, title: "Server", command: "make serve"),
        BelfryProject.Tab(id: testsTab, title: "Tests", command: "swift test"),
        BelfryProject.Tab(id: shellTab, title: "Shell"),
    ])
    static let typed = ["make serve\n", "swift test\n"]
    static var definition: RunDefinition { RunDefinition(inline: project.json) }
    static var request: RunStartRequest {
        RunStartRequest(definition: definition, commandsHash: ProjectRuns.commandsHash(for: project), client: "batty",
                        labels: ["batty.project": project.id.lowercased()], tags: ["reattach"])
    }

    private func start(_ target: GatewayServerTarget, adopt: Bool? = nil) -> GatewayCall {
        var request = Self.request
        request.adopt = adopt
        return .runStart(target, projectID: Self.project.id, request)
    }

    private func started(_ result: Result<GatewayReply, GatewayCallError>) throws -> GatewayRunStarted {
        guard case .success(.runStarted(let started)) = result else { throw Unexpected(result: "\(result)") }
        return started
    }

    private func refusal(_ result: Result<GatewayReply, GatewayCallError>) throws -> RunRefusal {
        guard case .failure(.runRefused(let refusal)) = result else { throw Unexpected(result: "\(result)") }
        return refusal
    }

    private struct Unexpected: Error { var result: String }

    /// Stops the server also when `body` throws.
    private func withServer(permissions: DevicePermissions = .standard, runs: Bool = true, _ body: (EndToEndHarness) async throws -> Void) async throws {
        let harness = try await EndToEndHarness(permissions: permissions, runs: runs)
        do {
            try await body(harness)
        } catch {
            await harness.shutdown()
            throw error
        }
        await harness.shutdown()
    }

    @Test func startTypesEachCommandOnceAndASecondStartTypesNothing() async throws {
        try await withServer { harness in
            let first = try started(await harness.call(start(harness.target)))
            #expect(first.started && !first.adopted)
            #expect(first.results.map(\.slot) == Self.project.tabs.map(\.id))
            #expect(first.results.map(\.status) == [201, 201, 201])
            #expect(first.results.compactMap(\.terminal).map(\.description) == ["Server", "Tests", "Shell"])
            #expect(first.results.first?.terminal?.client == "batty")
            #expect(first.results.first?.terminal?.tags == ["reattach"])
            #expect(first.run.state == .running)
            #expect(first.run.slots.map(\.command) == ["make serve", "swift test", nil])
            #expect(harness.provider.typed == Self.typed)
            let second = try started(await harness.call(start(harness.target)))
            #expect(!second.started && second.results.isEmpty)
            #expect(second.run.id == first.run.id)
            #expect(harness.provider.typed == Self.typed)
            guard case .success(.runs(let list)) = await harness.call(.runs(harness.target)) else {
                Issue.record("expected the runs")
                return
            }
            #expect(list.runs.map(\.id) == [first.run.id])
            #expect(list.runs.first?.members == RunMemberCounts(total: 3, running: 3))
        }
    }

    @Test func twoMacsStartingAtOnceMakeOneRun() async throws {
        try await withServer { harness in
            let other = try harness.otherMac()
            async let here = harness.call(start(harness.target))
            async let there = other.call(start(other.target))
            let both = [try started(await here), try started(await there)]
            #expect(both.filter(\.started).count == 1)
            #expect(Set(both.map(\.run.id)).count == 1)
            #expect(harness.provider.typed == Self.typed)
        }
    }

    @Test func aStartReplyHoldsNoSecrets() async throws {
        try await withServer { harness in
            let result = await harness.call(start(harness.target))
            let reply = String(decoding: try BelfryJSON.encoder().encode(try result.get()), as: UTF8.self)
            for terminal in try started(result).results.compactMap(\.terminal) {
                let secrets = try #require(await harness.provider.secrets(for: terminal.id))
                #expect(!reply.contains(secrets.control.value))
                #expect(!reply.contains(secrets.status.value))
                // The search would find them, however JSON writes them.
                let whole = String(decoding: try BelfryJSON.encoder().encode(CreatedTerminal(terminal: terminal, secrets: secrets)), as: UTF8.self)
                #expect(whole.contains(secrets.control.value) && whole.contains(secrets.status.value))
            }
            #expect(await harness.provider.terminals().count == 3)
        }
    }

    /// The app stops waiting while the server is starting the terminals.
    @Test func aStartWhoseAnswerIsLostIsOpenAndASecondOneFindsItsRun() async throws {
        try await withServer { harness in
            let gate = TestTeardownReapGate()
            harness.provider.holdNextAnswer(at: gate)
            let client = harness.client
            let call = start(harness.target)
            let lost = Task { () -> GatewayCallError? in
                do throws(GatewayCallError) {
                    _ = try await client.call(call)
                    return nil
                } catch {
                    return error
                }
            }
            #expect(await harness.provider.created.next() == "t1")
            lost.cancel()
            let error = try #require(await lost.value)
            #expect(error.leavesOutcomeOpen)
            #expect(RemoteTerminalError(error, operation: .runStart, serverName: "gordon").kind == .unanswered)
            async let again = harness.call(call)
            gate.open()
            let second = try started(await again)
            #expect(!second.started)
            #expect(second.run.slots.map(\.state) == [.running, .running, .running])
            #expect(harness.provider.typed == Self.typed)
        }
    }

    @Test func theHelperPassesAStartsID() async throws {
        #expect(await GatewayClient(opener: GatewaySocketPairOpener(), clock: TestClock()).passesStartIDs() == nil)
        try await withServer { harness in
            #expect(await harness.client.passesStartIDs() == true)
            guard case .success(.info(let info)) = await harness.call(.info(harness.target)) else {
                Issue.record("expected the server's info")
                return
            }
            #expect(info.offers(ServerCapability.projectsRunsStartOnce))
        }
    }

    /// The same Restart twice, the second after its terminal ended, on the helper's real way.
    @Test func theHelperPassesARestartsGuards() async throws {
        #expect(await GatewayClient(opener: GatewaySocketPairOpener(), clock: TestClock()).passesRestartGuards() == nil)
        try await withServer { harness in
            #expect(await harness.client.passesRestartGuards() == true)
            guard case .success(.info(let info)) = await harness.call(.info(harness.target)) else {
                Issue.record("expected the server's info")
                return
            }
            #expect(info.offers(ServerCapability.projectsRunsRestartOnce) && info.offers(ServerCapability.projectsRunsRestartReplaces))
        }
    }

    /// In the list, in the run and on the stream, on the helper's real way.
    @Test func theHelperPassesOnWhatWasNotTyped() async throws {
        #expect(await !GatewayClient(opener: GatewaySocketPairOpener(), clock: TestClock()).passesInputNotTyped())
        try await withServer { harness in
            #expect(await harness.client.passesInputNotTyped())
            guard case .success(.info(let info)) = await harness.call(.info(harness.target)) else {
                Issue.record("expected the server's info")
                return
            }
            #expect(info.offers(ServerCapability.terminalsInputPaste))
            let run = try started(await harness.call(start(harness.target))).run
            let id = try #require(run.slots.first?.terminal)
            let events = AsyncMailbox<GatewayStreamEvent>()
            let stream = harness.client.openStream(target: harness.target, terminalID: id, role: .controller, ifUncontrolled: false, since: nil, resume: false, accepts: [], app: nil) { events.put($0) }
            defer { stream.close() }
            #expect(await events.next { if case .frame(.replayEnd) = $0 { true } else { false } } != nil)
            let skipped = InputNotTyped(reason: InputNotTyped.Reason.tab, bytes: 12)
            harness.provider.leaveUntyped(id, skipped)
            #expect(await events.next { $0 == .frame(.metadata(TerminalMetadata(inputNotTyped: skipped))) } != nil)
            guard case .success(.terminals(let list)) = await harness.call(.terminals(harness.target, labels: [:])),
                  case .success(.run(let status)) = await harness.call(.run(harness.target, projectID: Self.project.id)) else {
                Issue.record("expected the list and the run")
                return
            }
            #expect(list.first { $0.id == id }?.inputNotTyped == skipped)
            #expect(status.slots.first { $0.terminal == id }?.inputNotTyped == skipped)
        }
    }

    @Test func terminalsWithoutARunRefuseAStartAndAdoptingTypesNothing() async throws {
        try await withServer { harness in
            harness.provider.add("old1", creator: harness.creator, replay: Data(), outputOffset: 0, labels: ["batty.project": Self.project.id.lowercased()])
            harness.provider.add("old2", creator: harness.creator, replay: Data(), outputOffset: 0, labels: ["batty.project": Self.project.id.lowercased()])
            let refused = try refusal(await harness.call(start(harness.target)))
            #expect(refused.reason == RunRefusal.Reason.running)
            #expect(refused.terminals == ["old1", "old2"])
            let adopted = try started(await harness.call(start(harness.target, adopt: true)))
            #expect(adopted.started && adopted.adopted && adopted.results.isEmpty)
            #expect(adopted.run.slots.compactMap(\.terminal) == ["old1", "old2"])
            #expect(harness.provider.typed.isEmpty)
            let labelled = await harness.provider.terminals().map { $0.labels[ProjectRuns.runLabel] }
            #expect(labelled == [adopted.run.id, adopted.run.id])
        }
    }

    @Test func endWithAStaleMembersRevisionEndsNothing() async throws {
        try await withServer { harness in
            let run = try started(await harness.call(start(harness.target))).run
            harness.provider.add("late", creator: harness.creator, replay: Data(), outputOffset: 0, labels: ["batty.project": Self.project.id.lowercased()])
            guard case .success(.run(let joined)) = await harness.call(.runAddMembers(harness.target, projectID: Self.project.id, terminals: ["late"])) else {
                Issue.record("expected the terminal to join")
                return
            }
            #expect(joined.membersRevision == run.membersRevision + 1)
            let stale = try refusal(await harness.call(.runEnd(harness.target, projectID: Self.project.id, membersRevision: run.membersRevision)))
            #expect(stale.reason == RunRefusal.Reason.members)
            #expect(stale.revision == joined.membersRevision)
            #expect(await harness.provider.terminals().map(\.state) == Array(repeating: .running, count: 4))
            guard case .success(.runEnded(let end)) = await harness.call(.runEnd(harness.target, projectID: Self.project.id, membersRevision: joined.membersRevision)) else {
                Issue.record("expected the run to end")
                return
            }
            #expect(end.state == .ended && end.remaining.isEmpty)
            #expect(end.results.map(\.outcome) == Array(repeating: RunEndResult.ended, count: 4))
        }
    }

    @Test func anArrangementRetryWithTheSameWriteIDKeepsItsRevision() async throws {
        try await withServer { harness in
            let run = try started(await harness.call(start(harness.target))).run
            let text = try #require(RunArrangement(root: .terminals(.init(slots: run.slots.map(\.slot).reversed())), titles: [run.slots[0].slot: "é/\u{1F469}"], saved: [run.slots[0].slot: .init(pane: 0, tab: 0)]).encoded())
            let put = GatewayCall.runPutArrangement(harness.target, projectID: Self.project.id, RunArrangementPut(arrangement: text, ifRevision: 0, writeId: "w1"))
            let written = GatewayReply.runArrangement(RunArrangementResult(run: run.id, arrangementRevision: 1))
            #expect(await harness.call(put) == .success(written))
            #expect(await harness.call(put) == .success(written))
            let stale = GatewayCall.runPutArrangement(harness.target, projectID: Self.project.id, RunArrangementPut(arrangement: "[2]", ifRevision: 0, writeId: "w2"))
            #expect(try await refusal(harness.call(stale)).reason == RunRefusal.Reason.arrangement)
            guard case .success(.run(let after)) = await harness.call(.run(harness.target, projectID: Self.project.id)) else {
                Issue.record("expected the run")
                return
            }
            #expect(after.arrangement == text)
        }
    }

    @Test func aSlotRestartsOnlyOnceItsTerminalEndedAndCanBeRemoved() async throws {
        try await withServer { harness in
            let run = try started(await harness.call(start(harness.target))).run
            let target = harness.target, id = Self.project.id
            let restart = GatewayCall.runRestartSlot(target, projectID: id, slot: Self.serverTab,
                                                     RunRestartRequest(commandsHash: ProjectRuns.commandsHash([(Self.serverTab, "make serve")])))
            #expect(try await refusal(harness.call(restart)).reason == RunRefusal.Reason.slotRunning)
            for slot in [Self.serverTab, Self.testsTab] {
                let terminal = try #require(run.slots.first { $0.slot == slot }?.terminal)
                #expect(await harness.call(.terminate(target, id: terminal)) == .success(.done))
            }
            guard case .success(.run(let restarted)) = await harness.call(restart),
                  case .success(.run(let removed)) = await harness.call(.runRemoveSlot(target, projectID: id, slot: Self.testsTab)) else {
                Issue.record("expected both to work")
                return
            }
            #expect(restarted.slots.map(\.state) == [.running, .exited, .running])
            #expect(removed.slots.map(\.slot) == [Self.serverTab, Self.shellTab])
            #expect(harness.provider.typed == Self.typed + ["make serve\n"])
        }
    }

    @Test func aServerWithoutRunsIsToldApartFromAProjectWithoutARun() async throws {
        try await withServer(runs: false) { harness in
            for call in [GatewayCall.runs(harness.target), .run(harness.target, projectID: Self.project.id), start(harness.target)] {
                guard case .failure(let error) = await harness.call(call) else {
                    Issue.record("expected a failure")
                    return
                }
                #expect(error.meansNoRuns, "\(call.kind) \(error)")
                #expect(!error.leavesOutcomeOpen)
            }
        }
        try await withServer { harness in
            let result = await harness.call(.run(harness.target, projectID: Self.project.id))
            let missing = try refusal(result)
            #expect(missing.code == BelfryErrorCode.notFound)
            guard case .failure(let error) = result else { return }
            #expect(!error.meansNoRuns)
        }
    }

    @Test func withoutControlOthersAnotherMacsRunIsSeenButNotAdopted() async throws {
        try await withServer { harness in
            let other = try harness.otherMac()
            harness.provider.add("old1", creator: harness.creator, replay: Data(), outputOffset: 0, labels: ["batty.project": Self.project.id.lowercased()])
            let refused = try refusal(await other.call(start(other.target, adopt: true)))
            #expect(refused.code == BelfryErrorCode.notPermitted)
            #expect(refused.terminals == ["old1"])
            let run = try started(await harness.call(start(harness.target, adopt: true))).run
            guard case .success(.run(let seen)) = await other.call(.run(other.target, projectID: Self.project.id)),
                  case .success(.runEnded(let end)) = await other.call(.runEnd(other.target, projectID: Self.project.id, membersRevision: run.membersRevision)) else {
                Issue.record("expected the run, and an answer to its end")
                return
            }
            #expect(seen.id == run.id)
            #expect(end.state == .running)
            #expect(end.results.filter { $0.terminal != nil }.map(\.outcome) == [RunEndResult.refused])
            #expect(await harness.provider.terminals().map(\.state) == [.running])
        }
    }

    @Test func controlOthersAdoptsAndEndsAnotherMacsTerminals() async throws {
        try await withServer { harness in
            let other = try harness.otherMac(permissions: [.controlOwn, .controlOthers])
            harness.provider.add("old1", creator: harness.creator, replay: Data(), outputOffset: 0, labels: ["batty.project": Self.project.id.lowercased()])
            let run = try started(await other.call(start(other.target, adopt: true))).run
            guard case .success(.runEnded(let end)) = await other.call(.runEnd(other.target, projectID: Self.project.id, membersRevision: run.membersRevision)) else {
                Issue.record("expected the run to end")
                return
            }
            #expect(end.state == .ended)
            #expect(await harness.provider.terminals().map(\.state) == [.exited(code: 0)])
        }
    }
}
