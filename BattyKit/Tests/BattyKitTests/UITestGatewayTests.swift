// UITestGatewayTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

nonisolated struct UITestGatewayTests {
    private static let uiTestEnvironment = [UITestGateway.testModeEnvVar: "1"]

    private func connectedClient(_ scenario: UITestGatewayScenario) async throws -> GatewayClient {
        let client = GatewayClient(opener: UITestGatewayChannelOpener(scenario: scenario), clock: TestClock())
        guard case .connected = await client.awaitConnected() else {
            client.stop()
            throw UITestGatewayTestError.notConnected
        }
        return client
    }

    private func target(_ scenario: UITestGatewayScenario) -> GatewayServerTarget {
        GatewayServerTarget(pin: UITestGatewayFixture.pin(for: scenario))
    }

    private func terminals(_ client: GatewayClient, _ scenario: UITestGatewayScenario) async throws -> [TerminalInfo] {
        guard case .terminals(let list) = try await client.call(.terminals(target(scenario), labels: [:])) else {
            throw UITestGatewayTestError.unexpectedReply
        }
        return list
    }

    private func device(_ client: GatewayClient, _ scenario: UITestGatewayScenario) async throws -> DeviceInfo {
        guard case .device(let device) = try await client.call(.device(target(scenario))) else {
            throw UITestGatewayTestError.unexpectedReply
        }
        return device
    }

    // MARK: - The seam

    @Test func theStandInOfThisMacsBelfryNeedsTheStandInGateway() {
        let variable = [UITestOwnBelfry.environmentVar: "2"]
        #expect(UITestOwnBelfry(environment: variable) == nil)
        var both = [UITestGateway.testModeEnvVar: "1", UITestGateway.scenarioEnvVar: "empty"]
        #expect(UITestOwnBelfry(environment: both) == nil)
        both.merge(variable) { $1 }
        #expect(UITestOwnBelfry(environment: both)?.terminals == 2)
        #expect(UITestOwnBelfry(environment: both)?.pin == UITestGatewayFixture.pin(for: .empty))
    }

    @Test @MainActor func testModeVariableMatchesQuitConfirmation() {
        #expect(QuitConfirmation.testModeEnvVar == UITestGateway.testModeEnvVar)
    }

    @Test func channelOpenerIsXPCWithoutTheVariable() {
        #expect(GatewayClient.channelOpener(environment: [:], bundleIdentifier: "co.sstools.Batty.beta") is XPCGatewayChannelOpener)
    }

    @Test func channelOpenerIgnoresTheVariableOutsideUITestMode() {
        let environment = [UITestGateway.scenarioEnvVar: "disconnected"]
        #expect(GatewayClient.channelOpener(environment: environment, bundleIdentifier: "co.sstools.Batty.beta") is XPCGatewayChannelOpener)
    }

    @Test func channelOpenerIgnoresAnUnknownScenario() {
        let environment = [UITestGateway.testModeEnvVar: "1", UITestGateway.scenarioEnvVar: "bogus"]
        #expect(GatewayClient.channelOpener(environment: environment, bundleIdentifier: "co.sstools.Batty.beta") is XPCGatewayChannelOpener)
    }

    @Test func channelOpenerUsesTheStandInInUITestMode() {
        let environment = [UITestGateway.testModeEnvVar: "1", UITestGateway.scenarioEnvVar: "disconnected"]
        let opener = GatewayClient.channelOpener(environment: environment, bundleIdentifier: "co.sstools.Batty.beta")
        #expect((opener as? UITestGatewayChannelOpener)?.scenario == .disconnected)
    }

    @Test func optionsAreOffWithoutTheirVariables() {
        #expect(UITestGatewayOptions(environment: Self.uiTestEnvironment) == UITestGatewayOptions())
        #expect(!UITestGatewayOptions().secondServer)
        #expect(UITestGatewayOptions().titleCountFile == nil)
        #expect(UITestGatewayOptions().requestFolder == nil)
        #expect(UITestGatewayOptions(environment: [UITestGatewayOptions.requestFolderEnvVar: "relative"]).requestFolder == nil)
    }

    @Test func channelOpenerIgnoresTheOptionsWithoutAScenario() {
        let environment = [UITestGateway.testModeEnvVar: "1", UITestGatewayOptions.secondServerEnvVar: "1",
                           UITestGatewayOptions.titleCountFileEnvVar: "/tmp/unused"]
        #expect(GatewayClient.channelOpener(environment: environment, bundleIdentifier: "co.sstools.Batty.beta") is XPCGatewayChannelOpener)
    }

    /// The answers that `ProjectRunOpenUITests` depends on.
    @Test @MainActor func theStandInKeepsProjectsRunningWhenToldTo() async throws {
        let id = UUID(), server = RemoteServerRef(pin: UITestGatewayFixture.pin(for: .empty), name: "UITest Server")
        for (value, expected) in [("", "no runs"), ("unreachable", "failed"), ("idle", "not running"), ("running", "running, 3 terminals listed")] {
            let options = UITestGatewayOptions(environment: [UITestGatewayOptions.projectRunEnvVar: value])
            let client = GatewayClient(opener: UITestGatewayChannelOpener(scenario: .empty, options: options), clock: TestClock())
            _ = await client.awaitConnected()
            let outcome = await ProjectRunOpener(projectID: id, server: server, calls: client, clock: PollClock()) { _ in }.look()
            #expect(outcome.logName == expected)
            if case .running(let running) = outcome { #expect(running.terminals.map(\.description) == ["Server", "Tests", "Added"]) }
            client.stop()
        }
        #expect(UITestGatewayOptions(environment: [:]).projectRun == nil && UITestGatewayOptions(environment: [:]).projectID == nil)
        #expect(UITestGatewayOptions(environment: [UITestGatewayOptions.projectRunEnvVar: "slow"]).projectRun == .slow)
    }

    /// `ProjectRunRelaunchUITests`: what the server says to a Session that comes back.
    /// `ProjectAttachUITests` ends its Project (#1022).
    @Test func theStandInEndsItsRunningProject() {
        let id = UUID().uuidString.lowercased(), target = GatewayServerTarget(pin: UITestGatewayFixture.pin(for: .empty))
        let fixture = UITestGatewayFixture(scenario: .empty, options: UITestGatewayOptions(environment: [
            UITestGatewayOptions.projectRunEnvVar: "running", UITestGatewayOptions.projectIDEnvVar: id,
        ]))
        guard case .failure(.runRefused(let refusal)) = fixture.answer(.runEnd(target, projectID: id, membersRevision: 7)) else {
            Issue.record("a stale revision ended it")
            return
        }
        #expect(refusal.reason == RunRefusal.Reason.members)
        guard case .failure(.runRefused(let other)) = fixture.answer(.runEnd(target, projectID: id, membersRevision: 1, run: "another")) else {
            Issue.record("another run ended")
            return
        }
        #expect(other.reason == RunRefusal.Reason.otherRun)
        guard case .success(.runEnded(let ended)) = fixture.answer(.runEnd(target, projectID: id, membersRevision: 1)),
              case .success(.terminals(let terminals)) = fixture.answer(.terminals(target, labels: [:])),
              case .success(.runs(let runs)) = fixture.answer(.runs(target)) else {
            Issue.record("no answer")
            return
        }
        #expect(ended.state == .ended && ended.results.count == 3 && ended.remaining.isEmpty)
        #expect(terminals.allSatisfy { $0.state != .running } && runs.runs.isEmpty)
    }

    @Test func theStandInTellsOfItsRunningProjectAtALaunch() async throws {
        let id = UUID(), target = GatewayServerTarget(pin: UITestGatewayFixture.pin(for: .empty)), project = id.uuidString.lowercased()
        for (value, named, states) in [("running", 1, 3), ("grown", 1, 4), ("ended", 0, 3), ("idle", 0, 0)] {
            let fixture = UITestGatewayFixture(scenario: .empty, options: UITestGatewayOptions(environment: [
                UITestGatewayOptions.projectRunEnvVar: value, UITestGatewayOptions.projectIDEnvVar: id.uuidString,
            ]))
            guard case .success(.runs(let list)) = fixture.answer(.runs(target)), case .success(.terminals(let terminals)) = fixture.answer(.terminals(target, labels: [:])) else {
                Issue.record("no answer (\(value))")
                continue
            }
            #expect(list.runs.map(\.projectId) == Array(repeating: project, count: named), "\(value)")
            #expect(terminals.count == states && terminals.allSatisfy { ($0.state == .running) == (value != "ended") }, "\(value)")
            let rights = RunRestoreCheck.Rights(keyHash: UITestGatewayFixture.deviceKeyHash, permissions: RemoteDevicePermissions(names: ["controlOwn"]))
            func check(_ found: RunRestoreCheck.Found?) -> RunRestoreCheck.Result {
                let shown = Set(UITestGatewayFixture.projectTerminals.keys)
                return RunRestoreCheck(projectID: project, runID: UITestGatewayFixture.runID, shown: shown, shownAnywhere: shown, closed: [], terminals: terminals, found: found, rights: rights).result
            }
            let first = check(list.runs.first.map { .init(id: $0.id, state: $0.state) })
            switch value {
            case "running": #expect(first == .runs(runID: UITestGatewayFixture.runID, adding: []))
            case "grown":
                #expect(first == .askRun)
                guard case .success(.run(let status)) = fixture.answer(.run(target, projectID: project)) else { throw CancellationError() }
                guard case .runs(_, let added) = check(.init(id: status.id, state: status.state, slots: status.slots)) else { throw CancellationError() }
                #expect(added.map(\.terminal) == [UITestGatewayFixture.addedElsewhere.id])
            default: #expect(first == .over(startedAgain: false))
            }
        }
    }

    // MARK: - Calls

    @Test @MainActor func helloConnectsWithAReadyKey() async throws {
        let client = GatewayClient(opener: UITestGatewayChannelOpener(scenario: .disconnected), clock: TestClock())
        let status = await client.awaitConnected()
        guard case .connected(let ack) = status else {
            Issue.record("not connected: \(status)")
            return
        }
        #expect(RemoteTerminalsSettingsModel.isGatewayConnected(status))
        #expect(ack.key == .ready(GatewayKeyInfo(protection: .software, fallbackReason: nil, pin: UITestGatewayFixture.deviceKeyHash)))
        client.stop()
    }

    @Test func serversListsOneServerPerScenarioWithDistinctPins() async throws {
        var pins: Set<String> = []
        for scenario in UITestGatewayScenario.allCases {
            let client = try await connectedClient(scenario)
            guard case .servers(let servers) = try await client.call(.servers) else {
                Issue.record("no server list")
                return
            }
            #expect(servers.count == 1)
            #expect(servers.first?.name == "UITest Server")
            #expect(servers.first?.isDefault == true)
            #expect(servers.first?.pin == UITestGatewayFixture.pin(for: scenario))
            servers.first.map { _ = pins.insert($0.pin) }
            client.stop()
        }
        #expect(pins.count == UITestGatewayScenario.allCases.count)
    }

    @Test func disconnectedScenarioListsOneDisconnectedTerminal() async throws {
        let client = try await connectedClient(.disconnected)
        let device = try await device(client, .disconnected)
        let list = try await terminals(client, .disconnected)
        #expect(list.map(\.id) == ["uitest-disconnected"])
        let info = try #require(list.first)
        #expect(RemoteTerminalOwnership.listsAsDisconnected(info, myKeyHash: device.keyHash, myClient: BelfryTerminalTags.currentClientName, shownHere: false))
        client.stop()
    }

    @MainActor @Test func mixedScenarioCoversEveryPlace() async throws {
        let client = try await connectedClient(.mixed)
        let device = try await device(client, .mixed)
        _ = try await terminals(client, .mixed)
        let list = try await terminals(client, .mixed)
        let myClient = BelfryTerminalTags.currentClientName
        let entries = list.map { info in
            let mine = RemoteTerminalOwnership.isOwn(info, myKeyHash: device.keyHash, myClient: myClient)
            return RemoteTerminalRegistry.Listed(
                server: RemoteServerRef(pin: "aa11", name: "UITest Server"), terminal: info,
                group: RemoteTerminalGroups.classify(info, mine: mine, openHere: false, endedUnseen: info.id == "uitest-ended"), isStale: false,
                isDisconnected: RemoteTerminalOwnership.listsAsDisconnected(info, myKeyHash: device.keyHash, myClient: myClient, shownHere: false))
        }
        #expect(Set(entries.map(\.place)) == [.needsYou, .running, .ended])
        #expect(entries.contains { $0.isDisconnected } && entries.contains { !$0.isDisconnected && $0.place == .running })
        client.stop()
    }

    @Test func mixedEndedTerminalRunsOnlyOnTheFirstListing() async throws {
        let client = try await connectedClient(.mixed)
        let first = try await terminals(client, .mixed)
        let second = try await terminals(client, .mixed)
        #expect(first.first { $0.id == "uitest-ended" }?.state == .running)
        #expect(second.first { $0.id == "uitest-ended" }?.state == .exited(code: 0))
        client.stop()
    }

    @Test @MainActor func controlledElsewhereOffersObserveFirstAndNoControl() async throws {
        let client = try await connectedClient(.mixed)
        let device = try await device(client, .mixed)
        let info = try #require(try await terminals(client, .mixed).first { $0.id == "uitest-controlled-elsewhere" })
        let actions = RemoteTerminalListModel.actions(info, access: RemoteServerAccess(server: nil, device: device), tabOffers: nil)
        #expect(actions.first == .observe)
        #expect(!actions.contains(.control))
        client.stop()
    }

    @Test func startedFromTerminalScenarioListsOneThatNeedsYou() async throws {
        let client = try await connectedClient(.startedFromTerminal)
        let device = try await device(client, .startedFromTerminal)
        let list = try await terminals(client, .startedFromTerminal)
        #expect(list.map(\.id) == ["uitest-started"])
        let info = try #require(list.first)
        #expect(RemoteTerminalOwnership.isStartedFromMine(info, myKeyHash: device.keyHash))
        #expect(RemoteTerminalGroups.needsYou(info))
        client.stop()
    }

    @Test func emptyScenarioListsNoTerminals() async throws {
        let client = try await connectedClient(.empty)
        #expect(try await terminals(client, .empty).isEmpty)
        client.stop()
    }

    @Test func secondServerIsListedAndHasNoTerminals() async throws {
        let options = UITestGatewayOptions(environment: [UITestGatewayOptions.secondServerEnvVar: "1"])
        let client = GatewayClient(opener: UITestGatewayChannelOpener(scenario: .disconnected, options: options), clock: TestClock())
        _ = await client.awaitConnected()
        guard case .servers(let servers) = try await client.call(.servers) else {
            throw UITestGatewayTestError.unexpectedReply
        }
        #expect(servers.map(\.name) == [UITestGatewayFixture.serverName, UITestGatewayFixture.secondServerName])
        let second = GatewayServerTarget(pin: UITestGatewayFixture.secondServerPin)
        #expect(try await client.call(.terminals(second, labels: [:])) == .terminals([]))
        client.stop()
    }

    @Test func animatedTitlesAreCountedInTheFile() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "uitest-gateway-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "titles")
        let options = UITestGatewayOptions(environment: [UITestGatewayOptions.titleCountFileEnvVar: file.path])
        let client = GatewayClient(opener: UITestGatewayChannelOpener(scenario: .disconnected, options: options), clock: TestClock())
        _ = await client.awaitConnected()
        let events = AsyncMailbox<GatewayStreamEvent>()
        _ = client.openStream(target: target(.disconnected), terminalID: "uitest-disconnected", role: .controller, ifUncontrolled: true) { events.put($0) }
        for title in ["remote-title-1", "remote-title-2"] {
            _ = try #require(await events.next { $0 == .frame(.output(Data("\u{1B}]2;\(title)\u{07}".utf8))) })
            _ = try #require(await events.next { event in
                if case .frame(.metadata(let metadata)) = event { metadata.title == title } else { false }
            })
        }
        client.stop()
        let sent = try #require(Int(String(contentsOf: file, encoding: .utf8)))
        #expect(sent >= 2)
    }

    @Test func setDefaultIsAnsweredDone() async throws {
        let client = try await connectedClient(.empty)
        #expect(try await client.call(.setDefault(pin: UITestGatewayFixture.pin(for: .empty))) == .done)
        #expect(try await client.call(.setDefault(pin: nil)) == .done)
        client.stop()
    }

    @Test func unansweredCallFailsInsteadOfHanging() async throws {
        let client = try await connectedClient(.disconnected)
        do {
            _ = try await client.call(.pairCancel(handle: "x"))
            Issue.record("expected the call to fail")
        } catch {
            guard case .other = error else {
                Issue.record("expected .other, got \(error)")
                return
            }
        }
        client.stop()
    }

    @Test func reconnectAfterStopServesAFreshChannel() async throws {
        let client = try await connectedClient(.disconnected)
        client.stop()
        guard case .connected = await client.awaitConnected() else {
            Issue.record("no reconnect")
            return
        }
        guard case .servers(let servers) = try await client.call(.servers) else {
            Issue.record("no server list")
            return
        }
        #expect(servers.count == 1)
        client.stop()
    }

    // MARK: - Streams

    @Test func controllerStreamSendsGeometryReplayThenReplayEnd() async throws {
        let client = try await connectedClient(.disconnected)
        let events = AsyncMailbox<GatewayStreamEvent>()
        _ = client.openStream(target: target(.disconnected), terminalID: "uitest-disconnected", role: .controller, ifUncontrolled: true) { events.put($0) }
        #expect(await events.next() == .frame(.geometry(TerminalGrid(columns: 80, rows: 24))))
        guard case .frame(.replay(let replay))? = await events.next() else {
            Issue.record("no replay")
            return
        }
        #expect(String(decoding: replay, as: UTF8.self).contains("uitest-remote-ready"))
        #expect(String(decoding: replay, as: UTF8.self).contains("\u{1B}]8;;file:///srv/uitest/a%20b.txt\u{1B}\\"))
        #expect(await events.next() == .frame(.replayEnd))
        guard case .frame(.metadata(let metadata))? = await events.next() else {
            Issue.record("no metadata")
            return
        }
        #expect(metadata.title == "uitest-remote-ready")
        let info = try #require(try await terminals(client, .disconnected).first)
        #expect(info.isControlled(byDevice: UITestGatewayFixture.deviceKeyHash))
        client.stop()
    }

    @Test func controllerStreamEchoesInput() async throws {
        let client = try await connectedClient(.disconnected)
        let events = AsyncMailbox<GatewayStreamEvent>()
        let handle = client.openStream(target: target(.disconnected), terminalID: "uitest-disconnected", role: .controller) { events.put($0) }
        for _ in 0..<4 { _ = await events.next() }
        handle.send(.input(Data("x".utf8)))
        #expect(await events.next() == .frame(.output(Data("x".utf8))))
        client.stop()
    }

    @Test func observerInputIsRefused() async throws {
        let client = try await connectedClient(.disconnected)
        let events = AsyncMailbox<GatewayStreamEvent>()
        let handle = client.openStream(target: target(.disconnected), terminalID: "uitest-disconnected", role: .observer) { events.put($0) }
        for _ in 0..<4 { _ = await events.next() }
        handle.send(.input(Data("x".utf8)))
        guard case .frame(.error)? = await events.next() else {
            Issue.record("expected an error frame")
            return
        }
        client.stop()
    }

    @Test func ifUncontrolledOnAControlledTerminalEndsControlled() async throws {
        let client = try await connectedClient(.mixed)
        let events = AsyncMailbox<GatewayStreamEvent>()
        _ = client.openStream(target: target(.mixed), terminalID: "uitest-controlled-elsewhere", role: .controller, ifUncontrolled: true) { events.put($0) }
        guard case .ended(.controlled, let terminal)? = await events.next() else {
            Issue.record("expected the stream to end controlled")
            return
        }
        #expect(terminal?.id == "uitest-controlled-elsewhere")
        client.stop()
    }

    @Test func unknownTerminalStreamEndsGone() async throws {
        let client = try await connectedClient(.disconnected)
        let events = AsyncMailbox<GatewayStreamEvent>()
        _ = client.openStream(target: target(.disconnected), terminalID: "nope", role: .observer) { events.put($0) }
        #expect(await events.next() == .ended(.gone, terminal: nil))
        client.stop()
    }

    @Test func closingTheControllerStreamClearsControl() async throws {
        let client = try await connectedClient(.disconnected)
        let events = AsyncMailbox<GatewayStreamEvent>()
        let handle = client.openStream(target: target(.disconnected), terminalID: "uitest-disconnected", role: .controller) { events.put($0) }
        for _ in 0..<4 { _ = await events.next() }
        handle.close()
        // Ordered after the close on the same socket.
        let info = try #require(try await terminals(client, .disconnected).first)
        #expect(info.controller == nil)
        #expect(info.controlledBy == nil)
        client.stop()
    }

    // MARK: - Requests from programs

    /// The stand-in's request folder, and a controller stream of `uitest-asking`.
    private final class Requests {
        let folder = FileManager.default.temporaryDirectory.appending(path: "uitest-gateway-\(UUID().uuidString)")
        let client: GatewayClient
        let events = AsyncMailbox<GatewayStreamEvent>()
        let handle: GatewayStreamHandle

        init(accepts: [String] = ["batty/1"], beforeAttach: [String: String] = [:]) async throws {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for (name, json) in beforeAttach { try Data(json.utf8).write(to: folder.appending(path: name), options: .atomic) }
            let options = UITestGatewayOptions(environment: [UITestGatewayOptions.requestFolderEnvVar: folder.path])
            client = GatewayClient(opener: UITestGatewayChannelOpener(scenario: .requests, options: options), clock: TestClock())
            _ = await client.awaitConnected()
            handle = client.openStream(
                target: GatewayServerTarget(pin: UITestGatewayFixture.pin(for: .requests)), terminalID: UITestGatewayFixture.askingTerminal,
                role: .controller, ifUncontrolled: false, since: nil, resume: false, accepts: accepts, app: nil) { [events] in events.put($0) }
        }

        func write(_ json: String, to name: String) throws {
            try Data(json.utf8).write(to: folder.appending(path: name), options: .atomic)
        }

        func nextRequest() async throws -> ClientRequest {
            let event = await events.next { if case .frame(.clientRequest) = $0 { true } else { false } }
            guard case .frame(.clientRequest(let request))? = event else { throw UITestGatewayTestError.unexpectedReply }
            return request
        }

        /// The stand-in writes a file before it takes the next frame, so once it echoes this it has.
        func settle() async throws {
            handle.send(.input(Data("settled".utf8)))
            _ = try #require(await events.next { $0 == .frame(.output(Data("settled".utf8))) })
        }

        func text(_ name: String) -> String? { try? String(contentsOf: folder.appending(path: name), encoding: .utf8) }

        func end() {
            client.stop()
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private static let ask = #"{"terminal": "uitest-asking", "request": {"id": "r1", "token": "batty/1", "body": "{}"}}"#
    private static let heldAsk = #"{"terminal": "uitest-asking", "hold": true, "request": {"id": "r1", "token": "batty/1", "body": "{}"}}"#

    @Test func requestIsSentThenProceedsAndItsAnswerIsRecorded() async throws {
        let requests = try await Requests()
        defer { requests.end() }
        try requests.write(Self.ask, to: "1.send")
        #expect(try await requests.nextRequest() == ClientRequest(id: "r1", token: "batty/1", body: "{}"))
        requests.handle.send(.clientReply(ClientRequestReply(id: "r1", answer: .received)))
        #expect(try await requests.nextRequest() == ClientRequest(id: "r1", token: "batty/1", proceed: true))
        requests.handle.send(.clientReply(ClientRequestReply(id: "r1", answer: .done, body: "answer")))
        try await requests.settle()
        #expect(requests.text("r1.received") == "")
        #expect(requests.text("r1.done") == "answer")
        #expect(requests.text("uitest-asking.input") == "settled")
        #expect(requests.text("1.send") == nil)
    }

    @Test func heldRequestDoesNotProceed() async throws {
        let requests = try await Requests()
        defer { requests.end() }
        try requests.write(Self.heldAsk, to: "1.send")
        _ = try await requests.nextRequest()
        requests.handle.send(.clientReply(ClientRequestReply(id: "r1", answer: .received)))
        try requests.write(#"{"terminal": "uitest-asking", "request": {"id": "r1", "token": "batty/1", "cancelled": true, "reason": "timedOut"}}"#, to: "2.send")
        #expect(try await requests.nextRequest() == ClientRequest(id: "r1", token: "batty/1", cancelled: true, reason: .timedOut))
    }

    @Test func requestWrittenBeforeTheStreamIsSentOnceItOpens() async throws {
        let requests = try await Requests(beforeAttach: ["1.send": Self.ask])
        defer { requests.end() }
        #expect(try await requests.nextRequest().id == "r1")
    }

    @Test func requestOfAKindTheStreamDidNotListIsUnsupported() async throws {
        let requests = try await Requests(accepts: ["open/1"], beforeAttach: ["1.send": Self.ask])
        defer { requests.end() }
        try await requests.settle()
        #expect(requests.text("r1.unsupported") == "")
    }

    @Test func dropEndsTheStreamAndFreesTheTerminal() async throws {
        let requests = try await Requests()
        defer { requests.end() }
        try requests.write(#"{"terminal": "uitest-asking"}"#, to: "1.drop")
        let ended = await requests.events.next { if case .ended = $0 { true } else { false } }
        guard case .ended(.failed, _)? = ended else {
            Issue.record("expected the stream to fail")
            return
        }
        #expect(try await terminals(requests.client, .requests).allSatisfy { $0.controlledBy == nil })
    }

    @Test func requestsScenarioListsAnOwnTerminalAndItsChild() async throws {
        let client = try await connectedClient(.requests)
        let list = try await terminals(client, .requests)
        #expect(list.map(\.id) == [UITestGatewayFixture.askingTerminal, UITestGatewayFixture.workerTerminal])
        let mine = list.map { RemoteTerminalOwnership.isOwn($0, myKeyHash: UITestGatewayFixture.deviceKeyHash, myClient: BelfryTerminalTags.currentClientName) }
        #expect(mine == [true, false])
        #expect(list.last?.parent == UITestGatewayFixture.askingTerminal)
        client.stop()
    }
}

nonisolated enum UITestGatewayTestError: Error {
    case notConnected
    case unexpectedReply
}
