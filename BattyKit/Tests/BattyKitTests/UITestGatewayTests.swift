// UITestGatewayTests.swift

@testable import BattyKit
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
    }

    @Test func channelOpenerIgnoresTheOptionsWithoutAScenario() {
        let environment = [UITestGateway.testModeEnvVar: "1", UITestGatewayOptions.secondServerEnvVar: "1",
                           UITestGatewayOptions.titleCountFileEnvVar: "/tmp/unused"]
        #expect(GatewayClient.channelOpener(environment: environment, bundleIdentifier: "co.sstools.Batty.beta") is XPCGatewayChannelOpener)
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

    @Test func mixedScenarioCoversEveryPopoverGroup() async throws {
        let client = try await connectedClient(.mixed)
        let device = try await device(client, .mixed)
        _ = try await terminals(client, .mixed)
        let list = try await terminals(client, .mixed)
        let myClient = BelfryTerminalTags.currentClientName
        let groups = Set(list.compactMap { info -> RemoteTerminalPopoverGroup? in
            let mine = RemoteTerminalOwnership.isOwn(info, myKeyHash: device.keyHash, myClient: myClient)
            let group = RemoteTerminalGroups.classify(info, mine: mine, openHere: false, endedUnseen: info.id == "uitest-ended")
            let disconnected = RemoteTerminalOwnership.listsAsDisconnected(info, myKeyHash: device.keyHash, myClient: myClient, shownHere: false)
            return RemoteTerminalGroups.popoverGroup(info, group: group, showAll: false, disconnected: disconnected)
        })
        #expect(groups == [.needsYou, .disconnected, .agents, .running, .ended])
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
}

nonisolated enum UITestGatewayTestError: Error {
    case notConnected
    case unexpectedReply
}
