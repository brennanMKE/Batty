// HostSupervisorTests.swift

@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BattyHostCore
import Darwin
import Foundation
import HostProtocol
import Testing

/// The supervisor against fake PTYs (socket pairs the test writes to as the
/// shell), fake signals and a manual clock. Every await is on a frame or an
/// event the supervisor emits.
nonisolated struct HostSupervisorTests {
    private func isAttached(_ message: HostMessage) -> Bool {
        if case .attached = message { true } else { false }
    }

    private func sessions(_ client: TestFrameClient) async -> [HostSessionInfo]? {
        client.send(.listSessions)
        guard case .sessions(let list)? = await client.next(where: { if case .sessions = $0 { true } else { false } }) else { return nil }
        return list
    }

    @Test func createSpawnsWithSpecAndRepliesCreated() async throws {
        let harness = SupervisorHarness()
        let client = try #require(await harness.connectedClient())
        let id = UUID()
        let created = try #require(await harness.create(id, on: client))
        #expect(created.id == id)
        let spawned = try #require(harness.spawner.shell(0))
        #expect(spawned.spec == SupervisorHarness.spec())
        #expect(created.pid == spawned.pid)
        let list = try #require(await sessions(client))
        #expect(list.map(\.id) == [id])
        #expect(list.first?.state == .running)
        #expect(list.first?.attached == true)
    }

    @Test func createIsIdempotent() async throws {
        let harness = SupervisorHarness()
        let client = try #require(await harness.connectedClient())
        let id = UUID()
        let first = try #require(await harness.create(id, on: client))
        let second = try #require(await harness.create(id, on: client))
        #expect(first.pid == second.pid)
        #expect(harness.spawner.spawned.count == 1)
    }

    @Test func spawnFailureRepliesError() async throws {
        let harness = SupervisorHarness()
        harness.spawner.failWith = ENOENT
        let client = try #require(await harness.connectedClient())
        let id = UUID()
        client.send(.create(HostCreate(sessionID: id, spec: SupervisorHarness.spec())))
        guard case .error(let error)? = await client.next() else {
            Issue.record("expected an error")
            return
        }
        #expect(error.code == .spawnFailed)
        #expect(error.sessionID == id)
    }

    @Test func liveOutputReachesTheCreatingClient() async throws {
        let harness = SupervisorHarness()
        let client = try #require(await harness.connectedClient())
        let created = try #require(await harness.create(on: client))
        FakeShellReader.write(fd: try #require(harness.spawner.shell(0)).shellFD, "hello-host")
        let text = await client.output(of: created.id, containing: "hello-host")
        #expect(text != nil)
    }

    /// Phase 3: a full-screen program is told to redraw after a reattach.
    @Test func attachSendsSigwinchToTheForegroundGroupOnTheAlternateScreen() async throws {
        let harness = SupervisorHarness(foregroundGroup: { _ in 777 })
        let first = try #require(await harness.connectedClient())
        let created = try #require(await harness.create(on: first))
        let shell = try #require(harness.spawner.shell(0)).shellFD
        FakeShellReader.write(fd: shell, "prompt\n\u{1B}[?1049hTUI")
        #expect(await first.output(of: created.id, containing: "TUI") != nil)
        first.close()
        #expect(await harness.event { $0 == .clientClosed } != nil)

        let second = try #require(await harness.connectedClient())
        second.send(.attach(sessionID: created.id))
        guard case .snapshot(_, let bytes)? = await second.next() else {
            Issue.record("expected the snapshot")
            return
        }
        #expect(String(decoding: bytes, as: UTF8.self) == "prompt\n\u{1B}[?1049hTUI")
        #expect(await harness.event { $0 == .signalled(pgid: 777, signal: SIGWINCH) } != nil)
    }

    @Test func attachDuringAFullScreenProgramSendsTheHistoryToo() async throws {
        let harness = SupervisorHarness()
        let first = try #require(await harness.connectedClient())
        let created = try #require(await harness.create(on: first))
        let shell = try #require(harness.spawner.shell(0)).shellFD
        FakeShellReader.write(fd: shell, "$ make\nBUILD LOG\n$ vim\n")
        #expect(await first.output(of: created.id, containing: "vim") != nil)
        FakeShellReader.write(fd: shell, "\u{1B}[?1049hTUI")
        #expect(await first.output(of: created.id, containing: "TUI") != nil)
        first.close()
        #expect(await harness.event { $0 == .clientClosed } != nil)

        // The second attach, as after a lost connection, gets it once too.
        let second = try #require(await harness.connectedClient())
        for _ in 0 ..< 2 {
            second.send(.attach(sessionID: created.id))
            var bytes = Data()
            while case .snapshot(_, let chunk)? = await second.next(where: { if case .snapshot = $0 { true } else { isAttached($0) } }) { bytes.append(chunk) }
            #expect(String(decoding: bytes, as: UTF8.self) == "$ make\nBUILD LOG\n$ vim\n\u{1B}[?1049hTUI")
        }
    }

    /// A Tab that only listens attaches without a size, and once more when it is
    /// shown. What came in between was sent, and is in the second snapshot.
    @Test func attachingWithoutAResizeKeepsTheSizeAndAttachingAgainSendsEverything() async throws {
        let harness = SupervisorHarness()
        let first = try #require(await harness.connectedClient())
        let created = try #require(await harness.create(on: first))
        let shell = try #require(harness.spawner.shell(0)).shellFD
        FakeShellReader.write(fd: shell, "one")
        #expect(await first.output(of: created.id, containing: "one") != nil)
        first.close()
        #expect(await harness.event { $0 == .clientClosed } != nil)

        let second = try #require(await harness.connectedClient())
        for text in ["one", "onetwo"] {
            second.send(.attach(sessionID: created.id))
            #expect(await second.next() == .snapshot(sessionID: created.id, Data(text.utf8)))
            guard case .attached(let info)? = await second.next() else {
                Issue.record("expected attached")
                return
            }
            #expect(info.cols == 80 && info.rows == 24)
            guard text == "one" else { break }
            FakeShellReader.write(fd: shell, "two")
            #expect(await second.next() == .output(sessionID: created.id, Data("two".utf8)))
        }
        #expect(harness.sizes.buffered.isEmpty)
        second.close()
    }

    @Test func attachOnTheMainScreenSendsNoSigwinch() async throws {
        let harness = SupervisorHarness(foregroundGroup: { _ in 777 })
        let first = try #require(await harness.connectedClient())
        let created = try #require(await harness.create(on: first))
        let shell = try #require(harness.spawner.shell(0)).shellFD
        FakeShellReader.write(fd: shell, "plain")
        #expect(await first.output(of: created.id, containing: "plain") != nil)
        first.send(.attach(sessionID: created.id))
        guard case .attached? = await first.next(where: { if case .attached = $0 { true } else { false } }) else {
            Issue.record("expected attached")
            return
        }
        #expect(harness.signals.signals(to: 777).isEmpty)
    }

    @Test func attachSendsSnapshotThenAttachedThenLiveOutput() async throws {
        let harness = SupervisorHarness()
        let first = try #require(await harness.connectedClient())
        let created = try #require(await harness.create(on: first))
        let shell = try #require(harness.spawner.shell(0)).shellFD
        FakeShellReader.write(fd: shell, "before-quit")
        #expect(await first.output(of: created.id, containing: "before-quit") != nil)
        first.close()
        #expect(await harness.event { $0 == .clientClosed } != nil)

        let second = try #require(await harness.connectedClient())
        second.send(.attach(sessionID: created.id))
        guard case .snapshot(let sid, let bytes)? = await second.next() else {
            Issue.record("expected the snapshot first")
            return
        }
        #expect(sid == created.id)
        #expect(String(decoding: bytes, as: UTF8.self) == "before-quit")
        guard case .attached(let info)? = await second.next() else {
            Issue.record("expected attached after the snapshot")
            return
        }
        #expect(info.id == created.id)
        #expect(info.attached)
        FakeShellReader.write(fd: shell, "after-attach")
        guard case .output(_, let live)? = await second.next() else {
            Issue.record("expected live output")
            return
        }
        #expect(String(decoding: live, as: UTF8.self) == "after-attach")
    }

    @Test func outputWhileDetachedGoesToRingOnly() async throws {
        let harness = SupervisorHarness()
        let first = try #require(await harness.connectedClient())
        let created = try #require(await harness.create(on: first))
        first.close()
        #expect(await harness.event { $0 == .clientClosed } != nil)
        let shell = try #require(harness.spawner.shell(0)).shellFD
        FakeShellReader.write(fd: shell, "while-away")
        #expect(await harness.event { if case .buffered(created.id, _) = $0 { true } else { false } } != nil)

        let second = try #require(await harness.connectedClient())
        let list = try #require(await sessions(second))
        #expect(list.first?.bufferedBytes == "while-away".utf8.count)
        #expect(list.first?.attached == false)
        second.send(.attach(sessionID: created.id))
        guard case .snapshot(_, let bytes)? = await second.next() else {
            Issue.record("expected the snapshot")
            return
        }
        #expect(String(decoding: bytes, as: UTF8.self) == "while-away")
    }

    @Test func inputReachesMaster() async throws {
        let harness = SupervisorHarness()
        let client = try #require(await harness.connectedClient())
        let created = try #require(await harness.create(on: client))
        client.send(.input(sessionID: created.id, Data("ls -la\r".utf8)))
        let read = await FakeShellReader.read(fd: try #require(harness.spawner.shell(0)).shellFD, until: "\r")
        #expect(read == "ls -la\r")
    }

    /// #1175: Batty gave the first connection up and attached on a second
    /// one, before BattyHost noticed that the first is gone.
    @Test func aSecondConnectionTakesOverATerminal() async throws {
        let harness = SupervisorHarness()
        let first = try #require(await harness.connectedClient())
        let created = try #require(await harness.create(on: first))
        let shell = try #require(harness.spawner.shell(0))
        FakeShellReader.write(fd: shell.shellFD, "before,")
        #expect(await first.output(of: created.id, containing: "before,") != nil)
        first.send(.input(sessionID: created.id, Data("\u{1B}[200~cut".utf8)))
        #expect(await FakeShellReader.read(fd: shell.shellFD, until: "cut") != nil)

        let second = try #require(await harness.connectedClient())
        second.send(.attach(sessionID: created.id))
        var snapshot = Data()
        while let message = await second.next() {
            if case .snapshot(_, let bytes) = message { snapshot.append(bytes) }
            if isAttached(message) { break }
        }
        #expect(String(decoding: snapshot, as: UTF8.self).contains("before,"))

        // The rest of that paste, still in the old connection.
        first.send(.input(sessionID: created.id, Data("rm\r\u{1B}[201~".utf8)))
        #expect(await sessions(first) != nil)
        second.send(.input(sessionID: created.id, Data("new".utf8)))
        #expect(await FakeShellReader.read(fd: shell.shellFD, until: "new") == "\u{1B}[201~new")

        first.close()
        #expect(await harness.event { $0 == .clientClosed } != nil)
        FakeShellReader.write(fd: shell.shellFD, "after")
        #expect(await second.output(of: created.id, containing: "after") == "after")
        #expect(harness.spawner.spawned.count == 1)
        #expect(await sessions(second)?.first?.attached == true)
        second.close()
    }

    // MARK: How much of the client's input arrived (#1272)

    private func received(_ id: UUID, _ stream: HostInputStream?, on client: TestFrameClient) async -> UInt64? {
        client.send(.attach(sessionID: id, inputStream: stream))
        guard case .attached(let info)? = await client.next(where: isAttached) else {
            Issue.record("expected attached")
            return nil
        }
        return info.inputReceived
    }

    @Test func anAttachReportsWhatItsStreamDelivered() async throws {
        let harness = SupervisorHarness()
        let client = try #require(await harness.connectedClient())
        let (id, stream) = (UUID(), UUID())
        client.send(.create(HostCreate(sessionID: id, spec: SupervisorHarness.spec(), inputStream: HostInputStream(id: stream, isNew: true))))
        guard case .created(id, _, 0)? = await client.next() else {
            Issue.record("a new shell has received nothing")
            return
        }
        client.sendInput(Data("ls".utf8), to: id)
        client.sendInput(Data("\r".utf8), to: id)
        let known = HostInputStream(id: stream, isNew: false)
        #expect(await received(id, known, on: client) == 3)
        client.send(.create(HostCreate(sessionID: id, spec: SupervisorHarness.spec(), inputStream: known)))
        guard case .created(id, _, 3)? = await client.next() else {
            Issue.record("a repeated create gets the count too")
            return
        }
        client.close()
    }

    @Test func anotherStreamStartsAtZero() async throws {
        let harness = SupervisorHarness()
        let client = try #require(await harness.connectedClient())
        let created = try #require(await harness.create(on: client))
        client.sendInput(Data("ls\r".utf8), to: created.id)
        #expect(await received(created.id, HostInputStream(id: UUID(), isNew: true), on: client) == 0)
        client.sendInput(Data("a".utf8), to: created.id)
        #expect(await received(created.id, nil, on: client) == nil, "an older client")
        client.close()
    }

    /// Another client had the Terminal Session meanwhile. With 0, the first
    /// one would send again what has arrived.
    @Test func aStreamThatCameBackIsUnknown() async throws {
        let harness = SupervisorHarness()
        let client = try #require(await harness.connectedClient())
        let created = try #require(await harness.create(on: client))
        let stream = UUID()
        _ = await received(created.id, HostInputStream(id: stream, isNew: true), on: client)
        client.sendInput(Data("ls\r".utf8), to: created.id)
        #expect(await received(created.id, HostInputStream(id: UUID(), isNew: true), on: client) == 0)
        for _ in 0..<2 {
            #expect(await received(created.id, HostInputStream(id: stream, isNew: false), on: client) == nil)
            client.sendInput(Data("x".utf8), to: created.id)
        }
        client.close()
    }

    @Test func inputFromTheOldConnectionAfterTheAttachIsNotCounted() async throws {
        let harness = SupervisorHarness()
        let first = try #require(await harness.connectedClient())
        let created = try #require(await harness.create(on: first))
        let stream = UUID()
        _ = await received(created.id, HostInputStream(id: stream, isNew: true), on: first)
        first.sendInput(Data("ab".utf8), to: created.id)
        #expect(await first.settle().isEmpty)
        let second = try #require(await harness.connectedClient())
        let known = HostInputStream(id: stream, isNew: false)
        #expect(await received(created.id, known, on: second) == 2)
        first.sendInput(Data("cde".utf8), to: created.id)
        #expect(await first.settle().isEmpty)
        #expect(await received(created.id, known, on: second) == 2)
        first.close()
        second.close()
    }

    @Test func refusedInputCountsAsReceived() async throws {
        let harness = SupervisorHarness()
        let client = try #require(await harness.connectedClient())
        let created = try #require(await harness.create(on: client))
        let stream = UUID()
        _ = await received(created.id, HostInputStream(id: stream, isNew: true), on: client)
        let large = PasteFixture.bracketed(Data(repeating: 0x61, count: 50 * 1024 * 1024))
        client.sendInput(large, to: created.id)
        let refused = PasteFixture.bracketed(PasteFixture.text(bytes: 200 * 1024))
        client.sendInput(refused, to: created.id)
        #expect(await client.settle().map(\.code) == [.inputRefused])
        #expect(await received(created.id, HostInputStream(id: stream, isNew: false), on: client) == UInt64(large.count + refused.count))
        client.close()
    }

    @Test func resizeAppliesToMaster() async throws {
        let harness = SupervisorHarness()
        let client = try #require(await harness.connectedClient())
        let created = try #require(await harness.create(on: client))
        client.send(.resize(HostResize(sessionID: created.id, cols: 132, rows: 50)))
        let size = try #require(await harness.sizes.next())
        #expect(size.cols == 132)
        #expect(size.rows == 50)
        let list = try #require(await sessions(client))
        #expect(list.first?.cols == 132)
        #expect(list.first?.rows == 50)
    }

    @Test func exitDrainsOutputThenSendsExited() async throws {
        let harness = SupervisorHarness()
        let client = try #require(await harness.connectedClient())
        let created = try #require(await harness.create(on: client))
        FakeShellReader.write(fd: try #require(harness.spawner.shell(0)).shellFD, "last-words")
        harness.watcher.exit(created.pid, status: 3)
        var output = ""
        while let message = await client.next() {
            if case .output(_, let bytes) = message {
                output += String(decoding: bytes, as: UTF8.self)
                continue
            }
            guard case .exited(let exited) = message else { continue }
            #expect(exited.status == 3)
            break
        }
        #expect(output == "last-words")
    }

    @Test func exitedRecordKeepsStatusUntilForget() async throws {
        let harness = SupervisorHarness()
        let client = try #require(await harness.connectedClient())
        let created = try #require(await harness.create(on: client))
        harness.watcher.exit(created.pid, status: 7)
        _ = await client.next { if case .exited = $0 { true } else { false } }
        #expect(try #require(await sessions(client)).first?.state == .exited(status: 7))
        client.send(.forget(sessionID: created.id))
        #expect(await harness.event { $0 == .dropped(created.id) } != nil)
        #expect(try #require(await sessions(client)).isEmpty)
        #expect(harness.signals.sent.isEmpty)
    }

    @Test func metadataRoundTripsAndIsListed() async throws {
        let harness = SupervisorHarness()
        let client = try #require(await harness.connectedClient())
        let id = UUID()
        client.send(.create(HostCreate(sessionID: id, spec: SupervisorHarness.spec(), clientMetadata: Data("v1".utf8))))
        #expect(try #require(await sessions(client)).first?.clientMetadata == Data("v1".utf8))
        client.send(.setMetadata(sessionID: id, Data("v2".utf8)))
        #expect(try #require(await sessions(client)).first?.clientMetadata == Data("v2".utf8))
    }

    @Test func closeSendsSIGHUPToGroupAndDropsRecord() async throws {
        let harness = SupervisorHarness()
        let client = try #require(await harness.connectedClient())
        let created = try #require(await harness.create(on: client))
        client.send(.close(sessionID: created.id))
        #expect(await harness.event { $0 == .signalled(pgid: created.pid, signal: SIGHUP) } != nil)
        harness.signals.markGone(created.pid)
        harness.watcher.exit(created.pid, status: 128 + SIGHUP)
        #expect(await harness.event { $0 == .dropped(created.id) } != nil)
        #expect(await harness.event { $0 == .terminationFinished(pgid: created.pid) } != nil)
        #expect(harness.signals.signals(to: created.pid) == [SIGHUP])
        #expect(harness.supervisor.pendingTerminationCount == 0)
        #expect(try #require(await sessions(client)).isEmpty)
    }

    @Test func closeEscalatesToSIGTERMThenSIGKILL() async throws {
        let harness = SupervisorHarness()
        let client = try #require(await harness.connectedClient())
        let created = try #require(await harness.create(on: client))
        client.send(.close(sessionID: created.id))
        #expect(await harness.event { $0 == .signalled(pgid: created.pid, signal: SIGHUP) } != nil)
        harness.scheduler.advance(by: 2)
        #expect(await harness.event { $0 == .signalled(pgid: created.pid, signal: SIGTERM) } != nil)
        harness.scheduler.advance(by: 2)
        #expect(await harness.event { $0 == .signalled(pgid: created.pid, signal: SIGKILL) } != nil)
        harness.signals.markGone(created.pid)
        harness.watcher.exit(created.pid, status: 128 + SIGKILL)
        #expect(await harness.event { $0 == .dropped(created.id) } != nil)
        #expect(harness.signals.signals(to: created.pid) == [SIGHUP, SIGTERM, SIGKILL])
    }

    /// A `create` for an id still being closed (closed, then the app
    /// crashed and relaunched within the escalation) gets a new shell once
    /// the old one is reaped, never the dying one.
    @Test func createOnAClosingIdWaitsForTheDropThenSpawnsFresh() async throws {
        let harness = SupervisorHarness()
        let client = try #require(await harness.connectedClient())
        let created = try #require(await harness.create(on: client))
        client.send(.close(sessionID: created.id))
        #expect(await harness.event { $0 == .signalled(pgid: created.pid, signal: SIGHUP) } != nil)
        client.send(.create(HostCreate(sessionID: created.id, spec: SupervisorHarness.spec())))
        client.send(.attach(sessionID: created.id))
        guard case .error(let refused)? = await client.next() else {
            Issue.record("attaching a closing session should be refused")
            return
        }
        #expect(refused.sessionID == created.id)
        #expect(harness.spawner.spawned.count == 1)
        harness.signals.markGone(created.pid)
        harness.watcher.exit(created.pid, status: 128 + SIGHUP)
        guard case .created(let id, let pid, _)? = await client.next(where: { if case .created = $0 { true } else { false } }) else {
            Issue.record("expected the waiting create to spawn")
            return
        }
        #expect(id == created.id)
        #expect(pid != created.pid)
        #expect(harness.spawner.spawned.count == 2)
        let list = try #require(await sessions(client))
        #expect(list.map(\.id) == [created.id])
        #expect(list.first?.state == .running)
    }

    @Test func escalationKeepsGoingWhileTheGroupOutlivesItsLeader() async throws {
        let harness = SupervisorHarness()
        let client = try #require(await harness.connectedClient())
        let created = try #require(await harness.create(on: client))
        client.send(.close(sessionID: created.id))
        #expect(await harness.event { $0 == .signalled(pgid: created.pid, signal: SIGHUP) } != nil)
        // The shell exits on SIGHUP; a group member ignores it.
        harness.watcher.exit(created.pid, status: 128 + SIGHUP)
        #expect(await harness.event { $0 == .dropped(created.id) } != nil)
        harness.scheduler.advance(by: 2)
        #expect(await harness.event { $0 == .signalled(pgid: created.pid, signal: SIGTERM) } != nil)
        harness.signals.markGone(created.pid)
        harness.scheduler.advance(by: 2)
        #expect(await harness.event { $0 == .terminationFinished(pgid: created.pid) } != nil)
        #expect(harness.signals.signals(to: created.pid) == [SIGHUP, SIGTERM])
    }

    @Test func versionMismatchHelloGetsErrorAndClose() async throws {
        let harness = SupervisorHarness()
        let (client, helperFD) = TestFrameClient.pair()
        harness.supervisor.addClient(fd: helperFD)
        client.send(.hello(HostHello(protocolVersion: HostProtocolVersion.current + 1, clientKind: "test")))
        guard case .error(let error)? = await client.next() else {
            Issue.record("expected an error")
            return
        }
        #expect(error.code == .protocolMismatch)
        #expect(await client.next() == nil)
    }

    @Test func requestBeforeHelloIsRejected() async throws {
        let harness = SupervisorHarness()
        let (client, helperFD) = TestFrameClient.pair()
        harness.supervisor.addClient(fd: helperFD)
        client.send(.listSessions)
        guard case .error(let error)? = await client.next() else {
            Issue.record("expected an error")
            return
        }
        #expect(error.code == .helloRequired)
        #expect(harness.spawner.spawned.isEmpty)
    }

    @Test func idleExitOnlyWithNoSessionsAndNoClients() async throws {
        let harness = SupervisorHarness()
        harness.supervisor.start()
        let client = try #require(await harness.connectedClient())
        let created = try #require(await harness.create(on: client))
        harness.scheduler.advance(by: 60)
        _ = await sessions(client)
        #expect(harness.exits.buffered.isEmpty)

        client.close()
        #expect(await harness.event { $0 == .clientClosed } != nil)
        harness.scheduler.advance(by: 60)
        let second = try #require(await harness.connectedClient())
        #expect(harness.exits.buffered.isEmpty, "a Terminal Session is left")

        second.send(.close(sessionID: created.id))
        #expect(await harness.event { $0 == .signalled(pgid: created.pid, signal: SIGHUP) } != nil)
        harness.signals.markGone(created.pid)
        harness.watcher.exit(created.pid, status: 129)
        #expect(await harness.event { $0 == .terminationFinished(pgid: created.pid) } != nil)
        harness.scheduler.advance(by: 60)
        _ = await sessions(second)
        #expect(harness.exits.buffered.isEmpty, "a client is left")

        second.close()
        #expect(await harness.event { $0 == .clientClosed } != nil)
        harness.scheduler.advance(by: 29)
        #expect(harness.supervisor.clientCount == 0)
        #expect(harness.exits.buffered.isEmpty)
        harness.scheduler.advance(by: 1)
        #expect(await harness.exits.next() != nil)
    }

    @Test func unclaimedRunningTerminalIsNeverEnded() async throws {
        let harness = SupervisorHarness()
        let first = try #require(await harness.connectedClient())
        let unclaimed = try #require(await harness.create(on: first))
        first.close()
        #expect(await harness.event { $0 == .clientClosed } != nil)

        let second = try #require(await harness.connectedClient())
        second.send(.restoreComplete(claimed: []))
        _ = await sessions(second)
        harness.scheduler.advance(by: 3600)
        #expect(try #require(await sessions(second)).map(\.id) == [unclaimed.id])
        #expect(harness.signals.sent.isEmpty)
    }

    @Test func unclaimedExitedTerminalIsDroppedAfterGrace() async throws {
        let harness = SupervisorHarness()
        let first = try #require(await harness.connectedClient())
        let running = try #require(await harness.create(on: first))
        let kept = try #require(await harness.create(on: first))
        let ended = try #require(await harness.create(on: first))
        first.close()
        #expect(await harness.event { $0 == .clientClosed } != nil)
        for pid in [kept.pid, ended.pid] { harness.watcher.exit(pid, status: 0) }
        #expect(await harness.event { $0 == .reaped(kept.id, status: 0) } != nil)
        #expect(await harness.event { $0 == .reaped(ended.id, status: 0) } != nil)

        let second = try #require(await harness.connectedClient())
        second.send(.restoreComplete(claimed: [kept.id]))
        _ = await sessions(second)
        harness.scheduler.advance(by: 9)
        #expect(try #require(await sessions(second)).count == 3)
        harness.scheduler.advance(by: 1)
        #expect(await harness.event { $0 == .dropped(ended.id) } != nil)
        #expect(Set(try #require(await sessions(second)).map(\.id)) == [running.id, kept.id])
        #expect(harness.signals.sent.isEmpty)
    }

    @Test func attachWithinGraceKeepsAnUnclaimedSession() async throws {
        let harness = SupervisorHarness()
        let first = try #require(await harness.connectedClient())
        let late = try #require(await harness.create(on: first))
        first.close()
        #expect(await harness.event { $0 == .clientClosed } != nil)
        let second = try #require(await harness.connectedClient())
        second.send(.restoreComplete(claimed: []))
        second.send(.attach(sessionID: late.id))
        _ = await second.next(where: isAttached)
        harness.scheduler.advance(by: 30)
        _ = await sessions(second)
        #expect(harness.signals.sent.isEmpty)
    }

    @Test func noReconnectMeansNothingIsReaped() async throws {
        let harness = SupervisorHarness()
        harness.supervisor.start()
        let first = try #require(await harness.connectedClient())
        _ = try #require(await harness.create(on: first))
        first.close()
        #expect(await harness.event { $0 == .clientClosed } != nil)
        harness.scheduler.advance(by: 3600)
        let second = try #require(await harness.connectedClient())
        #expect(try #require(await sessions(second)).count == 1)
        #expect(harness.signals.sent.isEmpty)
        #expect(harness.exits.buffered.isEmpty)
    }

    @Test func shutdownClosesEverythingThenExits() async throws {
        let harness = SupervisorHarness()
        let client = try #require(await harness.connectedClient())
        let a = try #require(await harness.create(on: client))
        let b = try #require(await harness.create(on: client))
        client.send(.shutdown)
        #expect(await harness.event { $0 == .signalled(pgid: a.pid, signal: SIGHUP) || $0 == .signalled(pgid: b.pid, signal: SIGHUP) } != nil)
        #expect(await harness.event { $0 == .signalled(pgid: a.pid, signal: SIGHUP) || $0 == .signalled(pgid: b.pid, signal: SIGHUP) } != nil)
        for pid in [a.pid, b.pid] {
            harness.signals.markGone(pid)
            harness.watcher.exit(pid, status: 129)
        }
        #expect(await harness.exits.next() != nil)
        #expect(harness.signals.signals(to: b.pid) == [SIGHUP])
    }

    @Test func backpressureSuspendsReadingAndResumesBelowLowWater() async throws {
        let harness = SupervisorHarness { configuration in
            configuration.highWater = 64 * 1024
            configuration.lowWater = 16 * 1024
        }
        let client = try #require(await harness.connectedClient())
        let created = try #require(await harness.create(on: client))
        client.pauseReading()
        let shell = try #require(harness.spawner.shell(0)).shellFD
        _ = fcntl(shell, F_SETFL, fcntl(shell, F_GETFL) | O_NONBLOCK)
        let writer = ShellFlood(fd: shell)
        writer.start()
        #expect(await harness.event { $0 == .readingSuspended(created.id) } != nil)
        writer.stop()
        let pending = try #require(harness.supervisor.pendingBytes(forClientOf: created.id))
        #expect(pending <= 64 * 1024 + 2 * HostFrame.maxDataChunk + 64)
        #expect(harness.supervisor.isReadingSuspended(created.id) == true)

        client.resumeReading()
        #expect(await harness.event { $0 == .readingResumed(created.id) } != nil)
    }

    // MARK: - Alerts that nobody hears (#1008)

    /// A Terminal Session whose client is gone.
    private func detached(_ harness: SupervisorHarness, sending text: String = "") async throws -> (id: UUID, shell: Int32) {
        let client = try #require(await harness.connectedClient())
        let created = try #require(await harness.create(on: client))
        let shell = try #require(harness.spawner.shell(0)).shellFD
        if !text.isEmpty {
            FakeShellReader.write(fd: shell, text)
            #expect(await client.output(of: created.id, containing: String(text.suffix(1))) != nil)
        }
        client.close()
        #expect(await harness.event { $0 == .clientClosed } != nil)
        return (created.id, shell)
    }

    private func write(_ text: String, to session: (id: UUID, shell: Int32), _ harness: SupervisorHarness) async {
        FakeShellReader.write(fd: session.shell, text)
        var left = text.utf8.count
        while left > 0, case .buffered(_, let bytes)? = await harness.event({ if case .buffered = $0 { true } else { false } }) { left -= bytes }
    }

    private func attach(_ client: TestFrameClient, _ id: UUID) async throws -> HostSessionInfo {
        client.send(.attach(sessionID: id))
        guard case .attached(let info)? = await client.next(where: isAttached) else { throw CancellationError() }
        return info
    }

    @Test func anAlertWithoutAClientIsToldOnceWithItsTime() async throws {
        let harness = SupervisorHarness()
        let session = try await detached(harness, sending: "\u{07}\u{1B}]9;heard\u{07}$")
        #expect(harness.supervisor.sessionInfos.first?.missedAlerts == nil, "the client had it")
        harness.scheduler.moveClock(by: 60)
        let bellAt = harness.scheduler.now
        await write("\u{07}", to: session, harness)
        harness.scheduler.moveClock(by: 60)
        await write("\u{1B}]9;first\u{07}", to: session, harness)
        harness.scheduler.moveClock(by: 60)
        let at = harness.scheduler.now
        await write("\u{1B}]777;notify;Claude;ask\u{07}", to: session, harness)
        harness.scheduler.moveClock(by: 3600)
        let missed = MissedAlerts(bellAt: bellAt, notification: .init(title: "Claude", body: "ask", at: at))
        // Asking for the list takes nothing away.
        for _ in 0..<2 { #expect(harness.supervisor.sessionInfos.first?.missedAlerts == missed) }

        let client = try #require(await harness.connectedClient())
        #expect(try await attach(client, session.id).missedAlerts == missed)
        #expect(try await attach(client, session.id).missedAlerts == nil)
        FakeShellReader.write(fd: session.shell, "\u{07}x")
        #expect(await client.output(of: session.id, containing: "x") != nil)
        client.close()
        #expect(await harness.event { $0 == .clientClosed } != nil)
        #expect(harness.supervisor.sessionInfos.first?.missedAlerts == nil)
    }

    @Test func aMissedAlertOutlivesTheKeptOutput() async throws {
        let harness = SupervisorHarness { $0.ringCapacity = 16 }
        let session = try await detached(harness)
        await write("\u{1B}]9;ask\u{07}", to: session, harness)
        await write(String(repeating: "x", count: 500), to: session, harness)
        let info = try #require(harness.supervisor.sessionInfos.first)
        #expect(info.bufferedBytes == 16)
        #expect(info.missedAlerts?.notification?.body == "ask")
    }

    /// Its start went to the old client, which can't have rung.
    @Test func anAlertSplitAroundTheDetachIsNoted() async throws {
        let harness = SupervisorHarness()
        let session = try await detached(harness, sending: "\u{1B}]9;as")
        await write("k\u{07}", to: session, harness)
        #expect(harness.supervisor.sessionInfos.first?.missedAlerts == MissedAlerts(.notification(title: "", body: "ask"), at: harness.scheduler.now))
    }

    /// The end of a title isn't a bell.
    @Test func aTitleSplitAroundTheDetachIsNoBell() async throws {
        let harness = SupervisorHarness()
        let session = try await detached(harness, sending: "\u{1B}]0;tit")
        await write("le\u{07}", to: session, harness)
        #expect(harness.supervisor.sessionInfos.first?.missedAlerts == nil)
    }
}

/// Writes to a non-blocking fd whenever it has room, until stopped.
nonisolated final class ShellFlood: @unchecked Sendable {
    private let fd: Int32
    private let queue = DispatchQueue(label: "ShellFlood")
    private var source: DispatchSourceWrite?

    init(fd: Int32) {
        self.fd = fd
    }

    func start() {
        let source = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
        let fd = self.fd
        let chunk = [UInt8](repeating: 0x79, count: 16 * 1024)
        source.setEventHandler {
            _ = chunk.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        }
        queue.sync { self.source = source }
        source.resume()
    }

    func stop() {
        queue.sync {
            source?.cancel()
            source = nil
        }
    }
}
