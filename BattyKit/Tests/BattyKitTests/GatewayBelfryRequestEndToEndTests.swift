// GatewayBelfryRequestEndToEndTests.swift

import ArgumentParser
import BattyChannelCore
import BattyCLICore
@testable import BattyKit
import BattyXPCCore
import BelfryProtocol
import BelfryServer
import Darwin
import Foundation
import GatewayProtocol
import Observation
import Testing
@testable import batty

/// `batty`'s own transport, a real `BelfryLocalServer` and `BelfryServer`, the gateway and a Tab:
/// a request goes the whole way and back. This process stands in for the terminal's shell, so that
/// Belfry takes it as part of the terminal.
@MainActor
struct GatewayBelfryRequestEndToEndTests {
    @MainActor
    private final class World {
        let harness: EndToEndHarness
        let fixture = ProgramChangeFixture()
        let secrets = ProcessSecrets.generate()
        let folder: String
        let socket: String
        private let stop: AsyncStream<Void>.Continuation
        private let local: Task<Void, any Error>
        /// The Tab holds its store weakly, as in the app.
        private var stores: [AppStateStore] = []

        init() async throws {
            harness = try await EndToEndHarness()
            var template = Array("/tmp/btXXXXXX".utf8CString)
            folder = try #require(mkdtemp(&template).map { String(cString: $0) })
            socket = folder + "/s"
            let server = BelfryLocalServer(
                configuration: .init(socketPath: socket, info: ServerInfo(name: "loopback", serverVersion: "test", keyHash: harness.serverIdentity.pin.hex)),
                provider: harness.provider, api: harness.server)
            let (listening, listened) = AsyncStream<Void>.makeStream()
            let (stopped, stop) = AsyncStream<Void>.makeStream()
            self.stop = stop
            local = Task {
                defer { listened.finish() }
                try await server.run(onListening: { _ in listened.yield(()) }) { for await _ in stopped { return } }
            }
            let isListening = await awaitBoundedValue { () -> Bool in
                var iterator = listening.makeAsyncIterator()
                return await iterator.next() != nil
            }
            try #require(isListening == true)
            harness.provider.add("t1", creator: harness.creator, replay: Data("x".utf8), outputOffset: 1,
                                 shell: getpid(), createdAt: Date(), secrets: secrets)
        }

        func shutdown() async {
            stop.yield(())
            let local = local
            if !(await awaitBounded { _ = try? await local.value }) { Issue.record("the local server did not stop") }
            await harness.shutdown()
            try? FileManager.default.removeItem(atPath: folder)
        }

        /// A live Tab on the terminal, in a store whose selected Session is another.
        func tab(accepts: Bool = true) async throws -> (TabRuntime, SessionRuntime, AppStateStore) {
            let server = RemoteServerRef(pin: harness.target.pin, name: "loopback")
            let tab = fixture.requestingTab(server, channel: harness.client, accepts: accepts)
            let session = fixture.session([fixture.localTab(), tab])
            let other = fixture.session([fixture.localTab()], title: "Other")
            let store = fixture.store([other, session])
            store.windows[0].selectedSessionID = other.id
            store.wireProgramRequests(tab)
            stores.append(store)
            tab.remoteBridge?.handleResize(RemoteTerminalBridgeTests.grid)
            let remote = try #require(tab.remote)
            try #require(await Self.becomes { remote.connection == .live(.controller) })
            return (tab, session, store)
        }

        /// The same for a Session that can be saved as a Project, with the Project Editor's model.
        func project() async throws -> ProgramProjectFixture {
            let fixture = try ProgramProjectFixture(live: (RemoteServerRef(pin: harness.target.pin, name: "cameron"), harness.client))
            fixture.tab.remoteBridge?.handleResize(RemoteTerminalBridgeTests.grid)
            let remote = try #require(fixture.tab.remote)
            try #require(await Self.becomes { remote.connection == .live(.controller) })
            return fixture
        }

        /// What a command printed, and how it ended.
        struct Run: Sendable {
            var output: [String] = []
            var reports: [String] = []
            var exitCode: Int32 = 0

            var json: ChannelJSON {
                get throws { try JSONDecoder().decode(ChannelJSON.self, from: Data(output.joined(separator: "\n").utf8)) }
            }
        }

