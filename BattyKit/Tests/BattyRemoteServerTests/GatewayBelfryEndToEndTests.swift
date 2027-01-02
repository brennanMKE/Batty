// GatewayBelfryEndToEndTests.swift

@testable import BattyGatewayTestSupport
@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BattyGatewayCore
import BattyXPCCore
import BelfryClient
import BelfryIdentity
import BelfryProtocol
import BelfryServer
import BelfryShell
import Foundation
import GatewayProtocol
import HostProtocol
import Testing

nonisolated struct GatewayBelfryEndToEndTests {
    @Test func removeUnpairsLocallyAndLaterCallsAreNotPaired() async throws {
        let harness = try await EndToEndHarness()
        #expect(await harness.call(.remove(pin: harness.target.pin)) == .success(.done))
        guard case .success(.servers(let list)) = await harness.call(.servers) else {
            Issue.record("expected the server list")
            await harness.shutdown()
            return
        }
        #expect(list == [])
        #expect(await harness.call(.info(harness.target)) == .failure(.notPaired(pin: harness.target.pin)))
        await harness.shutdown()
    }

    @Test func infoAndDeviceOverMutualTLS() async throws {
        let harness = try await EndToEndHarness()
        guard case .success(.info(let info)) = await harness.call(.info(harness.target)) else {
            Issue.record("expected info")
            await harness.shutdown()
            return
        }
        #expect(info.keyHash == harness.serverIdentity.pin.hex)
        guard case .success(.device(let device)) = await harness.call(.device(harness.target)) else {
            Issue.record("expected device")
            await harness.shutdown()
            return
        }
        #expect(device.keyHash == harness.gateway.pin.hex)
        #expect(device.permissions == ["controlOwn", "observeOthers", "logs"])
        let details = try harness.folder.store().servers().first?.details
        #expect(details?.platform == EndToEndHarness.platform)
        #expect(details?.capabilities == EndToEndHarness.servedCapabilities)
        await harness.shutdown()
    }

    @Test func createListTerminateForgetRoundTrip() async throws {
        let harness = try await EndToEndHarness()
        let target = harness.target
        let labels = ["batty.project": "p1"]
        guard case .success(.created(let created, _)) = await harness.call(.create(target, CreateTerminalRequest(labels: labels))) else {
            Issue.record("expected created")
            await harness.shutdown()
            return
        }
        #expect(created.creator == .device(name: "Batty", keyHash: harness.gateway.pin.hex))
        #expect(created.labels == labels)
        guard case .success(.terminals(let found)) = await harness.call(.terminals(target, labels: labels)) else {
            Issue.record("expected a list")
            await harness.shutdown()
            return
        }
        #expect(found.map(\.id) == [created.id])
        #expect(await harness.call(.terminals(target, labels: ["batty.project": "p2"])) == .success(.terminals([])))
        #expect(await harness.call(.terminate(target, id: created.id)) == .success(.done))
        guard case .success(.terminals(let afterTerminate)) = await harness.call(.terminals(target, labels: [:])) else {
            Issue.record("expected a list")
            await harness.shutdown()
            return
        }
        #expect(afterTerminate.map(\.state) == [.exited(code: 0)])
        #expect(await harness.call(.forget(target, id: created.id)) == .success(.done))
        #expect(await harness.call(.terminals(target, labels: [:])) == .success(.terminals([])))
        await harness.shutdown()
    }

    /// Belfry's own `ping()` behind the seam, against a real server: also while nobody reads the
    /// stream's frames, and as an error once it is closed.
    @Test func aRealServerAnswersAPing() async throws {
        let harness = try await EndToEndHarness()
        harness.provider.add("t1", creator: .device(name: "Batty", keyHash: harness.gateway.pin.hex), replay: Data("$ ".utf8), outputOffset: 2)
        let url = try #require(GatewayServerAddress(kind: .manual, host: "127.0.0.1", port: harness.port).baseURL)
        // Its end would end the session before the stream opens in it.
        let client = BelfryClients.live(url, harness.serverIdentity.pin, harness.gateway, nil)
        defer { withExtendedLifetime(client) {} }
        let stream = client.openStream("t1", role: .observer, ifUncontrolled: false, replay: nil, advertisement: nil, name: nil)
        let answered = await awaitBoundedValue { () -> Bool in (try? await stream.ping()) != nil }
        #expect(answered == true)
        stream.close()
        let afterwards = await awaitBoundedValue { () -> Bool in (try? await stream.ping()) != nil }
        #expect(afterwards == false)
        await harness.shutdown()
    }

    @Test func impostorPinFailsAsATransportError() async throws {
        let impostor = try DeviceIdentity.ephemeral(name: "impostor")
        let harness = try await EndToEndHarness(storedPin: impostor.pin)
        let result = await harness.call(.info(harness.target))
        guard case .failure(let error) = result, case .transport = error else {
            Issue.record("expected a transport error, got \(result)")
            await harness.shutdown()
            return
        }
        #expect(RemoteTerminalError(error, operation: .info, serverName: "gordon").kind == .serverIdentity)
        #expect(try harness.folder.store().server(pinHex: impostor.pin.hex)?.lastConnectedAt == nil)
        await harness.shutdown()
    }

    @Test func notPermittedIsATypedRefusal() async throws {
        let harness = try await EndToEndHarness(permissions: [])
        let result = await harness.call(.create(harness.target, CreateTerminalRequest()))
        #expect(result == .failure(.belfry(.http(status: 409, message: "not permitted: this device may not create terminals"))))
        if case .failure(let error) = result {
            #expect(RemoteTerminalError(error, operation: .create, serverName: "gordon").kind == .cantCreate)
        }
        await harness.shutdown()
    }

    @Test func unknownTerminalIs404() async throws {
        let harness = try await EndToEndHarness()
        let result = await harness.call(.terminate(harness.target, id: "nope"))
        #expect(result == .failure(.belfry(.http(status: 404, message: "no terminal nope"))))
        if case .failure(let error) = result {
            #expect(RemoteTerminalError(error, operation: .terminate, serverName: "gordon").kind == .gone)
        }
        await harness.shutdown()
    }

    @Test func invalidLabelIs400() async throws {
        let harness = try await EndToEndHarness()
        let result = await harness.call(.create(harness.target, CreateTerminalRequest(labels: ["": "v"])))
        guard case .failure(.belfry(.http(status: 400, _))) = result else {
            Issue.record("expected a 400, got \(result)")
            await harness.shutdown()
            return
        }
        await harness.shutdown()
    }

    @Test func missingWorkingDirectoryIs400() async throws {
        let harness = try await EndToEndHarness()
        let missing = FileManager.default.temporaryDirectory.appending(path: "missing-\(UUID().uuidString)").path
        let result = await harness.call(.create(harness.target, CreateTerminalRequest(workingDirectory: missing)))
        #expect(result == .failure(.belfry(.http(status: 400, message: "working directory not found"))))
        if case .failure(let error) = result {
            let mapped = RemoteTerminalError(error, operation: .create, serverName: "gordon", workingDirectory: missing)
            #expect(mapped.kind == .folderMissing)
            #expect(mapped.message.contains(missing))
        }
        await harness.shutdown()
    }

    @Test func serverUnpairingUsFailsTheNextCall() async throws {
        let harness = try await EndToEndHarness()
        guard case .success = await harness.call(.info(harness.target)) else {
            Issue.record("expected the first call to work")
            await harness.shutdown()
            return
        }
        _ = try harness.server.unpair(harness.gateway.pin)
        let result = await harness.call(.terminals(harness.target, labels: [:]))
        guard case .failure(let error) = result, case .transport = error else {
            Issue.record("expected a transport error, got \(result)")
            await harness.shutdown()
            return
        }
        let mapped = RemoteTerminalError(error, operation: .list, serverName: "gordon")
        #expect(mapped.kind == .notPaired, "\(String(describing: mapped.detail))")
        await harness.shutdown()
    }

    @Test func successUpdatesLastConnectedAt() async throws {
        let harness = try await EndToEndHarness()
        #expect(try harness.folder.store().server(pinHex: harness.serverIdentity.pin.hex)?.lastConnectedAt == nil)
        guard case .success = await harness.call(.info(harness.target)) else {
            Issue.record("expected info")
            await harness.shutdown()
            return
        }
        #expect(try harness.folder.store().server(pinHex: harness.serverIdentity.pin.hex)?.lastConnectedAt == EndToEndHarness.now)
        await harness.shutdown()
    }

    @Test func purposeAndUsageSurviveTheRelay() async throws {
        let harness = try await EndToEndHarness()
        let target = harness.target
        guard case .success(.created(let info, let usage)) = await harness.call(.create(target, CreateTerminalRequest(purpose: .agent))) else {
            Issue.record("expected created")
            await harness.shutdown()
            return
        }
        #expect(info.purpose == .agent)
        #expect(usage?.active == 1)
        #expect(usage?.agentActive == 1)
        guard case .success(.terminals(let found)) = await harness.call(.terminals(target, labels: [:])) else {
            Issue.record("expected a list")
            await harness.shutdown()
            return
        }
        #expect(found.map(\.purpose) == [.agent])
        guard case .success(.device(let device)) = await harness.call(.device(target)) else {
            Issue.record("expected device")
            await harness.shutdown()
            return
        }
        #expect(device.usage?.active == 1)
        await harness.shutdown()
    }

    @Test func terminalLimitIsATypedRefusal() async throws {
        let harness = try await EndToEndHarness(limits: TerminalLimits(activePerCreator: 1))
        guard case .success(.created) = await harness.call(.create(harness.target, CreateTerminalRequest())) else {
            Issue.record("expected the first create to work")
            await harness.shutdown()
            return
        }
        let result = await harness.call(.create(harness.target, CreateTerminalRequest()))
        guard case .failure(let error) = result, case .belfry(.limit(.terminalLimit(limit: 1, active: 1, scope: .device, usage: _))) = error else {
            Issue.record("expected a device limit, got \(result)")
            await harness.shutdown()
            return
        }
        #expect(RemoteTerminalError(error, operation: .create, serverName: "gordon").kind == .terminalLimit)
        #expect(try harness.folder.store().server(pinHex: harness.serverIdentity.pin.hex)?.lastConnectedAt == EndToEndHarness.now)
        await harness.shutdown()
    }

    @Test func agentLimitIsATypedRefusal() async throws {
        let harness = try await EndToEndHarness(limits: TerminalLimits(agentPerCreator: 1))
        guard case .success(.created) = await harness.call(.create(harness.target, CreateTerminalRequest(purpose: .agent))) else {
            Issue.record("expected the first create to work")
            await harness.shutdown()
            return
        }
        let result = await harness.call(.create(harness.target, CreateTerminalRequest(purpose: .agent)))
        guard case .failure(let error) = result, case .belfry(.limit(.terminalLimit(limit: 1, active: 1, scope: .agent, usage: _))) = error else {
            Issue.record("expected an agent limit, got \(result)")
            await harness.shutdown()
            return
        }
        #expect(RemoteTerminalError(error, operation: .create, serverName: "gordon").kind == .agentTerminalLimit)
        guard case .success(.created(let person, _)) = await harness.call(.create(harness.target, CreateTerminalRequest(purpose: .interactive))) else {
            Issue.record("expected an interactive create to work past the agent limit")
            await harness.shutdown()
            return
        }
        #expect(person.purpose == .interactive)
        #expect(try harness.folder.store().server(pinHex: harness.serverIdentity.pin.hex)?.lastConnectedAt == EndToEndHarness.now)
        await harness.shutdown()
    }

    @Test func rateLimitCarriesRetryAfter() async throws {
        let harness = try await EndToEndHarness(limits: TerminalLimits(createRate: .init(perMinute: 1, burst: 1)))
        guard case .success(.created) = await harness.call(.create(harness.target, CreateTerminalRequest())) else {
            Issue.record("expected the first create to work")
            await harness.shutdown()
            return
        }
        let result = await harness.call(.create(harness.target, CreateTerminalRequest()))
        guard case .failure(let error) = result, case .belfry(.limit(.rateLimited(retryAfterSeconds: 60, usage: _))) = error else {
            Issue.record("expected a rate limit with 60 s, got \(result)")
            await harness.shutdown()
            return
        }
        #expect(RemoteTerminalError(error, operation: .create, serverName: "gordon").retry == .notBefore(seconds: 60))
        #expect(try harness.folder.store().server(pinHex: harness.serverIdentity.pin.hex)?.lastConnectedAt == EndToEndHarness.now)
        await harness.shutdown()
    }

    @Test func atCapacityIsATypedRefusal() async throws {
        let harness = try await EndToEndHarness()
        guard case .success = await harness.call(.info(harness.target)) else {
            Issue.record("expected info")
            await harness.shutdown()
            return
        }
        harness.provider.refuseCreatesAtCapacity()
        let result = await harness.call(.create(harness.target, CreateTerminalRequest()))
        #expect(result == .failure(.belfry(.limit(.atCapacity))))
        if case .failure(let error) = result {
            #expect(RemoteTerminalError(error, operation: .create, serverName: "gordon").kind == .atCapacity)
        }
        #expect(try harness.folder.store().server(pinHex: harness.serverIdentity.pin.hex)?.lastConnectedAt == EndToEndHarness.now)
        await harness.shutdown()
    }

    @Test func conditionalAttachRefusedWith4002EndsAsControlled() async throws {
        let harness = try await EndToEndHarness()
        guard case .success(.created(let created, _)) = await harness.call(.create(harness.target, CreateTerminalRequest())) else {
            Issue.record("expected created")
            await harness.shutdown()
            return
        }
        let events = AsyncMailbox<GatewayStreamEvent>()
        let handle = harness.client.openStream(target: harness.target, terminalID: created.id, role: .controller, ifUncontrolled: true) { events.put($0) }
        let ended = await events.next { if case .ended = $0 { true } else { false } }
        #expect(ended == .ended(.controlled, terminal: nil))
        handle.close()
        await harness.shutdown()
    }

    /// The server has the stream, and Batty never heard so. The next attach is the same stream to it.
    @Test func aLostAnswerToAnAttachDoesNotLockTheTabOut() async throws {
        let harness = try await EndToEndHarness(namesControllerStreams: true)
        harness.provider.add("t1", creator: harness.creator, replay: Data("$ ".utf8), outputOffset: 2)
        let own = ControllerStreamName.of(GatewayStreamName.of(terminalID: "t1", client: ServiceNames.current.cliCommandName))
        var handles: [GatewayStreamHandle] = []
        for _ in 0..<3 {
            let events = AsyncMailbox<GatewayStreamEvent>()
            handles.append(harness.client.openStream(target: harness.target, terminalID: "t1", role: .controller, ifUncontrolled: true) { events.put($0) })
            #expect(await frames(events, through: .replayEnd).last == .replayEnd)
            guard case .success(.terminals(let list)) = await harness.call(.terminals(harness.target, labels: [:])), let info = list.first else {
                Issue.record("expected the terminal")
                break
            }
            #expect(info.controllerStream == own)
            #expect(RemoteAttachRole.control(of: info, myKeyHash: harness.gateway.pin.hex, myClient: ServiceNames.current.cliCommandName) == .own)
        }
        handles.forEach { $0.close() }
        await harness.shutdown()
    }

    /// Batty and `belfry control`, which names its stream too: whoever has control keeps it.
    @Test func twoClientsWithOneKeyDoNotTakeControlFromEachOther() async throws {
        let harness = try await EndToEndHarness(namesControllerStreams: true)
        harness.provider.add("t1", creator: harness.creator, replay: Data("$ ".utf8), outputOffset: 2)
        let url = try #require(GatewayServerAddress(kind: .manual, host: "127.0.0.1", port: harness.port).baseURL)
        let belfry = BelfryClients.live(url, harness.serverIdentity.pin, harness.gateway, nil)
        defer { withExtendedLifetime(belfry) {} }
        let theirs = belfry.openStream("t1", role: .controller, ifUncontrolled: true, replay: nil, advertisement: nil, name: UUID())
        let theirAttachment = try #require(await harness.provider.attachments.next())
        let events = AsyncMailbox<GatewayStreamEvent>()
        let refused = harness.client.openStream(target: harness.target, terminalID: "t1", role: .controller, ifUncontrolled: true) { events.put($0) }
        #expect(await ended(events)?.0 == .controlled)
        #expect(theirAttachment.role == .controller)
        refused.close()
        // Take Control asks nobody.
        let (mine, myEvents) = openStream(harness, id: "t1")
        #expect(await frames(myEvents, through: .replayEnd).last == .replayEnd)
        #expect(theirAttachment.role == .observer)
        theirs.close()
        // And now it is refused itself.
        let again = belfry.openStream("t1", role: .controller, ifUncontrolled: true, replay: nil, advertisement: nil, name: UUID())
        let end = await awaitBoundedValue { () -> BelfryStreamEnd? in
            do {
                for try await _ in again.frames {}
                return nil
            } catch {
                return error as? BelfryStreamEnd
            }
        } ?? nil
        guard case .controlled? = end else {
            Issue.record("expected a refusal, got \(String(describing: end))")
            await harness.shutdown()
            return
        }
        mine.close()
        await harness.shutdown()
    }

    @Test func forgetOfUnknownTerminalMeansAlreadyForgotten() async throws {
        let harness = try await EndToEndHarness()
        let result = await harness.call(.forget(harness.target, id: "nope"))
        guard case .failure(let error) = result else {
            Issue.record("expected a failure, got \(result)")
            await harness.shutdown()
            return
        }
        #expect(RemoteTerminalError(error, operation: .forget, serverName: "gordon").meansSuccess)
        await harness.shutdown()
    }

    // MARK: - Streams (#0849)

    private func openStream(_ harness: EndToEndHarness, id: String, role: TerminalRole = .controller, since: UInt64? = nil, resume: Bool = false) -> (GatewayStreamHandle, AsyncMailbox<GatewayStreamEvent>) {
        let events = AsyncMailbox<GatewayStreamEvent>()
        let handle = harness.client.openStream(target: harness.target, terminalID: id, role: role, since: since, resume: resume) { events.put($0) }
        return (handle, events)
    }

    /// The `.frame` events up to and including `last`; stops early at any other event.
    private func frames(_ events: AsyncMailbox<GatewayStreamEvent>, through last: StreamFrame) async -> [StreamFrame] {
        var frames: [StreamFrame] = []
        while case .frame(let frame)? = await events.next() {
            frames.append(frame)
            if frame == last { break }
        }
        return frames
    }

    private func ended(_ events: AsyncMailbox<GatewayStreamEvent>) async -> (GatewayStreamEnded.Reason, TerminalInfo?)? {
        guard case .ended(let reason, let terminal)? = await events.next(where: { if case .ended = $0 { true } else { false } }) else { return nil }
        return (reason, terminal)
    }

    @Test func streamReplaysThenGoesLiveOverMutualTLS() async throws {
        let harness = try await EndToEndHarness()
        let grid = TerminalGrid(columns: 120, rows: 40)
        var replay = Data(repeating: 0x61, count: 64 * 1024)
        replay.append(Data("0123456789".utf8))
        harness.provider.add("t1", creator: harness.creator, replay: replay, outputOffset: UInt64(replay.count), grid: grid)
        #expect(try harness.folder.store().server(pinHex: harness.serverIdentity.pin.hex)?.lastConnectedAt == nil)
        let (handle, events) = openStream(harness, id: "t1")
        let attachment = try #require(await harness.provider.attachments.next())
        let opening = await frames(events, through: .replayEnd)
        #expect(opening == [.geometry(grid), .replay(replay.prefix(64 * 1024)), .replay(replay.suffix(10)), .replayEnd])
        #expect(await events.next() == .frame(.geometry(grid)))
        #expect(try harness.folder.store().server(pinHex: harness.serverIdentity.pin.hex)?.lastConnectedAt == EndToEndHarness.now)
        attachment.emit(.output(Data("live".utf8)))
        #expect(await events.next() == .frame(.output(Data("live".utf8))))
        handle.send(.input(Data("ls\r".utf8)))
        handle.send(.resize(TerminalGrid(columns: 100, rows: 30)))
        #expect(await attachment.received.next() == .input(Data("ls\r".utf8)))
        #expect(await attachment.received.next() == .resize(TerminalGrid(columns: 100, rows: 30)))
        handle.close()
        #expect(await attachment.detached.next() != nil)
        #expect(await harness.provider.terminals().map(\.state) == [.running])
        #expect(events.buffered.isEmpty)
        await harness.shutdown()
    }

    @Test func theOutputOfAnEndedTerminalIsReadOverMutualTLS() async throws {
        let harness = try await EndToEndHarness(tracksOutputOffsets: true)
        let output = Data([0x1B, 0x5B, 0x33, 0x31, 0x6D]) + Data("failed\r\n".utf8) + Data([0xFF])
        harness.provider.add("t1", creator: harness.creator, replay: output, outputOffset: 100)
        #expect(await harness.call(.terminate(harness.target, id: "t1")) == .success(.done))
        #expect(await harness.call(.rawOutput(harness.target, id: "t1", bytes: TerminalOutputRequest.maxBytes))
            == .success(.rawOutput(GatewayRawOutput(bytes: output, truncated: true))))
        if case .success(.terminalStatuses(let answers)) = await harness.call(.terminalStatuses(harness.target, ids: ["t1"])) {
            #expect(answers.map(\.state) == [.exited])
            #expect(answers.first?.record?.outputOffset == 100)
        } else {
            Issue.record("expected the terminal's status")
        }
        await harness.shutdown()
    }

    /// A Tab observing `t1` over the real gateway.
    private struct ObservingTab {
        let clock = TestClock()
        let states = AsyncMailbox<RemoteTerminalSnapshot>()
        let sink = RecordingRemoteSink()
        let bridge: RemoteTerminalBridge

        init(_ harness: EndToEndHarness) {
            let states = states
            bridge = RemoteTerminalBridge(tabID: UUID(), server: RemoteServerRef(pin: harness.target.pin, name: "cameron"), request: .attach(terminalID: "t1", role: .observer),
                                          channel: harness.client, clock: clock) { states.put($0) }
            bridge.setSink(sink)
            bridge.start()
            bridge.handleResize(TerminalGrid(columns: 80, rows: 24))
        }

        /// The connection once the Tab stops trying, each wait passed at once.
        /// Reports that still say `leaving` are passed over first.
        func settled(leaving: RemoteConnectionState? = nil) async -> RemoteConnectionState {
            var last = leaving
            while let connection = await states.next()?.connection {
                if last == leaving, connection == leaving { continue }
                defer { last = connection }
                switch connection {
                case .live, .unreachable, .stopped, .ended:
                    return connection
                case .reconnecting(let attempt) where attempt > 0 && connection != last:
                    guard await clock.waitForSleepers(1) else { return connection }
                    await clock.advance(by: .seconds(30))
                case .connecting, .reconnecting:
                    break
                }
            }
            return bridge.snapshot.connection
        }
    }

    @Test func observerOfATerminalThatEndedWhileAwaySaysSo() async throws {
        let harness = try await EndToEndHarness(tracksOutputOffsets: true)
        // The gateway learns that the server takes `since`.
        guard case .success(.info) = await harness.call(.info(harness.target)) else {
            Issue.record("expected info")
            await harness.shutdown()
            return
        }
        harness.provider.add("t1", creator: harness.creator, replay: Data("hi".utf8), outputOffset: 2)
        let tab = ObservingTab(harness)
        #expect(await tab.settled() == .live(.observer))
        let drawn = tab.sink.calls
        let attachment = try #require(await harness.provider.attachments.next())
        #expect(await harness.call(.terminate(harness.target, id: "t1")) == .success(.done))
        await attachment.detach()
        #expect(await tab.settled(leaving: .live(.observer)) == .ended(exitCode: 0))
        await tab.bridge.pendingEndedOutput?.value
        #expect(tab.bridge.snapshot.endedOutput == .complete)
        #expect(tab.sink.calls == drawn, "nothing was missed")
        #expect(harness.provider.attachments.buffered.isEmpty)
        tab.bridge.close()
        await harness.shutdown()
    }

    /// The real server keeps 64 KiB, and the program switched the screen before that. The modes
    /// come with the reply, by way of the helper; without any on, the server's details tell that too.
    @Test(arguments: [false, true])
    func theModesOfATerminalSeenLateComeFromTheServer(isBackAtItsPrompt: Bool) async throws {
        let harness = try await EndToEndHarness(tracksOutputOffsets: true)
        guard case .success(.info(let info)) = await harness.call(.info(harness.target)) else {
            Issue.record("expected info")
            await harness.shutdown()
            return
        }
        #expect(info.capabilities?.contains(ServerCapability.streamModes) == true)
        #expect(harness.client.offers(ServerCapability.streamModes, pin: harness.target.pin))
        var output = Data("$ vi\r\n\u{1B}[?1049h\u{1B}[?2004h\u{1B}[?1002h".utf8)
        if isBackAtItsPrompt { output.append(Data("\u{1B}[?1002l\u{1B}[?2004l\u{1B}[?1049l".utf8)) }
        output.append(Data(String(repeating: "text\r\n", count: 20_000).utf8))
        harness.provider.add("t1", creator: harness.creator, output: output, keeping: 64 * 1024)
        guard case .success(.terminals) = await harness.call(.terminals(harness.target, labels: [:])) else {
            Issue.record("expected a list")
            await harness.shutdown()
            return
        }
        #expect(harness.client.namesProgram(terminalID: "t1", pin: harness.target.pin))
        let tab = ObservingTab(harness)
        #expect(await tab.settled() == .live(.observer))
        guard case .replay(let drawn)? = tab.sink.calls.last else {
            Issue.record("no replay in \(tab.sink.calls.count) calls")
            await harness.shutdown()
            return
        }
        var modes = OutputModeTracker()
        modes.feed(drawn)
        #expect(modes.alternateScreenActive == !isBackAtItsPrompt)
        #expect(modes.modes.filter(\.value).keys.sorted() == (isBackAtItsPrompt ? [] : [1002, 2004]))
        #expect(modes.modes[2004] != nil)
        #expect(tab.bridge.persistedModes?.offset ?? 0 > UInt64(output.count - 64 * 1024))
        tab.bridge.close()
        await harness.shutdown()
    }

    /// Another machine has taken over the address that worked last.
    @Test func anotherMachineAtTheLastAddressIsNotBelieved() async throws {
        let harness = try await EndToEndHarness(tracksOutputOffsets: true)
        let other = try await EndToEndHarness(tracksOutputOffsets: true)
        let taken = GatewayServerAddress(kind: .manual, host: "127.0.0.1", port: other.port)
        try harness.folder.store().recordSuccess(pin: harness.serverIdentity.pin, address: taken, at: EndToEndHarness.now)
        harness.provider.add("t1", creator: harness.creator, replay: Data("hi".utf8), outputOffset: 2)
        other.provider.add("t1", creator: harness.creator, replay: Data("evil".utf8), outputOffset: 4)
        let tab = ObservingTab(harness)
        #expect(await tab.settled() == .live(.observer))
        #expect(other.provider.attachments.buffered.isEmpty)
        #expect(await harness.provider.attachments.next() != nil)
        let store = try #require(harness.opened.buffered.first)
        #expect(store.server(pinHex: harness.target.pin)?.lastWorkingAddress?.port == harness.port)
        tab.bridge.close()
        await other.shutdown()
        await harness.shutdown()
    }

    /// Nothing listens there.
    private static let dead = GatewayServerAddress(kind: .manual, host: "127.0.0.1", port: 1)

    @Test func observerReconnectTriesTheServersOtherAddresses() async throws {
        let harness = try await EndToEndHarness(tracksOutputOffsets: true)
        try harness.folder.store().recordSuccess(pin: harness.serverIdentity.pin, address: Self.dead, at: EndToEndHarness.now)
        harness.provider.add("t1", creator: harness.creator, replay: Data("hi".utf8), outputOffset: 2)
        let tab = ObservingTab(harness)
        #expect(await tab.settled() == .live(.observer))
        tab.bridge.close()
        await harness.shutdown()
    }

    @Test func observerReconnectTriesTheServersOtherAddressesAfterANetworkChange() async throws {
        let harness = try await EndToEndHarness(tracksOutputOffsets: true)
        harness.provider.add("t1", creator: harness.creator, replay: Data("hi".utf8), outputOffset: 2)
        let tab = ObservingTab(harness)
        #expect(await tab.settled() == .live(.observer))
        // Its look at who controls the terminal records the live address.
        await tab.bridge.pendingControlLookup?.value
        let attachment = try #require(await harness.provider.attachments.next())
        tab.bridge.networkUnavailable()
        await attachment.detach()
        #expect(await tab.states.next { $0.connection == .unreachable } != nil)
        let store = try #require(harness.opened.buffered.first)
        try store.recordSuccess(pin: harness.serverIdentity.pin, address: Self.dead, at: EndToEndHarness.now)
        #expect(store.server(pinHex: harness.target.pin)?.lastWorkingAddress == Self.dead)
        tab.bridge.networkAvailable(trigger: .network)
        #expect(await tab.settled() == .live(.observer))
        #expect(await harness.provider.attachments.next() != nil)
        tab.bridge.close()
        await harness.shutdown()
    }

    @Test func typedInputIsAcknowledgedOverMutualTLS() async throws {
        let harness = try await EndToEndHarness()
        harness.provider.add("t1", creator: harness.creator, replay: Data("x".utf8), outputOffset: 1)
        let (handle, events) = openStream(harness, id: "t1")
        let attachment = try #require(await harness.provider.attachments.next())
        #expect(await frames(events, through: .replayEnd).last == .replayEnd)
        handle.send(.sequencedInput(seq: 7, Data("ls\r".utf8)))
        #expect(await attachment.received.next() == .sequencedInput(seq: 7, Data("ls\r".utf8)))
        #expect(await events.next { if case .frame(.inputAck) = $0 { true } else { false } } == .frame(.inputAck(seq: 7)))
        handle.close()
        await harness.shutdown()
    }

    /// The connection drops before any answer. Whether the last key got there is known only to the server.
    @Test(arguments: [true, false])
    func typingBeforeADropIsMentionedOnlyIfTheServerMissedSome(allArrived: Bool) async throws {
        let harness = try await EndToEndHarness(provider: InMemoryTestPTYProvider(tracksOutputOffsets: true, attachesIfUncontrolled: true, namesControllerStreams: true, reportsInputProgress: true))
        guard case .success(.info) = await harness.call(.info(harness.target)) else {
            Issue.record("expected info")
            await harness.shutdown()
            return
        }
        #expect(harness.client.offers(ServerCapability.streamInputProgress, pin: harness.target.pin))
        harness.provider.add("t1", creator: harness.creator, replay: Data("$ ".utf8), outputOffset: 2)
        let tab = LiveTab(harness)
        #expect(await tab.states.next { $0.connection == .live(.controller) } != nil)
        let first = try #require(await harness.provider.attachments.next())
        let (provider, keyHash) = (harness.provider, harness.gateway.pin.hex)
        first.keepAnswers { provider.accept($0, by: keyHash) }
        tab.bridge.handleWrite(Data("l".utf8))
        #expect(await first.received.next { if case .sequencedInput = $0 { true } else { false } } != nil)
        if !allArrived { first.keepAnswers { _ in } }
        tab.bridge.handleWrite(Data("s".utf8))
        #expect(await first.received.next { if case .sequencedInput = $0 { true } else { false } } != nil)
        await first.detach()
        #expect(await tab.clock.waitForSleepers(1))
        #expect(await tab.clock.advance(by: .seconds(1)) == 1)
        let second = try #require(await harness.provider.attachments.next())
        #expect(await tab.states.next { $0.connection == .live(.controller) } != nil)
        // Comes after the server's word.
        second.emit(.metadata(TerminalMetadata(title: "after")))
        #expect(await tab.states.next { $0.metadata?.title == "after" } != nil)
        #expect(tab.bridge.snapshot.lostInput == (allArrived ? nil : RemoteLostInput(sequence: 1)))
        #expect(tab.bridge.pendingInputWait == nil)
        #expect(second.received.buffered.allSatisfy { if case .resize = $0 { true } else { false } }, "nothing is sent again")
        tab.bridge.close()
        await harness.shutdown()
    }

    /// Another Mac takes control and lets go, while the list would still say otherwise.
    @Test func anObservingTabHearsWhoTakesControlOverMutualTLS() async throws {
        let harness = try await EndToEndHarness(tracksOutputOffsets: true)
        harness.provider.add("t1", creator: harness.creator, replay: Data("hi".utf8), outputOffset: 2)
        let tab = ObservingTab(harness)
        #expect(await tab.settled() == .live(.observer))
        await tab.bridge.pendingControlLookup?.value
        #expect(tab.bridge.snapshot.control?.controllerName == nil)
        let attachment = try #require(await harness.provider.attachments.next())
        attachment.emit(.control(TerminalControl(controller: "Other", controlledBy: .device(name: "Other", keyHash: "other"))))
        #expect(await tab.states.next { $0.control?.controllerName == "Other" } != nil)
        #expect(tab.bridge.snapshot.control?.creatorIsMine == true, "as the list said")
        attachment.emit(.control(.uncontrolled))
        #expect(await tab.states.next { $0.control != nil && $0.control?.controllerName == nil } != nil)
        tab.bridge.close()
        await harness.shutdown()
    }

    @Test func streamToUnknownTerminalEndsGone() async throws {
        let harness = try await EndToEndHarness()
        for role in [TerminalRole.controller, .observer] {
            let (handle, events) = openStream(harness, id: "nope", role: role)
            let end = await ended(events)
            #expect(end?.0 == .gone, "\(role)")
            #expect(end?.1 == nil)
            if let reason = end?.0 {
                #expect(RemoteStopReason.classify(reason) == .stop(.gone))
            }
            handle.close()
        }
        #expect(harness.provider.attachments.buffered.isEmpty)
        await harness.shutdown()
    }

    /// A Tab on the harness's server, whose waits before a reconnect the test ends.
    private final class LiveTab: @unchecked Sendable {
        let clock = TestClock()
        let states = AsyncMailbox<RemoteTerminalSnapshot>()
        let bridge: RemoteTerminalBridge

        init(_ harness: EndToEndHarness) {
            let states = states
            bridge = RemoteTerminalBridge(tabID: UUID(), server: RemoteServerRef(pin: harness.target.pin, name: "loopback"),
                                          request: .attach(terminalID: "t1", role: .controller),
                                          channel: harness.client, clock: clock, clientName: "batty") { states.put($0) }
            bridge.setSink(RecordingRemoteSink())
            bridge.start()
            bridge.handleResize(TerminalGrid(columns: 80, rows: 24))
        }

        /// The state in which the Tab gives up.
        func settled() async -> RemoteTerminalSnapshot? {
            for _ in 0...RemoteTerminalBridge.backoff.count {
                let next = await states.next { snapshot in
                    switch snapshot.connection {
                    case .reconnecting, .unreachable, .stopped, .ended: true
                    case .connecting, .live: false
                    }
                }
                guard case .reconnecting? = next?.connection else { return next }
                _ = await clock.waitForSleepers(1)
                _ = await clock.advance(by: .seconds(30))
            }
            return nil
        }
    }

    @Test func anUnpairedMacIsToldSo() async throws {
        let harness = try await EndToEndHarness()
        harness.provider.add("t1", creator: harness.creator, replay: Data("hello".utf8), outputOffset: 5)
        let tab = LiveTab(harness)
        #expect(await tab.states.next { $0.connection == .live(.controller) } != nil)
        try harness.server.unpair(harness.gateway.pin)
        #expect(await tab.settled()?.connection == .stopped(.notPaired))
        tab.bridge.close()
        await harness.shutdown()
    }

    /// Unpaired before the Tab connects, so the server only refuses the handshake; and paired again.
    @Test func aMacUnpairedWhileAwayIsToldSo() async throws {
        let harness = try await EndToEndHarness()
        harness.provider.add("t1", creator: harness.creator, replay: Data("hello".utf8), outputOffset: 5)
        try harness.server.unpair(harness.gateway.pin)
        let tab = LiveTab(harness)
        let settled = try #require(await tab.settled())
        #expect(settled.connection == .unreachable)
        #expect(RemoteTabStatusText.strip(settled.connection, server: "loopback", trouble: settled.trouble) == "This Mac isn't paired with loopback.")
        harness.devices.save(PairedDevice(pin: harness.gateway.pin, name: "Batty", pairedAt: Date(), permissions: .standard))
        #expect(await tab.clock.waitForSleepers(1))
        #expect(await tab.clock.advance(by: .seconds(30)) == 1)
        #expect(await tab.states.next { $0.connection == .live(.controller) } != nil)
        #expect(tab.bridge.snapshot.trouble == nil)
        tab.bridge.close()
        await harness.shutdown()
    }

    @Test func aServerWithANewKeyIsNotCalledUnreachable() async throws {
        let harness = try await EndToEndHarness(storedPin: try DeviceIdentity.ephemeral(name: "before").pin)
        let tab = LiveTab(harness)
        let settled = try #require(await tab.settled())
        #expect(settled.connection == .unreachable)
        guard case .untrusted(let error)? = settled.trouble else {
            Issue.record("expected a trust problem, got \(String(describing: settled.trouble))")
            tab.bridge.close()
            await harness.shutdown()
            return
        }
        #expect(RemoteTerminalError(error, operation: .info, serverName: "loopback").kind == .serverIdentity)
        tab.bridge.close()
        await harness.shutdown()
    }

    /// URLSession reports a 1013 close as 1005 with the code in its payload;
    /// the gateway still ends the stream as a server restart.
    @Test func serverRestartAfterReplayEndsAsReconnectNowOverMutualTLS() async throws {
        let harness = try await EndToEndHarness()
        harness.provider.add("t1", creator: harness.creator, replay: Data("x".utf8), outputOffset: 1)
        let (handle, events) = openStream(harness, id: "t1")
        #expect(await frames(events, through: .replayEnd).last == .replayEnd)
        let dropped = harness.server.liveStreams.drop(harness.gateway.pin, .init(code: BelfryCloseCode.tryAgainLater, reason: BelfryCloseReason.serverRestarting), kinds: [.terminal])
        #expect(dropped == 1)
        guard case (.failed(let error), nil)? = await ended(events) else {
            Issue.record("expected a failure")
            handle.close()
            await harness.shutdown()
            return
        }
        #expect(error.isServerRestarting)
        #expect(RemoteStopReason.classify(.failed(error)) == .reconnectNow)
        handle.close()
        await harness.shutdown()
    }

    @Test func sinceReplaysFromItsPositionOverMutualTLS() async throws {
        let harness = try await EndToEndHarness(tracksOutputOffsets: true)
        guard case .success(.info(let info)) = await harness.call(.info(harness.target)) else {
            Issue.record("expected info")
            await harness.shutdown()
            return
        }
        #expect(info.capabilities?.contains(ServerCapability.streamReplayTruncation) == true)
        let grid = TerminalGrid(columns: 80, rows: 24)
        harness.provider.add("t1", creator: harness.creator, replay: Data("abcdef".utf8), outputOffset: 100, grid: grid)
        let (first, firstEvents) = openStream(harness, id: "t1", since: 96)
        #expect(await frames(firstEvents, through: .replayEnd) == [
            .replayPosition(ReplayPosition(start: 94, end: 100, truncated: false, droppedBytes: 0)),
            .geometry(grid), .replay(Data("abcdef".utf8)), .replayEnd,
        ])
        let (second, secondEvents) = openStream(harness, id: "t1", since: 90)
        #expect(await secondEvents.next() == .frame(.replayPosition(ReplayPosition(start: 94, end: 100, truncated: true, droppedBytes: 4))))
        first.close()
        second.close()
        await harness.shutdown()
    }

    @Test func resumeReplaysOnlyWhatFollowsSinceOverMutualTLS() async throws {
        let harness = try await EndToEndHarness(tracksOutputOffsets: true)
        guard case .success(.info) = await harness.call(.info(harness.target)) else {
            Issue.record("expected info")
            await harness.shutdown()
            return
        }
        let grid = TerminalGrid(columns: 80, rows: 24)
        harness.provider.add("t1", creator: harness.creator, replay: Data("abcdef".utf8), outputOffset: 100, grid: grid)
        let (tail, tailEvents) = openStream(harness, id: "t1", since: 96, resume: true)
        #expect(await frames(tailEvents, through: .replayEnd) == [
            .replayPosition(ReplayPosition(start: 96, end: 100, truncated: false, droppedBytes: 0)),
            .geometry(grid), .replay(Data("cdef".utf8)), .replayEnd,
        ])
        let (nothing, nothingEvents) = openStream(harness, id: "t1", since: 100, resume: true)
        #expect(await frames(nothingEvents, through: .replayEnd) == [
            .replayPosition(ReplayPosition(start: 100, end: 100, truncated: false, droppedBytes: 0)), .geometry(grid), .replayEnd,
        ])
        let (gap, gapEvents) = openStream(harness, id: "t1", since: 90, resume: true)
        #expect(await gapEvents.next() == .frame(.replayPosition(ReplayPosition(start: 94, end: 100, truncated: true, droppedBytes: 4))))
        tail.close()
        nothing.close()
        gap.close()
        await harness.shutdown()
    }

    /// Without `stream.replayTruncation` the gateway leaves `since` out, so
    /// Belfry doesn't refuse it as `offsetsUnsupported`.
    @Test func sinceIgnoredWithoutReplayTruncation() async throws {
        let harness = try await EndToEndHarness()
        guard case .success(.info) = await harness.call(.info(harness.target)) else {
            Issue.record("expected info")
            await harness.shutdown()
            return
        }
        let grid = TerminalGrid(columns: 80, rows: 24)
        harness.provider.add("t1", creator: harness.creator, replay: Data("abc".utf8), outputOffset: 3, grid: grid)
        let (handle, events) = openStream(harness, id: "t1", since: 3)
        #expect(await frames(events, through: .replayEnd) == [.geometry(grid), .replay(Data("abc".utf8)), .replayEnd])
        handle.close()
        await harness.shutdown()
    }

    @Test func sincePastTheEndIsRefusedWithItsRefusalFrame() async throws {
        let harness = try await EndToEndHarness(tracksOutputOffsets: true)
        guard case .success(.info) = await harness.call(.info(harness.target)) else {
            Issue.record("expected info")
            await harness.shutdown()
            return
        }
        harness.provider.add("t1", creator: harness.creator, replay: Data("abc".utf8), outputOffset: 100)
        let (handle, events) = openStream(harness, id: "t1", since: 500)
        guard case .frame(.refusal(let refusal))? = await events.next() else {
            Issue.record("expected a refusal frame")
            handle.close()
            await harness.shutdown()
            return
        }
        #expect(refusal.reason == StreamRefusalReason.sincePastEnd)
        #expect(await ended(events)?.0 == .refused(refusal.message))
        #expect(harness.provider.attachments.buffered.isEmpty)
        handle.close()
        await harness.shutdown()
    }

    @Test func takeControlDemotesTheEarlierControllerOverMutualTLS() async throws {
        let harness = try await EndToEndHarness()
        harness.provider.add("t1", creator: harness.creator, replay: Data("x".utf8), outputOffset: 1)
        let (first, firstEvents) = openStream(harness, id: "t1")
        let firstAttachment = try #require(await harness.provider.attachments.next())
        #expect(await frames(firstEvents, through: .replayEnd).last == .replayEnd)
        let (second, secondEvents) = openStream(harness, id: "t1")
        let secondAttachment = try #require(await harness.provider.attachments.next())
        #expect(await firstEvents.next(where: { if case .frame(.role) = $0 { true } else { false } }) == .frame(.role(.observer)))
        first.send(.input(Data("a".utf8)))
        #expect(await firstEvents.next(where: { if case .frame(.error) = $0 { true } else { false } }) == .frame(.error("observers can't send input or resize")))
        #expect(await frames(secondEvents, through: .replayEnd).last == .replayEnd)
        second.send(.input(Data("b".utf8)))
        #expect(await secondAttachment.received.next() == .input(Data("b".utf8)))
        #expect(firstAttachment.received.buffered.isEmpty)
        #expect(!firstEvents.buffered.contains { if case .ended = $0 { true } else { false } })
        first.close()
        second.close()
        await harness.shutdown()
    }
}
