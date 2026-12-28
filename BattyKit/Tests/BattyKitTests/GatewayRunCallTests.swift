// GatewayRunCallTests.swift

@testable import BattyGatewayCore
@testable import BattyKit
import BelfryClient
import BelfryIdentity
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// The calls about running Projects (Belfry's runs) against a scripted server.
nonisolated struct GatewayRunCallTests {
    static let target = GatewayServerTarget(pin: "aa11")
    static let project = "0b8f3c1e-6a55-4c0e-9d0c-3f5a7c1b2d4e"
    static let date = Date(timeIntervalSince1970: 1_800_000_000)
    static let start = RunStartRequest(definition: RunDefinition(inline: "{}"), commandsHash: "ab", client: "batty", labels: ["k": "v"], tags: ["reattach"],
                                       arrangement: "[]")
    static let put = RunArrangementPut(arrangement: "[1]", ifRevision: 4, writeId: "w1")
    static let run = RunStatus(
        id: "r1", projectId: project, state: .running, membersRevision: 3,
        snapshot: RunSnapshotSummary(name: "Web", color: "#336699", icon: RunIcon(symbol: "bell"), folder: "/srv", tabs: 2),
        slots: [RunSlot(slot: "s1", terminal: "t1", state: .running, title: "Server", creator: .device(name: "Batty", keyHash: "cc33"), command: "make serve"),
                RunSlot(slot: "s2", state: .exited, exitCode: 2, visible: false)],
        connected: [RunConnection(controlledBy: .device(name: "Batty", keyHash: "cc33"), name: "Batty", slots: ["s1"])],
        arrangement: "[]", arrangementRevision: 4, startedAt: date, startedBy: .device(name: "Batty", keyHash: "cc33"))
    static let summary = RunSummary(id: "r1", projectId: project, name: "Web", state: .lost, members: RunMemberCounts(total: 2, running: 1, exited: 1),
                                    membersRevision: 3, arrangementRevision: 4, lastConnectedAt: date)
    static let ended = RunEndResponse(state: .running, membersRevision: 5,
                                      results: [RunEndResult(slot: "s1", terminal: "t1", outcome: RunEndResult.refused, error: ErrorBody(error: "no", code: "not_permitted"))],
                                      remaining: ["s1"])

    /// The calls that start or end something.
    static let sentOnce: [GatewayCall] = [
        .runStart(target, projectID: project, start), .runEnd(target, projectID: project, membersRevision: 3, run: "r1"),
        .runRestartSlot(target, projectID: project, slot: "s2", RunRestartRequest(commandsHash: "cd")),
        .runRemoveSlot(target, projectID: project, slot: "s2"),
    ]
    static let repeatable: [GatewayCall] = [.runAddMembers(target, projectID: project, terminals: ["t1", "t2"]), .runPutArrangement(target, projectID: project, put)]
    static let reads: [GatewayCall] = [.runs(target), .run(target, projectID: project)]
    static var every: [GatewayCall] { reads + repeatable + sentOnce }

    private func roundTrip<T: Codable>(_ value: T) throws -> T {
        try BelfryJSON.decoder().decode(T.self, from: BelfryJSON.encoder().encode(value))
    }

    private func relay(_ folder: PairedServerFolder, _ servers: AddressedServers, _ hosts: String..., answered: Bool = true, clock: TestClock = TestClock()) throws -> GatewayRelay {
        let store = try folder.store()
        let addresses = hosts.map { GatewayServerAddress(kind: .manual, host: $0, port: 7632) }
        let pin = KeyPin(hex: Self.target.pin)
        for address in addresses { try store.save(PairedDevice(pin: pin, name: "gordon", pairedAt: Self.date), address: address) }
        let reachability = GatewayReachability(clock: clock)
        if answered { reachability.answered(addresses[0], pin: pin) }
        return GatewayRelay(identity: try DeviceIdentity.ephemeral(name: "gateway"), store: store, makeClient: servers.factory, reachability: reachability)
    }

    // MARK: - The wire

    @Test func everyRunCallReplyAndErrorRoundTrips() throws {
        for call in Self.every {
            #expect(try roundTrip(call) == call)
            #expect(call.target == Self.target)
            #expect(call.isRunCall && call.fitsItsPath)
        }
        #expect(Self.every.map(\.kind) == ["runs", "run", "runAddMembers", "runPutArrangement", "runStart", "runEnd", "runRestartSlot", "runRemoveSlot"])
        let terminal = GatewayCallCodingTests.terminal
        let replies: [GatewayReply] = [
            .runs(RunList(runs: [Self.summary])), .run(Self.run), .runEnded(Self.ended), .runArrangement(RunArrangementResult(run: "r1", arrangementRevision: 5)),
            .runStarted(GatewayRunStarted(started: true, adopted: true, run: Self.run, results: [
                GatewayRunSlotResult(slot: "s1", status: 201, terminal: terminal, error: nil),
                GatewayRunSlotResult(slot: "s2", status: 429, terminal: nil, error: ErrorBody(error: "full", code: "limit_reached")),
            ])),
        ]
        for reply in replies { #expect(try roundTrip(reply) == reply) }
        let error = GatewayCallError.runRefused(RunRefusal(error: "e", code: "conflict", reason: "running", revision: 3, terminals: ["t1"]))
        #expect(try roundTrip(GatewayResult.failure(error)) == .failure(error))
    }

    /// An older app's End, and an older helper that doesn't know the field.
    @Test func anEndWithoutARunStillDecodes() throws {
        let named = GatewayCall.runEnd(Self.target, projectID: Self.project, membersRevision: 3, run: "r1")
        var json = try #require(try JSONSerialization.jsonObject(with: BelfryJSON.encoder().encode(named)) as? [String: [String: Any]])
        #expect(json["runEnd"]?["run"] as? String == "r1")
        json["runEnd"]?["run"] = nil
        #expect(try BelfryJSON.decoder().decode(GatewayCall.self, from: JSONSerialization.data(withJSONObject: json))
            == .runEnd(Self.target, projectID: Self.project, membersRevision: 3))
        json["runEnd"]?["fieldOfANewerApp"] = "x"
        #expect(throws: Never.self) { try BelfryJSON.decoder().decode(GatewayCall.self, from: JSONSerialization.data(withJSONObject: json)) }
    }

    @Test func eachRunCallReachesTheServerWithItsArguments() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        guard case .connected(let ack) = await harness.client.awaitConnected() else {
            Issue.record("expected a connected helper")
            return
        }
        #expect(ack.takesRunCalls)
        var replies: [GatewayReply] = []
        for call in Self.every { replies.append(try await harness.call(call).get()) }
        #expect(harness.fake.calls == [
            .runs, .run(Self.project), .addRunMembers(Self.project, ["t1", "t2"]), .putRunArrangement(Self.project, Self.put),
            .startRun(Self.project, Self.start), .endRun(Self.project, membersRevision: 3, run: "r1"),
            .restartRunSlot(Self.project, "s2", RunRestartRequest(commandsHash: "cd")), .removeRunSlot(Self.project, "s2"),
        ])
        #expect(replies == [
            .runs(RunList(runs: [Self.summary])), .run(Self.run), .run(Self.run), .runArrangement(RunArrangementResult(run: "r1", arrangementRevision: 5)),
            .runStarted(GatewayRunStarted(started: true, adopted: false, run: Self.run,
                                          results: [GatewayRunSlotResult(slot: "s1", status: 201, terminal: harness.fake.created.terminal, error: nil)])),
            .runEnded(Self.ended), .run(Self.run), .run(Self.run),
        ])
        let sent = String(decoding: try BelfryJSON.encoder().encode(replies), as: UTF8.self)
        #expect(!sent.contains("secret-value"))
        // The server did send them, and the search finds them when they are there.
        #expect(String(decoding: try BelfryJSON.encoder().encode(harness.fake.created), as: UTF8.self).contains("secret-value"))
        harness.client.stop()
    }

    @Test func aNewerServersUnknownStatesArriveAsTheyAre() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        _ = await harness.client.awaitConnected()
        var run = Self.run
        run.state = .unknown("paused")
        run.slots[0].state = .unknown("sleeping")
        run.slots[0].creator = .unknown(type: "robot")
        harness.fake.runStatus = run
        #expect(await harness.call(.run(Self.target, projectID: Self.project)) == .success(.run(run)))
        #expect(!run.state.isLive)
        harness.client.stop()
    }

    // MARK: - An older helper

    /// An older helper can't decode a run call and closes the connection that every Tab uses.
    @Test func noRunCallReachesAnOlderHelper() async throws {
        let opener = GatewaySocketPairOpener()
        let peer = RawGatewayPeer(fd: opener.peerFD)
        let client = GatewayClient(opener: opener, clock: TestClock())
        client.start()
        guard case .hello? = await peer.messages.next() else {
            Issue.record("no hello")
            return
        }
        peer.send(.helloAck(GatewayHelloAck(protocolVersion: GatewayProtocolVersion.current, gatewayVersion: "1291.1", pid: 1, key: GatewayChannelTests.readyKey,
                                            readsRawOutput: true, passesCreateIDs: true)))
        _ = await client.awaitConnected()
        for call in Self.every + [.streamFlush(streamID: 1)] {
            let failure = await awaitBoundedValue { () -> GatewayCallError? in
                do throws(GatewayCallError) { _ = try await client.call(call) } catch { return error }
                return nil
            }
            try #require(failure == .some(.helperTooOld), "\(call.kind)")
        }
        let other = Task { () -> GatewayReply? in try? await client.call(.servers) }
        guard case .request(let first)? = await peer.messages.next() else {
            Issue.record("no request")
            return
        }
        #expect(first.call == .servers)
        peer.send(.response(GatewayResponse(id: first.id, result: .success(.servers([])))))
        #expect(await other.value == .servers([]))
        client.stop()
        peer.close()
    }

    @Test func aCallThatNeverLeftTheAppStartedNothing() async {
        let client = GatewayClient(opener: FailingGatewayOpener(), clock: TestClock())
        await #expect(throws: GatewayCallError.helperNotConnected) { try await client.call(Self.sentOnce[0]) }
        for error in [GatewayCallError.helperNotConnected, .helperTooOld] {
            #expect(!error.leavesOutcomeOpen)
            #expect(!error.meansNoRuns)
            #expect(RemoteTerminalError(error, operation: .runStart, serverName: "gordon").kind == .gatewayUnavailable)
        }
        #expect(RemoteTerminalError(.helperTooOld, operation: .runStart, serverName: "gordon").retry == RemoteRetryPolicy.none)
    }

    // MARK: - Paths

    @Test func anIDThatWouldChangeThePathIsNeverSent() async throws {
        let folder = PairedServerFolder()
        let servers = AddressedServers()
        let relay = try relay(folder, servers, "one")
        var calls: [GatewayCall] = ["", "web", "..", Self.project + "/run"].flatMap { id -> [GatewayCall] in
            [.run(Self.target, projectID: id), .runStart(Self.target, projectID: id, Self.start), .runEnd(Self.target, projectID: id, membersRevision: 3),
             .runAddMembers(Self.target, projectID: id, terminals: ["t1"]), .runPutArrangement(Self.target, projectID: id, Self.put)]
        }
        for slot in ["", "..", "a/b", "a?membersRevision=3", "é"] {
            calls += [.runRemoveSlot(Self.target, projectID: Self.project, slot: slot),
                      .runRestartSlot(Self.target, projectID: Self.project, slot: slot, RunRestartRequest())]
        }
        for call in calls {
            guard case .failure(let error) = await relay.perform(call) else {
                Issue.record("expected \(call) to fail")
                continue
            }
            #expect(!error.meansNoRuns && !error.leavesOutcomeOpen)
            #expect(RemoteTerminalError(error, operation: RemoteOperation(call), serverName: "gordon").kind == .invalidRequest)
        }
        #expect(servers.attempts.isEmpty)
    }

    // MARK: - Lost answers

    @Test func fallbackForRunCalls() {
        for call in Self.reads { #expect(GatewayRelay.fallback(for: call) == .sideBySide, "\(call.kind)") }
        for call in Self.repeatable { #expect(GatewayRelay.fallback(for: call) == .afterAnyTransportError, "\(call.kind)") }
        for call in Self.sentOnce { #expect(GatewayRelay.fallback(for: call) == .onlyIfNothingWasSent, "\(call.kind)") }
    }

    /// Sent again, a start could type every command a second time if the first run has ended.
    @Test(arguments: [URLError(.timedOut), URLError(.networkConnectionLost)])
    func aStartWithoutAnAnswerIsSentOnceAndStaysOpen(_ lost: URLError) async throws {
        let folder = PairedServerFolder()
        let servers = AddressedServers()
        let relay = try relay(folder, servers, "one", "two")
        servers.server("one").fail(with: lost)
        let result = await relay.perform(.runStart(Self.target, projectID: Self.project, Self.start))
        #expect(servers.server("one").calls == [.startRun(Self.project, Self.start)])
        #expect(servers.server("two").calls.isEmpty)
        guard case .failure(let error) = result else {
            Issue.record("expected a failure, got \(result)")
            return
        }
        #expect(error.leavesOutcomeOpen)
        #expect(RemoteTerminalError(error, operation: .runStart, serverName: "gordon").kind == .unanswered)
    }

    /// Only the question which address answers went out.
    @Test func aStartWhoseServerWasNeverFoundStartedNothing() async throws {
        let folder = PairedServerFolder()
        let servers = AddressedServers()
        let relay = try relay(folder, servers, "one", "two", answered: false)
        for host in ["one", "two"] { servers.server(host).fail(with: URLError(.timedOut)) }
        for call in Self.sentOnce {
            guard case .failure(let error) = await relay.perform(call) else {
                Issue.record("expected a failure")
                return
            }
            #expect(!error.leavesOutcomeOpen, "\(error)")
            #expect(RemoteTerminalError(error, operation: RemoteOperation(call), serverName: "gordon").kind != .unanswered)
        }
        for host in ["one", "two"] { #expect(servers.server(host).calls.allSatisfy { $0 == .info }) }
    }

    /// The question that confirms a refused certificate (#1290) is `info`, never the call again.
    @Test func aRefusedMacIsToldSoAndItsStartIsSentOnce() async throws {
        let folder = PairedServerFolder()
        let servers = AddressedServers()
        let clock = TestClock()
        let relay = try relay(folder, servers, "one", "two", clock: clock)
        servers.server("one").fail(with: BelfryDeviceRefused(code: .networkConnectionLost))
        let task = Task { await relay.perform(.runStart(Self.target, projectID: Self.project, Self.start)) }
        try #require(await clock.waitForSleepers(1))
        await clock.advance(by: GatewayRelay.confirmPause)
        guard case .failure(let error) = await task.value else {
            Issue.record("expected a failure")
            return
        }
        #expect(servers.server("one").calls == [.startRun(Self.project, Self.start), .info])
        #expect(servers.server("two").calls.isEmpty)
        #expect(error.isDeviceRefused && error.leavesOutcomeOpen)
        #expect(RemoteTerminalError(error, operation: .runStart, serverName: "gordon").kind == .notPaired)
    }

    @Test func aStartThatWasNeverSentGoesToTheNextAddress() async throws {
        let folder = PairedServerFolder()
        let servers = AddressedServers()
        let relay = try relay(folder, servers, "one", "two")
        servers.server("one").fail(with: URLError(.cannotConnectToHost))
        guard case .success(.runStarted) = await relay.perform(.runStart(Self.target, projectID: Self.project, Self.start)) else {
            Issue.record("expected a start")
            return
        }
        #expect(servers.server("two").calls == [.startRun(Self.project, Self.start)])
    }

    @Test func anAnswerThatCantBeReadLeavesAStartOpenAndQuotesNothing() async throws {
        let folder = PairedServerFolder()
        let servers = AddressedServers()
        let relay = try relay(folder, servers, "one")
        servers.server("one").fail(with: DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "control-secret-value")))
        let result = await relay.perform(.runStart(Self.target, projectID: Self.project, Self.start))
        #expect(result == .failure(.belfry(.invalidResponse)))
        #expect(GatewayCallError.belfry(.invalidResponse).leavesOutcomeOpen)
    }

    static let internalFailure = RunRefusal(error: "the runs couldn't be saved", code: BelfryErrorCode.internal)

    @Test func onlyAClearAnswerSettlesACall() {
        let open: [GatewayCallError] = [
            GatewayCallError(URLError(.timedOut)), GatewayCallError(URLError(.networkConnectionLost)), GatewayCallError(URLError(.badServerResponse)),
            .gatewayUnavailable(reason: "closed"), .responseTooLarge(bytes: 1), .other("cancelled"), .belfry(.invalidResponse),
            .belfry(.http(status: 500, message: "")), .belfry(.http(status: 502, message: "")), .runRefused(Self.internalFailure),
        ]
        for error in open {
            #expect(error.leavesOutcomeOpen, "\(error)")
            for operation in [RemoteOperation.runStart, .runEnd, .runRestart] {
                let shown = RemoteTerminalError(error, operation: operation, serverName: "gordon")
                #expect(shown.kind == .unanswered, "\(error)")
                #expect(shown.message.hasPrefix("Batty got no clear answer from gordon"))
                #expect(shown.retry == RemoteRetryPolicy.none)
            }
            #expect(RemoteTerminalError(error, operation: .runs, serverName: "gordon").kind != .unanswered, "\(error)")
        }
        let settled: [GatewayCallError] = [
            GatewayCallError(URLError(.cannotConnectToHost)), GatewayCallError(URLError(.cannotFindHost)), .notPaired(pin: "aa"), .noAddress(pin: "aa"),
            .belfry(.http(status: 404, message: "")), .belfry(.http(status: 503, message: "")), .belfry(.limit(.atCapacity)),
            .belfry(.unauthorized(GatewayAuthChallenge(error: nil, description: nil, maxAge: nil))),
            .runRefused(RunRefusal(error: "e", code: BelfryErrorCode.conflict, reason: RunRefusal.Reason.running)),
        ]
        for error in settled {
            #expect(!error.leavesOutcomeOpen, "\(error)")
            #expect(RemoteTerminalError(error, operation: .runStart, serverName: "gordon").kind != .unanswered, "\(error)")
        }
    }

    // MARK: - Refusals

    @Test func aRefusalIsNotATooOldServer() {
        let missing = GatewayCallError(RunRefusal(error: "no run", code: BelfryErrorCode.notFound))
        #expect(missing == .runRefused(RunRefusal(error: "no run", code: BelfryErrorCode.notFound)))
        #expect(!missing.meansNoRuns)
        let old = GatewayCallError(BelfryClientError.http(status: 404, message: ""))
        #expect(old.meansNoRuns)
        #expect(!GatewayCallError.belfry(.http(status: 500, message: "")).meansNoRuns)
        #expect(RemoteTerminalError(missing, operation: .runs, serverName: "gordon").kind == .gone)
        for operation in [RemoteOperation.runs, .runStart, .runEnd, .runRestart, .runChange] {
            #expect(RemoteTerminalError(old, operation: operation, serverName: "gordon").kind == .unsupportedService)
        }
    }

    @Test func everyRunReasonHasASentence() {
        let belfrys = "Belfry's own text"
        func shown(_ code: String, _ reason: String?) -> RemoteTerminalError {
            RemoteTerminalError(.runRefused(RunRefusal(error: belfrys, code: code, reason: reason)), operation: .runStart, serverName: "gordon")
        }
        let reasons = [RunRefusal.Reason.running, RunRefusal.Reason.changed, RunRefusal.Reason.commands, RunRefusal.Reason.members,
                       RunRefusal.Reason.arrangement, RunRefusal.Reason.notRunning, RunRefusal.Reason.notLost, RunRefusal.Reason.slotRunning]
        let errors = reasons.map { shown(BelfryErrorCode.conflict, $0) }
            + [BelfryErrorCode.conflict, BelfryErrorCode.notPermitted, BelfryErrorCode.notFound, BelfryErrorCode.invalidRequest, "new_code"].map { shown($0, nil) }
        #expect(Set(errors.map(\.message)).count == errors.count)
        for error in errors {
            #expect(!error.message.contains(belfrys))
            #expect(error.message.contains("gordon"))
            #expect(error.detail == belfrys)
        }
        #expect(errors.prefix(reasons.count).map(\.serverReason) == reasons)
        #expect(shown(BelfryErrorCode.conflict, "aNewReason").kind == .conflict)
        #expect(shown(BelfryErrorCode.notPermitted, nil).kind == .notPermitted)
        let unpaired = RunRefusal(error: "not permitted: this device is not paired", code: BelfryErrorCode.notPermitted)
        #expect(RemoteTerminalError(.runRefused(unpaired), operation: .runStart, serverName: "gordon").kind == .notPairedOnServer)
    }

    /// Belfry's reasons for a start that only adopts, and for one that a restart cut off.
    @Test func theNewRefusalsKeepTheirReason() async throws {
        #expect(RunRefusal.Reason.nothingToAdopt == "nothingToAdopt" && RunRefusal.Reason.interrupted == "interrupted")
        for reason in [RunRefusal.Reason.nothingToAdopt, RunRefusal.Reason.interrupted] {
            let refusal = RunRefusal(error: "nothing was started", code: BelfryErrorCode.conflict, reason: reason)
            let folder = PairedServerFolder()
            let servers = AddressedServers()
            let relay = try relay(folder, servers, "one")
            servers.server("one").fail(with: refusal)
            let result = await relay.perform(.runStart(Self.target, projectID: Self.project, Self.start))
            #expect(result == .failure(.runRefused(refusal)))
            guard case .failure(let error) = result else { continue }
            #expect(try roundTrip(error) == error)
            #expect(!error.leavesOutcomeOpen)
            #expect(RemoteTerminalError(error, operation: .runStart, serverName: "gordon").serverReason == reason)
        }
    }

    @Test func aRefusalInALogNamesOnlyItsCodeAndReason() {
        let refusal = RunRefusal(error: "no run of Project Web", code: BelfryErrorCode.conflict, reason: RunRefusal.Reason.running, terminals: ["t1"])
        #expect(GatewayRelay.summary(.runRefused(refusal)) == "run refused: conflict running")
    }
}