        /// `batty <arguments>` in the terminal: its environment, the live channel, the router and the
        /// client, as `BattyCLI.dispatch` puts them together. Off the main actor, since the transport
        /// blocks and Batty answers on the main actor.
        func command(_ arguments: [String]) throws -> AsyncMailbox<Run> {
            let environment = [
                "BELFRY_TERMINAL_ID": "t1", "BELFRY_HOST": "cameron", "BELFRY_SOCKET": socket, "BELFRY_STATUS_SECRET": secrets.status.value,
            ]
            let transport = try #require(RemoteChannel.live(environment: environment))
            let route = try RemoteTerminalRouter.route(BattyCLI.parseAsRoot(arguments), environment: environment, channel: transport, report: { Issue.record("\($0)") })
            guard case let .send(sendable, context, without) = route else {
                Issue.record("not sent")
                throw CancellationError()
            }
            nonisolated(unsafe) let command = sendable
            let runs = AsyncMailbox<Run>()
            Thread.detachNewThread {
                var run = Run()
                do {
                    try RemoteChannelClient.run(
                        command, without: without, context: context, transport: transport, wait: ChannelDispatch.quiet,
                        output: { run.output.append($0) }, report: { run.reports.append($0) })
                } catch {
                    run.exitCode = (error as? ExitCode)?.rawValue ?? -1
                }
                runs.put(run)
            }
            return runs
        }

        /// Waits for `condition` through the observation of what it reads.
        static func becomes(_ condition: @escaping @MainActor () -> Bool) async -> Bool {
            let changes = AsyncMailbox<Void>()
            while true {
                let holds = withObservationTracking(condition) { DispatchQueue.main.async { changes.put(()) } }
                if holds { return true }
                guard await changes.next() != nil else { return false }
            }
        }

        /// Sends as `batty` does, off the main actor, since the transport blocks.
        func send(_ verb: ChannelVerb, _ args: [String: ChannelJSON] = [:], secret: String? = nil, connection: ClosableConnection? = nil) throws -> AsyncMailbox<RemoteChannelOutcome> {
            let body = try ChannelRequest(verb: verb.rawValue, args: args).encoded()
            let secret = secret ?? secrets.status.value
            let socket = socket
            let transport = BelfryChannelTransport(secret: secret) {
                BelfrySocketConnection.open(path: socket).map { opened in
                    connection?.fill(opened)
                    return connection ?? opened
                }
            }
            let outcomes = AsyncMailbox<RemoteChannelOutcome>()
            Thread.detachNewThread {
                outcomes.put(transport.send(body, for: BelfryTerminalContext(terminalID: "t1", host: "loopback"), limit: .seconds(110), total: .seconds(120)))
            }
            return outcomes
        }

        func offer(on tab: TabRuntime) async throws -> RemoteRequestOffer {
            let offers = try #require(tab.remote).requestOffers
            try #require(await Self.becomes { offers.offer != nil })
            return try #require(offers.offer)
        }
    }

    /// A connection that ends unread when the test says so, as a killed `batty` ends its own.
    private nonisolated final class ClosableConnection: BelfryConnection, @unchecked Sendable {
        private let lock = NSLock()
        private var inner: (any BelfryConnection)?
        private let killed = DispatchSemaphore(value: 0)

        func fill(_ connection: any BelfryConnection) { lock.withLock { inner = connection } }
        func send(_ data: Data, until deadline: ContinuousClock.Instant) -> Int { lock.withLock { inner }?.send(data, until: deadline) ?? 0 }
        func receive(until deadline: ContinuousClock.Instant) -> BelfryReceived {
            guard killed.wait(timeout: .now() + TestBounds.hangGuard) == .success else { return .timedOut }
            close()
            return .end
        }
        func close() { lock.withLock { inner }?.close() }
        func die() { killed.signal() }
    }

    private func answer(_ outcome: RemoteChannelOutcome?) throws -> ChannelAnswer {
        guard case .answer(let data)? = outcome else {
            Issue.record("expected an answer, got \(String(describing: outcome))")
            throw CancellationError()
        }
        return try ChannelAnswer.decode(data)
    }

