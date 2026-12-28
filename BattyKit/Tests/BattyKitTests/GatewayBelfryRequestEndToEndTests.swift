// GatewayBelfryRequestEndToEndTests.swift

import ArgumentParser
import BattyChannelCore
import BattyCLICore
@testable import BattyKit
import BattyXPCCore
import BelfryIdentity
import BelfryProtocol
import BelfryServer
import BelfryShell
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
        /// Runs real programs in PTYs, with `shellScript`.
        private(set) var shells: ShellProvider?

        /// t1 runs `shellScript` in a PTY, with this build's `batty` as `$1` and `folder` as `$2`,
        /// and the server starts what its programs ask for. `prepare` gets the folder before that.
        init(shellScript: String, prepare: (String) throws -> Void) async throws {
            folder = try Self.makeFolder()
            try prepare(folder)
            socket = folder + "/s"
            let shells = ShellProvider(configuration: .init(
                shell: "/bin/sh", loginShell: false,
                environment: ["SHELL": "/bin/sh", "HOME": folder, "PATH": "/usr/bin:/bin", "TERM": "xterm-256color",
                              "BELFRY_SOCKET": socket, "BELFRY_HOST": "cameron"],
                homeDirectory: folder))
            harness = try await EndToEndHarness(serving: shells)
            (local, stop) = try await Self.serve(shells, harness: harness, socket: socket)
            self.shells = shells
            let batty = Bundle(for: EndToEndHarness.self).bundleURL.deletingLastPathComponent().appendingPathComponent("batty").path
            _ = try await shells.createLocal(
                LocalCreateRequest(arguments: ["/bin/sh", "-c", shellScript, "sh", batty, folder], environment: [:], workingDirectory: folder,
                                   id: "t1", exportSecrets: [.status]),
                for: ClientIdentity(deviceName: "Batty", keyHash: harness.gateway.pin.hex, localClient: "batty"))
        }

        private static func makeFolder() throws -> String {
            var template = Array((NSTemporaryDirectory() + "btXXXXXX").utf8CString)
            return try #require(mkdtemp(&template).map { String(cString: $0) })
        }

        private static func serve(_ provider: any PTYProvider, harness: EndToEndHarness, socket: String) async throws
            -> (Task<Void, any Error>, AsyncStream<Void>.Continuation) {
            let server = BelfryLocalServer(
                configuration: .init(socketPath: socket, info: ServerInfo(name: "loopback", serverVersion: "test", keyHash: harness.serverIdentity.pin.hex)),
                provider: provider, api: harness.server)
            let (listening, listened) = AsyncStream<Void>.makeStream()
            let (stopped, stop) = AsyncStream<Void>.makeStream()
            let local = Task {
                defer { listened.finish() }
                try await server.run(onListening: { _ in listened.yield(()) }) { for await _ in stopped { return } }
            }
            let isListening = await awaitBoundedValue { () -> Bool in
                var iterator = listening.makeAsyncIterator()
                return await iterator.next() != nil
            }
            try #require(isListening == true)
            return (local, stop)
        }

        init(permissions: DevicePermissions = .standard, attachesIfUncontrolled: Bool = false, tracksOutputOffsets: Bool = false) async throws {
            harness = try await EndToEndHarness(permissions: permissions, tracksOutputOffsets: tracksOutputOffsets, attachesIfUncontrolled: attachesIfUncontrolled)
            folder = try Self.makeFolder()
            socket = folder + "/s"
            (local, stop) = try await Self.serve(harness.provider, harness: harness, socket: socket)
            harness.provider.add("t1", creator: harness.creator, replay: Data("x".utf8), outputOffset: 1,
                                 shell: getpid(), createdAt: Date(), secrets: secrets)
        }

        func shutdown() async {
            for terminal in await shells?.terminals() ?? [] where terminal.state == .running { try? await shells?.terminate(terminal.id, by: ClientIdentity(deviceName: "Batty", keyHash: harness.gateway.pin.hex)) }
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
            store.programChangePreparer = ProgramChangeFixture.renaming(store)
            store.wireProgramRequests(tab)
            stores.append(store)
            tab.remoteBridge?.handleResize(RemoteTerminalBridgeTests.grid)
            let remote = try #require(tab.remote)
            try #require(await Self.becomes { remote.connection == .live(.controller) })
            return (tab, session, store)
        }

        /// A Tab from before a relaunch, which listens and is never shown.
        func restoredTab() throws -> (TabRuntime, SessionRuntime, AppStateStore) {
            let controls = RemoteControlRegistry()
            let tab = fixture.restoredTab(RemoteServerRef(pin: harness.target.pin, name: "loopback"), channel: harness.client, controls: controls)
            let session = fixture.session([fixture.localTab(), tab])
            let store = fixture.store([fixture.session([fixture.localTab()], title: "Other"), session])
            store.programChangePreparer = ProgramChangeFixture.renaming(store)
            store.wireProgramRequests(tab)
            stores.append(store)
            controls.listens.open(pins: [harness.target.pin])
            return (tab, session, store)
        }

        /// The same in a store that can open Tabs on the server. The asking Tab isn't the last.
        func showingTab() async throws -> (TabRuntime, SessionRuntime, AppStateStore) {
            let tab = fixture.requestingTab(RemoteServerRef(pin: harness.target.pin, name: "loopback"), channel: harness.client)
            let session = fixture.session([fixture.localTab(), tab, fixture.localTab()])
            let other = fixture.session([fixture.localTab()], title: "Other")
            let defaults = fixture.testDefaults.defaults
            defaults.set(true, forKey: SettingsPreference.remoteTerminalsEnabledKey)
            defaults.set(false, forKey: SettingsPreference.systemNotificationsKey)
            let store = AppStateStore(
                sessions: [other, session], preferences: defaults,
                projectsFileURL: URL(fileURLWithPath: fixture.testDefaults.suiteName + "-projects/projects.json"),
                featureFlags: FeatureFlags(sharedProjectImages: false, remoteTerminals: true))
            store.isBattyActiveProvider = { false }
            store.nameSuggester = nil
            store.remoteCalls = harness.client
            store.remoteServerDirectory = RemoteServerDirectory(
                calls: FakeGatewayCalls(), awaitConnected: { .disabled }, gateOn: { true }, localHostName: "x", defaults: defaults)
            store.remoteTabSpecFactory = { [harness, fixture] server, request in
                RemoteTabSpec(server: server, request: request, channel: harness.client, clock: fixture.clock)
            }
            store.windows[0].selectedSessionID = other.id
            store.wireProgramRequests(tab)
            stores.append(store)
            tab.remoteBridge?.handleResize(RemoteTerminalBridgeTests.grid)
            let remote = try #require(tab.remote)
            try #require(await Self.becomes { remote.connection == .live(.controller) })
            return (tab, session, store)
        }

        /// What `belfry create [--as-parent] -- claude` sends, from a process of the terminal whose
        /// secret this is.
        func create(asParent: Bool = true, labels: [String: String] = [:], secret: String? = nil) async throws -> TerminalInfo {
            let body = try BelfryJSON.encoder().encode(LocalCreateRequest(
                arguments: ["claude"], workingDirectory: folder, displayName: "claude", labels: labels, asParent: asParent ? true : nil))
            let head = [
                "POST \(BelfryLocalPaths.terminals) HTTP/1.1", "Host: localhost", "\(BelfryHeaders.client): belfry",
                "\(BelfryHeaders.secret): \(secret ?? secrets.status.value)", "Content-Type: application/json", "Content-Length: \(body.count)", "Connection: close",
            ].joined(separator: "\r\n")
            let request = Data("\(head)\r\n\r\n".utf8) + body
            let replies = AsyncMailbox<BelfryHTTPReply?>()
            let socket = socket
            Thread.detachNewThread { replies.put(Self.reply(to: request, at: socket)) }
            let reply = try #require(await replies.next() ?? nil)
            try #require(reply.status == 201, "\(String(decoding: reply.body, as: UTF8.self))")
            return try BelfryJSON.decoder().decode(CreatedTerminal.self, from: reply.body).terminal
        }

        private nonisolated static func reply(to request: Data, at socket: String) -> BelfryHTTPReply? {
            guard case .success(let connection) = BelfrySocketConnection.open(path: socket) else { return nil }
            defer { connection.close() }
            let deadline = ContinuousClock.now + .seconds(TestBounds.hangGuard)
            guard connection.send(request, until: deadline) == request.count else { return nil }
            var received = Data()
            while true {
                var ended = false
                switch connection.receive(until: deadline) {
                case .bytes(let bytes): received.append(bytes)
                case .end: ended = true
                case .timedOut, .failed: return nil
                }
                if case .complete(let reply) = BelfryHTTPReply.read(received, ended: ended) { return reply }
                if ended { return nil }
            }
        }

        /// The same for a Session that can be saved as a Project, in a real Projects file.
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
                outcomes.put(transport.send(body, for: BelfryTerminalContext(terminalID: "t1", host: "loopback"), limit: .seconds(120), total: .seconds(135)))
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

    /// `pane split --command` and `pane wait` in a real terminal: the `batty` program, a real Belfry
    /// server, the gateway and Batty. Nobody answers anything.
    @Test func aSplitOpensAPaneAndItsCommandEndsWithItsOwnStatus() async throws {
        let command = #"printf '%s|' "a  b" '$HOME' "$PWD" "$-" >"$HOME/out"; stty size >>"$HOME/out"; env >"$HOME/env"; ps -o command= -p $$ >"$HOME/ps"; exit 7"#
        let world = try await World(shellScript: #"""
            read go <"$2/go"
            AGENT=1 "$1" pane split -v --command "$(cat "$2/command")" >"$2/id" 2>"$2/errors"
            echo "split $?" >"$2/codes"
            "$1" pane wait --pane "$(cat "$2/id")" 2>>"$2/errors"
            echo "wait $?" >>"$2/codes"
            "$1" pane state --pane "$(cat "$2/id")" >>"$2/codes" 2>>"$2/errors"
            echo done >"$2/done"
            read go <"$2/go"
            "$1" pane close --pane "$(cat "$2/id")" >"$2/closed" 2>&1
            echo "close $?" >>"$2/closed"
            echo done >"$2/done"
            read end
            """#, prepare: { folder in
                try command.write(toFile: folder + "/command", atomically: true, encoding: .utf8)
                ChildProcessReadiness.makeFIFO(at: folder + "/go")
                ChildProcessReadiness.makeFIFO(at: folder + "/done")
            })
        let file = { world.folder + "/" + $0 }
        let (tab, session, _) = try await world.showingTab()
        let offers = try #require(tab.remote).requestOffers
        let donePath = file("done")
        let done = Task { await ChildProcessReadiness.waitForFIFOReady(at: donePath) }

        func read(_ name: String) -> String { (try? String(contentsOfFile: file(name), encoding: .utf8)) ?? "" }
        let handle = try FileHandle(forUpdating: URL(fileURLWithPath: file("go")))
        try handle.write(contentsOf: Data("go\n".utf8))
        #expect(await World.becomes { session.tree.allPanes.count == 2 }, "\(read("codes"))\(read("errors"))")
        #expect(offers.offer == nil)
        let opened = try #require(session.tree.allPanes.flatMap(\.tabs).first { $0.remote != nil && $0.id != tab.id })
        opened.remoteBridge?.handleResize(TerminalGrid(columns: 101, rows: 33))
        #expect(await done.value)

        let id = read("id").trimmingCharacters(in: .newlines)
        #expect(id == opened.remote?.terminalID)
        #expect(read("codes") == "split 0\nwait 9\nexited 7\n")
        #expect(read("errors") == "batty: command exited 7\n")
        let out = read("out").split(separator: "|").map(String.init)
        #expect(out.count == 5 && Array(out.prefix(2)) == ["a  b", "$HOME"] && out[2].hasSuffix(world.folder) && out.last == "33 101\n", "\(out)")
        // The gate left nothing in the command's process, and the caller's variables stayed out.
        #expect(read("ps").hasPrefix("/bin/sh -l -i -c printf"), "\(read("ps"))")
        let names = Set(read("env").split(separator: "\n").compactMap { $0.split(separator: "=").first.map(String.init) })
        #expect(!names.contains("AGENT"))
        #expect(names.isSuperset(of: ["BELFRY_TERMINAL_ID", "BELFRY_STATUS_SECRET", "SHELL"]), "\(names)")
        #expect(names.filter { $0.uppercased().contains("BATTY") } == [])

        // The Pane of the ended command is still there, until the program closes it.
        #expect(session.tree.allPanes.count == 2)
        let closed = Task { await ChildProcessReadiness.waitForFIFOReady(at: donePath) }
        try handle.write(contentsOf: Data("go\n".utf8))
        #expect(await closed.value)
        try handle.close()
        #expect(read("closed") == "close 0\n")
        #expect(session.tree.allPanes.flatMap(\.tabs).allSatisfy { $0.id != opened.id } && session.tree.allPanes.count == 1)
        #expect(offers.offer == nil && tab.remote?.connection == .live(.controller))
        opened.remoteBridge?.close()
        tab.remoteBridge?.close()
        await world.shutdown()
    }

    /// `pane split --wait --notify`, the same way. The notification comes in the terminal's output.
    @Test func aSplitWaitsAndRingsWithItsStatus() async throws {
        let world = try await World(shellScript: #"""
            read go <"$2/go"
            "$1" pane split --command "test -d /nowhere || exit 3" --wait --notify >"$2/id" 2>"$2/errors"
            echo "split $?" >"$2/codes"
            "$1" pane output --pane "$(cat "$2/id")" >"$2/output" 2>>"$2/errors"
            echo "output $?" >>"$2/codes"
            echo done >"$2/done"
            read end
            """#, prepare: { folder in
                ChildProcessReadiness.makeFIFO(at: folder + "/go")
                ChildProcessReadiness.makeFIFO(at: folder + "/done")
            })
        let file = { world.folder + "/" + $0 }
        let (tab, session, store) = try await world.showingTab()
        let offers = try #require(tab.remote).requestOffers
        let donePath = file("done")
        let done = Task { await ChildProcessReadiness.waitForFIFOReady(at: donePath) }
        func read(_ name: String) -> String { (try? String(contentsOfFile: file(name), encoding: .utf8)) ?? "" }
        let handle = try FileHandle(forUpdating: URL(fileURLWithPath: file("go")))
        try handle.write(contentsOf: Data("go\n".utf8))
        #expect(await World.becomes { session.tree.allPanes.count == 2 }, "\(read("codes"))\(read("errors"))")
        let opened = try #require(session.tree.allPanes.flatMap(\.tabs).first { $0.remote != nil && $0.id != tab.id })
        opened.remoteBridge?.handleResize(TerminalGrid(columns: 101, rows: 33))
        #expect(await World.becomes { !store.bellFeed.entries.isEmpty })
        #expect(await done.value)
        try handle.close()

        #expect(read("codes") == "split 9\noutput 0\n")
        // The login shell adds "logout".
        #expect(read("output").hasSuffix("test exited 3\n"), "\(read("output"))")
        #expect(read("errors") == "batty: command exited 3\n")
        #expect(read("id") == "\(try #require(opened.remote?.terminalID))\n")
        #expect(store.bellFeed.entries.map(\.message) == ["test exited 3"])
        #expect(store.bellFeed.entries.first?.tabID == opened.id)
        #expect(offers.offer == nil && session.tree.allPanes.count == 2)
        opened.remoteBridge?.close()
        tab.remoteBridge?.close()
        await world.shutdown()
    }

    /// `tab new --background`: the command runs in a Tab that nobody looked at. Its size comes from the
    /// test here; `ProgramTabTests/aBackgroundTabThatNobodySeesConnects` has the real one.
    @Test func aBackgroundTabRunsItsCommand() async throws {
        let world = try await World(shellScript: #"""
            read go <"$2/go"
            id=$("$1" tab new --background --command "test -d /nowhere || exit 7" 2>"$2/errors")
            echo "tab $?" >"$2/codes"
            echo "$id" >"$2/id"
            "$1" pane wait --tab "$id" 2>>"$2/errors"
            echo "wait $?" >>"$2/codes"
            echo done >"$2/done"
            read end
            """#, prepare: { folder in
                ChildProcessReadiness.makeFIFO(at: folder + "/go")
                ChildProcessReadiness.makeFIFO(at: folder + "/done")
            })
        let file = { world.folder + "/" + $0 }
        let (tab, session, _) = try await world.showingTab()
        let offers = try #require(tab.remote).requestOffers
        let donePath = file("done")
        let done = Task { await ChildProcessReadiness.waitForFIFOReady(at: donePath) }
        func read(_ name: String) -> String { (try? String(contentsOfFile: file(name), encoding: .utf8)) ?? "" }
        let pane = try #require(session.tree.allPanes.first)
        let active = pane.activeTabID, count = pane.tabs.count
        let handle = try FileHandle(forUpdating: URL(fileURLWithPath: file("go")))
        try handle.write(contentsOf: Data("go\n".utf8))
        #expect(await World.becomes { pane.tabs.count == count + 1 }, "\(read("codes"))\(read("errors"))")
        let opened = try #require(pane.tabs.last)
        #expect(opened.id != tab.id && opened.remote != nil)
        opened.remoteBridge?.handleResize(TerminalGrid(columns: 101, rows: 33))
        #expect(await done.value)
        try handle.close()

        #expect(read("codes") == "tab 0\nwait 9\n")
        #expect(read("errors") == "batty: command exited 7\n")
        #expect(read("id") == "\(try #require(opened.remote?.terminalID))\n")
        #expect(pane.activeTabID == active)
        #expect(offers.offer == nil && session.tree.allPanes.count == 1 && pane.tabs.count == count + 1)
        opened.remoteBridge?.close()
        tab.remoteBridge?.close()
        await world.shutdown()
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

    /// After a relaunch: no size, no showing, and the program gets its answer.
    @Test func aTabThatIsNotShownAnswersARequest() async throws {
        let world = try await World(attachesIfUncontrolled: true)
        // What the gateway knows of a server that this Mac asked before.
        guard case .success = await world.harness.call(.info(world.harness.target)) else { throw EndToEndHarness.SetupError.notConnected }
        let (tab, session, _) = try world.restoredTab()
        let remote = try #require(tab.remote)
        try #require(await World.becomes { remote.connection != .connecting })
        #expect(remote.connection == .live(.controller))
        let answer = try answer(await world.send(.id).next())
        #expect(answer.status == .ok)
        #expect(answer.result(as: ChannelIdentity.self)?.sessionID == session.id)
        tab.remoteBridge?.close()
        await world.shutdown()
    }

    /// The first showing after a relaunch, with a question open. Belfry withdraws it when another
    /// stream takes control, also one of the same Tab.
    @Test func showingATabKeepsItsRequest() async throws {
        let world = try await World(attachesIfUncontrolled: true, tracksOutputOffsets: true)
        guard case .success = await world.harness.call(.info(world.harness.target)) else { throw EndToEndHarness.SetupError.notConnected }
        let (tab, session, _) = try world.restoredTab()
        let remote = try #require(tab.remote)
        try #require(await World.becomes { remote.connection == .live(.controller) })
        let own = try #require(await world.harness.provider.attachments.next())
        let outcomes = try world.send(.projectCreate, ProgramChangeFixture.asking())
        let offer = try await world.offer(on: tab)
        tab.remoteBridge?.handleResize(RemoteTerminalBridgeTests.grid)
        #expect(await world.harness.provider.attachments.next()?.role == .observer)
        // Sent once the history is drawn.
        #expect(await own.received.next { $0 == .resize(RemoteTerminalBridgeTests.grid) } != nil)
        #expect(own.role == .controller)
        #expect(remote.requestOffers.offer?.id == offer.id)
        #expect(outcomes.buffered.isEmpty)
        remote.requestOffers.allow(offer.id)
        #expect(try answer(await outcomes.next()).status == .ok)
        #expect(session.title == "Help Desk")
        tab.remoteBridge?.close()
        await world.shutdown()
    }

    @Test func aQuestionIsAnsweredOnAllow() async throws {
        let world = try await World()
        let (tab, session, store) = try await world.tab()
        let outcomes = try world.send(.projectCreate, ProgramChangeFixture.asking())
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

    @Test func aRenameIsDoneAtOnce() async throws {
        let world = try await World()
        let (tab, session, store) = try await world.tab()
        let run = try #require(await world.command(["session", "rename", "Help Desk", "--json"]).next())
        #expect(run.exitCode == 0, "\(run.reports)")
        guard case .object(let fields) = try run.json else { throw CancellationError() }
        #expect(fields["changed"] == .bool(true) && fields["title"] == .string("Help Desk"), "\(run.output)")
        #expect(session.title == "Help Desk")
        #expect(tab.remote?.requestOffers.offer == nil && tab.remote?.requestOffers.isBusy == false)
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
        let outcomes = try world.send(.projectCreate, ProgramChangeFixture.asking(), connection: connection)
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
        let outcomes = try world.send(.projectCreate, ProgramChangeFixture.asking())
        _ = try await world.offer(on: tab)
        tab.remoteBridge?.close()
        #expect(await outcomes.next() == .pending)
        #expect(session.title == "Client work")
        await world.shutdown()
    }

    @Test func losingControlIsPendingForTheCaller() async throws {
        let world = try await World()
        let (tab, session, _) = try await world.tab()
        let outcomes = try world.send(.projectCreate, ProgramChangeFixture.asking())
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
    @Test func aCommandSavesTheSessionAsAProjectWithoutAClick() async throws {
        let world = try await World()
        let p = try await world.project()
        try await p.world.loadBuiltInPictures(into: p.store.backgroundImages.hosted, downloading: [])
        let runs = try world.command(Self.saveCommand)
        let run = try #require(await runs.next())
        #expect(run.exitCode == 0 && run.reports.isEmpty)
        let saved = try #require(p.projects.first)
        #expect(p.projects.count == 1)
        #expect(saved.name == "FamilyHelpDesk" && saved.isShared && saved.opensOn == .remote && saved.remote?.serverKeyHash == world.harness.target.pin)
        #expect(p.mine.projectID == saved.id && p.other.projectID == nil)
        #expect(try withoutAnswerer(run.json) == .object([
            "created": .bool(true), "changed": .bool(true), "storedOn": .string("this-mac"), "name": .string("FamilyHelpDesk"),
            "color": .string("amber"), "symbolName": .string("envelope.fill"), "shared": .bool(true),
            "background": .object(["set": .string("Deep Space"), "image": .string("Orbit at Sunrise"), "opacity": .int(60)]),
        ]))

        // The new Project is this Session's own, so the same program can now change it.
        let edited = try #require(try await world.command(["project", "edit", "familyhelpdesk", "--color", "teal", "--json"]).next())
        #expect(edited.exitCode == 0 && p.projects.first?.color == .teal)
        #expect(try withoutAnswerer(edited.json) == .object([
            "created": .bool(false), "changed": .bool(true), "storedOn": .string("this-mac"), "color": .string("teal"),
        ]))

        // The name is taken now.
        let again = try #require(try await world.command(["project", "create", "--from-session", "--name", "FamilyHelpDesk"]).next())
        #expect(again.exitCode == 4 && p.projects.count == 1)
        #expect(again.reports.contains { $0.contains("a Project with that name exists; nothing was saved") })
        #expect(try p.shownCount == 0 && !#require(p.tab.remote).requestOffers.isBusy)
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

    // MARK: - Showing another terminal

    private func row(_ offer: RemoteRequestOffer, _ label: String) -> String? { offer.question.rows.first { $0.label == label }?.after }

    private func remoteTabs(_ session: SessionRuntime) -> [TabRuntime] { session.tree.allPanes.flatMap(\.tabs).filter { $0.remote != nil } }

    /// A command that ended without a question, and why.
    private func expectRefused(_ run: World.Run?, _ why: String, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let run = try #require(run, sourceLocation: sourceLocation)
        #expect(run.exitCode == 4, sourceLocation: sourceLocation)
        #expect(run.output.isEmpty, sourceLocation: sourceLocation)
        #expect(run.reports == ["batty: Batty on \(ServerShortName.thisMacName()) couldn't do it: \(why)"], sourceLocation: sourceLocation)
    }

    /// The whole of it, with no more than the usual permission: an agent's terminal makes another,
    /// asks, the user allows and types there.
    @Test func aTerminalMadeAsItsParentIsShownAndTypedIn() async throws {
        let world = try await World(permissions: .controlOwn, attachesIfUncontrolled: true)
        let (tab, session, store) = try await world.showingTab()
        let child = try await world.create()
        #expect(child.creator == world.harness.creator && child.client == "belfry" && child.parent == "t1")

        let runs = try world.command(["terminal", "show", child.id, "--reason", "asks before it deletes a folder"])
        let offer = try await world.offer(on: tab)
        #expect(offer.question.kind == .show(terminalIDs: [child.id]))
        #expect(row(offer, "Says it runs") == "claude")
        #expect(row(offer, "Started")?.hasSuffix(", from this terminal") == true)
        #expect(row(offer, "You can") == "Type in it")
        #expect(row(offer, "The program says") == "asks before it deletes a folder")
        #expect(remoteTabs(session).map(\.id) == [tab.id] && runs.buffered.isEmpty)

        let pane = session.tree.allPanes[0]
        let active = pane.activeTabID
        tab.remote?.requestOffers.allow(offer.id)
        let run = try #require(await runs.next())
        #expect(run.exitCode == 0)
        try #require(remoteTabs(session).count == 2)
        let new = remoteTabs(session)[1]
        #expect(run.output == [new.id.uuidString])
        #expect(pane.tabs.firstIndex { $0.id == new.id } == 2)
        #expect(pane.activeTabID == active && store.windows[0].selectedSession?.title == "Other")

        new.remoteBridge?.start()
        new.remoteBridge?.handleResize(RemoteTerminalBridgeTests.grid)
        let shown = try #require(new.remote)
        try #require(await World.becomes { shown.connection == .live(.controller) })
        let attachment = try #require(await world.harness.provider.attachments.next { $0.terminalID == child.id })
        new.remoteBridge?.handleWrite(Data("yes\r".utf8))
        let typed = await attachment.received.next { if case .sequencedInput = $0 { true } else { false } }
        guard case .sequencedInput(_, let bytes)? = typed else { Issue.record("nothing was typed"); return }
        #expect(bytes == Data("yes\r".utf8))

        // Asked again, it is there already, and nobody is asked.
        let again = try #require(try await world.command(["terminal", "show", child.id, "--json"]).next())
        #expect(again.exitCode == 0)
        #expect(try JSONDecoder().decode(ChannelTerminalsShown.self, from: Data(again.output.joined(separator: "\n").utf8))
            == ChannelTerminalsShown(terminals: [.init(terminalID: child.id, tabID: new.id, paneID: pane.id, role: "controller", isNew: false)]))
        #expect(tab.remote?.requestOffers.offer == nil)
        new.remoteBridge?.close()
        tab.remoteBridge?.close()
        await world.shutdown()
    }

    @Test func dontAllowOpensNothing() async throws {
        let world = try await World(attachesIfUncontrolled: true)
        let (tab, session, _) = try await world.showingTab()
        let child = try await world.create()
        let runs = try world.command(["terminal", "show", child.id, "--json"])
        tab.remote?.requestOffers.decline(try await world.offer(on: tab).id)
        try expectDeclined(await runs.next())
        // And at once the second time.
        try expectDeclined(try await world.command(["terminal", "show", child.id, "--json"]).next())
        #expect(tab.remote?.requestOffers.offer == nil)
        #expect(remoteTabs(session).map(\.id) == [tab.id])
        tab.remoteBridge?.close()
        await world.shutdown()
    }

    /// Before the question, and between the question and Allow.
    @Test(arguments: [false, true])
    func aTerminalThatEndedIsNotShown(isAsked: Bool) async throws {
        let world = try await World(attachesIfUncontrolled: true)
        let (tab, session, _) = try await world.showingTab()
        let child = try await world.create()
        let me = ClientIdentity(deviceName: "Batty", keyHash: world.harness.gateway.pin.hex)
        if !isAsked { try await world.harness.provider.terminate(child.id, by: me) }
        let runs = try world.command(["terminal", "show", child.id])
        if isAsked {
            let offer = try await world.offer(on: tab)
            try await world.harness.provider.terminate(child.id, by: me)
            tab.remote?.requestOffers.allow(offer.id)
        }
        try expectRefused(await runs.next(), "that terminal has ended.")
        #expect(tab.remote?.requestOffers.offer == nil)
        #expect(tab.remote?.notice == (isAsked ? "The terminal couldn't be opened: it has ended." : nil))
        #expect(remoteTabs(session).map(\.id) == [tab.id])
        tab.remoteBridge?.close()
        await world.shutdown()
    }

    /// Made in a terminal of another device: only to watch, or not even known.
    @Test(arguments: [DevicePermissions.standard, .controlOwn])
    func aTerminalFromAnotherDevicesIsOnlyWatched(permissions: DevicePermissions) async throws {
        let world = try await World(permissions: permissions, attachesIfUncontrolled: true)
        let (tab, session, _) = try await world.showingTab()
        let theirs = ProcessSecrets.generate()
        world.harness.provider.add("t9", creator: .device(name: "MacBook", keyHash: String(repeating: "e", count: 64)), replay: Data("x".utf8), outputOffset: 1,
                                   shell: getpid(), createdAt: Date(), secrets: theirs)
        let child = try await world.create(secret: theirs.status.value)
        #expect(child.parent == "t9" && child.creator != world.harness.creator)
        let runs = try world.command(["terminal", "show", child.id])
        guard permissions.contains(.observeOthers) else {
            try expectRefused(await runs.next(), "\(ChannelTerminalShow.notListedMessage). \(RemoteChannelTerminal.notListedHint)")
            #expect(tab.remote?.requestOffers.offer == nil)
            tab.remoteBridge?.close()
            await world.shutdown()
            return
        }
        let offer = try await world.offer(on: tab)
        #expect(row(offer, "Started")?.hasSuffix(", from another terminal") == true)
        #expect(row(offer, "You can") == "Only watch it: it wasn't started from this Mac")
        tab.remote?.requestOffers.allow(offer.id)
        #expect(await runs.next()?.reports.last?.hasSuffix("it was opened only to watch") == true)
        let new = try #require(remoteTabs(session).last { $0.id != tab.id })
        new.remoteBridge?.start()
        new.remoteBridge?.handleResize(RemoteTerminalBridgeTests.grid)
        let attachment = try #require(await world.harness.provider.attachments.next { $0.terminalID == child.id })
        #expect(attachment.role == .observer)
        new.remoteBridge?.close()
        tab.remoteBridge?.close()
        await world.shutdown()
    }

    /// Without `--as-parent` it is the server's own.
    @Test func aLocalTerminalIsNotSeen() async throws {
        let world = try await World(attachesIfUncontrolled: true)
        let (tab, _, _) = try await world.showingTab()
        let local = try await world.create(asParent: false)
        #expect(local.creator == .local(client: "belfry") && local.parent == nil)
        try expectRefused(try await world.command(["terminal", "show", local.id]).next(),
                          "\(ChannelTerminalShow.notListedMessage). \(RemoteChannelTerminal.notListedHint)")
        tab.remoteBridge?.close()
        await world.shutdown()
    }

    /// A program gave its terminal the labels of a Project's slot. The slot makes its own terminal,
    /// where its startup command goes, and never touches the other one.
    @Test func copiedProjectLabelsGiveNoPlaceInTheProject() async throws {
        let world = try await World(attachesIfUncontrolled: true)
        let (tab, _, _) = try await world.showingTab()
        let slot = ProjectSlotRequest(projectID: UUID(), paneIndex: 0, tabIndex: 0, workingDirectory: world.folder)
        let child = try await world.create(labels: slot.labels)
        #expect(child.labels == slot.labels && child.creator == world.harness.creator)

        let snapshots = AsyncMailbox<RemoteTerminalSnapshot>()
        let bridge = RemoteTerminalBridge(
            tabID: UUID(), server: RemoteServerRef(pin: world.harness.target.pin, name: "loopback"), request: .projectSlot(slot), channel: world.harness.client,
            clock: world.fixture.clock) { snapshots.put($0) }
        bridge.setSink(RecordingRemoteSink())
        bridge.start()
        bridge.handleResize(RemoteTerminalBridgeTests.grid)
        let live = try #require(await snapshots.next { $0.connection == .live(.controller) })
        #expect(live.terminalID != child.id)
        #expect(live.slotResolution == .created)
        #expect(live.observedSlot == nil)
        let listed = await world.harness.provider.terminals()
        #expect(listed.count == 3 && listed.last.map { RemoteTerminalBridgeTests.withoutCreateID($0.labels) } == slot.labels && listed.last?.parent == nil)
        #expect(!world.harness.provider.attachments.buffered.contains { $0.terminalID == child.id })
        bridge.close()
        tab.remoteBridge?.close()
        await world.shutdown()
    }
}