    @Test func idReturnsTheTabsIDs() async throws {
        let world = try await World()
        let (tab, session, _) = try await world.tab()
        for secret in [world.secrets.status.value, world.secrets.control.value] {
            let answer = try answer(await world.send(.id, secret: secret).next())
            #expect(answer.status == .ok)
            #expect(answer.result(as: ChannelIdentity.self)
                == ChannelIdentity(sessionID: session.id, paneID: session.tree.allPanes[0].id, tabID: tab.id, server: "loopback"))
        }
        tab.remoteBridge?.close()
        await world.shutdown()
    }

    @Test func aQuestionIsAnsweredOnAllow() async throws {
        let world = try await World()
        let (tab, session, store) = try await world.tab()
        let outcomes = try world.send(.sessionRename, ["name": .string("Help Desk")])
        let offer = try await world.offer(on: tab)
        #expect(offer.requester != nil)
        #expect(session.title == "Client work")
        tab.remote?.requestOffers.allow(offer.id)
        #expect(try answer(await outcomes.next()).status == .ok)
        #expect(session.title == "Help Desk")
        #expect(store.windows[0].selectedSession?.title == "Other")
        tab.remoteBridge?.close()
        await world.shutdown()
    }

    @Test func noControllerIsNoClient() async throws {
        let world = try await World()
        #expect(try await world.send(.id).next() == .noClient)
        await world.shutdown()
    }

    @Test func anObserverGetsNothing() async throws {
        let world = try await World()
        let events = AsyncMailbox<GatewayStreamEvent>()
        let handle = world.harness.client.openStream(target: world.harness.target, terminalID: "t1", role: .observer, accepts: [ChannelLimits.token]) { events.put($0) }
        #expect(await events.next(where: { $0 == .frame(.replayEnd) }) != nil)
        #expect(try await world.send(.id).next() == .noClient)
        #expect(!events.buffered.contains { if case .frame(.clientRequest) = $0 { true } else { false } })
        handle.close()
        await world.shutdown()
    }

    /// What every Batty before this channel is.
    @Test func aBattyWithoutTheTokenIsNamed() async throws {
        let world = try await World()
        // What the gateway knows of a paired server; without it no app name is sent either.
        guard case .success = await world.harness.call(.info(world.harness.target)) else { throw EndToEndHarness.SetupError.notConnected }
        let (tab, _, _) = try await world.tab(accepts: false)
        #expect(try await world.send(.id).next() == .clientLacksChannel(app: RemoteTerminalBridge.appName))
        tab.remoteBridge?.close()
        await world.shutdown()
    }

    @Test func closingTheCallerWithdrawsTheQuestion() async throws {
        let world = try await World()
        let (tab, session, _) = try await world.tab()
        let connection = ClosableConnection()
        let outcomes = try world.send(.sessionRename, ["name": .string("Help Desk")], connection: connection)
        _ = try await world.offer(on: tab)
        connection.die()
        let offers = try #require(tab.remote).requestOffers
        #expect(await World.becomes { offers.offer == nil })
        #expect(offers.pauseSeconds == 30)
        #expect(session.title == "Client work")
        #expect(await outcomes.next() == .unknown)
        tab.remoteBridge?.close()
        await world.shutdown()
    }

    @Test func aDroppedStreamAfterReceivedIsPending() async throws {
        let world = try await World()
        let (tab, session, _) = try await world.tab()
        let outcomes = try world.send(.sessionRename, ["name": .string("Help Desk")])
        _ = try await world.offer(on: tab)
        tab.remoteBridge?.close()
        #expect(await outcomes.next() == .pending)
        #expect(session.title == "Client work")
        await world.shutdown()
    }

    @Test func losingControlIsPendingForTheCaller() async throws {
        let world = try await World()
        let (tab, session, _) = try await world.tab()
        let outcomes = try world.send(.sessionRename, ["name": .string("Help Desk")])
        _ = try await world.offer(on: tab)
        let handle = world.harness.client.openStream(target: world.harness.target, terminalID: "t1", role: .controller) { _ in }
        #expect(await outcomes.next() == .pending)
        let offers = try #require(tab.remote).requestOffers
        #expect(await World.becomes { offers.offer == nil })
        #expect(offers.pauseSeconds == nil)
        #expect(session.title == "Client work")
        handle.close()
        tab.remoteBridge?.close()
        await world.shutdown()
    }

    @Test func aWrongSecretIsRefused() async throws {
        let world = try await World()
        let (tab, _, _) = try await world.tab()
        #expect(try await world.send(.id, secret: "wrong").next() == .refused(.wrongSecret))
        tab.remoteBridge?.close()
        await world.shutdown()
    }

    // MARK: - Projects

    private static let saveCommand = [
        "project", "create", "--from-session", "--name", "FamilyHelpDesk", "--color", "amber", "--symbol-name", "envelope.fill",
        "--background-set", "Deep Space", "--background-image", "Orbit at Sunrise", "--opacity", "60", "--shared", "--json",
    ]

    /// The answer without who gave it, which must be there.
    private func withoutAnswerer(_ json: ChannelJSON) throws -> ChannelJSON {
        guard case .object(var fields) = json, case .object(let by)? = fields.removeValue(forKey: "answeredBy") else {
            Issue.record("no answeredBy in \(json)")
            throw CancellationError()
        }
        #expect(by["mac"] == .string(ServerShortName.thisMacName()) && by["app"] == .string(RemoteTerminalBridge.appName))
        return .object(fields)
    }

    private func expectDeclined(_ run: World.Run?) throws {
        let run = try #require(run)
        #expect(run.exitCode == 4)
        let text = "Declined in Batty on the Mac showing this terminal."
        #expect(run.reports == ["batty: \(text)"])
        #expect(try withoutAnswerer(run.json) == .object(["status": .string("declined"), "message": .string(text), "exitCode": .int(4)]))
    }

    /// The command as an agent typed it, from its arguments to what it prints.
    @Test func aCommandSavesTheSessionAsAProjectAfterReviewAndSave() async throws {
        let world = try await World()
        let p = try await world.project()
        try await p.world.loadBuiltInPictures(into: p.store.backgroundImages.hosted, downloading: [])
        let runs = try world.command(Self.saveCommand)
        let offers = try #require(p.tab.remote).requestOffers
        try #require(await World.becomes { offers.offer != nil })
        #expect(try p.question().rows.map(\.after) == ["FamilyHelpDesk", "Amber", "envelope.fill", "Shared", "Orbit at Sunrise (Deep Space)", "60%"])
        try await p.review()
        #expect(p.projects.isEmpty && runs.buffered.isEmpty)
        let saved = try #require(p.model.save())
        #expect(p.projects.map(\.id) == [saved.id])
        #expect(saved.name == "FamilyHelpDesk" && saved.isShared && saved.opensOn == .remote && saved.remote?.serverKeyHash == world.harness.target.pin)
        #expect(p.mine.projectID == saved.id && p.other.projectID == nil)

        let run = try #require(await runs.next())
        #expect(run.exitCode == 0 && run.reports.isEmpty)
        #expect(try withoutAnswerer(run.json) == .object([
            "created": .bool(true), "changed": .bool(true), "storedOn": .string("this-mac"), "name": .string("FamilyHelpDesk"),
            "color": .string("amber"), "symbolName": .string("envelope.fill"), "shared": .bool(true),
            "background": .object(["set": .string("Deep Space"), "image": .string("Orbit at Sunrise"), "opacity": .int(60)]),
        ]))

        // The new Project is this Session's own, so the same program can now change it.
        let edits = try world.command(["project", "edit", "familyhelpdesk", "--color", "teal", "--json"])
        try #require(await World.becomes { offers.offer != nil })
        #expect(try p.question().rows == [RemoteRequestQuestion.Row(label: "Color", before: "Amber", after: "Teal")])
        try await p.review()
        #expect(p.model.save()?.color == .teal)
        let edited = try #require(await edits.next())
        #expect(edited.exitCode == 0)
        #expect(try withoutAnswerer(edited.json) == .object([
            "created": .bool(false), "changed": .bool(true), "storedOn": .string("this-mac"), "color": .string("teal"),
        ]))
        p.tab.remoteBridge?.close()
        await world.shutdown()
    }

    @Test func dontAllowDeclinesTheCommand() async throws {
        let world = try await World()
        let p = try await world.project()
        let runs = try world.command(Self.saveCommand)
        let offers = try #require(p.tab.remote).requestOffers
        try #require(await World.becomes { offers.offer != nil })
        offers.decline(try #require(offers.offer).id)
        try expectDeclined(await runs.next())
        #expect(p.shownCount == 0 && p.projects.isEmpty && p.mine.projectID == nil)
        p.tab.remoteBridge?.close()
        await world.shutdown()
    }

    @Test func closingTheEditorDeclinesTheCommand() async throws {
        let world = try await World()
        let p = try await world.project()
        let runs = try world.command(Self.saveCommand)
        let offers = try #require(p.tab.remote).requestOffers
        try #require(await World.becomes { offers.offer != nil })
        try await p.review()
        #expect(runs.buffered.isEmpty)
        p.model.abandonReviews()
        try expectDeclined(await runs.next())
        #expect(!offers.isBusy && p.projects.isEmpty && p.mine.projectID == nil)
        p.tab.remoteBridge?.close()
        await world.shutdown()
    }

    /// A set's descriptions come the whole way, and only when the set is named.
    @Test func theBackgroundListHasDescriptionsForANamedSet() async throws {
        let world = try await World()
        let p = try await world.project()
        try await p.world.loadBuiltInPictures(into: p.store.backgroundImages.hosted, downloading: [], described: true)
        func list(_ more: String...) async throws -> ChannelBackgroundList {
            let run = try #require(try await world.command(["background", "list", "--json"] + more).next())
            #expect(run.exitCode == 0 && run.reports.isEmpty)
            return try JSONDecoder().decode(ChannelBackgroundList.self, from: Data(run.output.joined(separator: "\n").utf8))
        }
        #expect(try await list("--set", "deep space") == ChannelBackgroundList(
            images: [.init(set: "Deep Space", title: "Orbit at Sunrise", description: "About Orbit at Sunrise")], note: BackgroundListReply.authorsNote))
        #expect(try await list() == ChannelBackgroundList(
            images: [.init(set: "Abstract", title: "Blue Waves"), .init(set: "Abstract", title: "Red Waves"),
                     .init(set: "Sea", title: "Harbor"), .init(set: "Deep Space", title: "Orbit at Sunrise")], note: ChannelBackgroundList.nameASetNote))
        p.tab.remoteBridge?.close()
        await world.shutdown()
    }
}
