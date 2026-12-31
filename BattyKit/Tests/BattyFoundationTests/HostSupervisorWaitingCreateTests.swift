// HostSupervisorWaitingCreateTests.swift

@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BattyHostCore
import Darwin
import Foundation
import HostProtocol
import Testing

/// #1123: what a client sends between its `create` and the end of the old
/// shell with the same id belongs to the new shell.
nonisolated struct HostSupervisorWaitingCreateTests {
    private let harness = SupervisorHarness()

    /// A Terminal Session held in `closing`: its shell hasn't ended yet.
    private func closing(on client: TestFrameClient) async throws -> (id: UUID, pid: pid_t) {
        let created = try #require(await harness.create(on: client))
        client.send(.close(sessionID: created.id))
        #expect(await harness.event { $0 == .signalled(pgid: created.pid, signal: SIGHUP) } != nil)
        return created
    }

    private func requestNew(_ id: UUID, cols: UInt16 = 80, on client: TestFrameClient) {
        client.send(.create(HostCreate(sessionID: id, spec: SupervisorHarness.spec(cols), clientMetadata: Data("v1".utf8))))
    }

    private func endOldShell(_ pid: pid_t) {
        harness.signals.markGone(pid)
        harness.watcher.exit(pid, status: 128 + SIGHUP)
    }

    private func newShell(_ id: UUID, on client: TestFrameClient) async throws -> FakePTYSpawner.Spawned {
        #expect(await client.next(where: { if case .created(id, _, _) = $0 { true } else { false } }) != nil)
        return try #require(harness.spawner.shell(1))
    }

    private func sessions(_ client: TestFrameClient) async -> [HostSessionInfo] {
        client.send(.listSessions)
        guard case .sessions(let list)? = await client.next(where: { if case .sessions = $0 { true } else { false } }) else { return [] }
        return list
    }

    @Test func inputDuringTheWaitReachesTheNewShellInOrder() async throws {
        let client = try #require(await harness.connectedClient())
        let old = try await closing(on: client)
        requestNew(old.id, on: client)
        for key in ["l", "s", " -la", "\r"] { client.sendInput(Data(key.utf8), to: old.id) }
        #expect(await client.settle().isEmpty)
        endOldShell(old.pid)
        let shell = try await newShell(old.id, on: client)
        client.sendInput(Data("exit\r|".utf8), to: old.id)
        #expect(await FakeShellReader.read(fd: shell.shellFD, until: "|") == "ls -la\rexit\r|")
        client.close()
    }

    /// #1272: a client that lost the connection sends the rest.
    @Test func inputHeldForAWaitingCreateIsCounted() async throws {
        let first = try #require(await harness.connectedClient())
        let old = try await closing(on: first)
        let stream = UUID()
        func create(isNew: Bool) -> HostMessage {
            .create(HostCreate(sessionID: old.id, spec: SupervisorHarness.spec(), inputStream: HostInputStream(id: stream, isNew: isNew)))
        }
        first.send(create(isNew: true))
        first.sendInput(Data("dropped".utf8), to: old.id)
        #expect(await first.settle().isEmpty)
        // Its own `create` starts the shell; what the first one held is gone.
        let second = try #require(await harness.connectedClient())
        second.send(create(isNew: false))
        second.sendInput(Data("ls".utf8), to: old.id)
        #expect(await second.settle().isEmpty)
        endOldShell(old.pid)
        guard case .created(old.id, _, 2)? = await second.next() else {
            Issue.record("expected the count of what waited")
            return
        }
        second.sendInput(Data("|".utf8), to: old.id)
        #expect(await FakeShellReader.read(fd: try #require(harness.spawner.shell(1)).shellFD, until: "|") == "ls|")
        first.close()
        second.close()
    }

    @Test func aPasteDuringTheWaitArrivesWhole() async throws {
        let client = try #require(await harness.connectedClient())
        let old = try await closing(on: client)
        requestNew(old.id, on: client)
        let paste = PasteFixture.bracketed(PasteFixture.text(bytes: 200 * 1024))
        client.sendInput(paste, to: old.id)
        #expect(await client.settle().isEmpty)
        endOldShell(old.pid)
        let shell = try await newShell(old.id, on: client)
        client.sendInput(Data("|".utf8), to: old.id)
        #expect(await FakeShellReader.read(fd: shell.shellFD, until: "|") == String(decoding: paste, as: UTF8.self) + "|")
        client.close()
    }

    @Test func aPasteTooManyDuringTheWaitIsRefusedWhole() async throws {
        let client = try #require(await harness.connectedClient())
        let old = try await closing(on: client)
        requestNew(old.id, on: client)
        client.sendInput(PasteFixture.bracketed(Data(repeating: 0x61, count: 50 * 1024 * 1024)), to: old.id)
        #expect(await client.settle().isEmpty)
        client.sendInput(PasteFixture.bracketed(PasteFixture.text(bytes: 200 * 1024)), to: old.id)
        let errors = await client.settle()
        #expect(errors.map(\.code) == [.inputRefused])
        #expect(errors.first?.sessionID == old.id)
        client.close()
    }

    /// It isn't sent on: it would end a shell that is only starting.
    @Test(arguments: [["rm -rf build\r", "\u{03}", "ls|"], ["\u{03}", "\u{03}", "ls|"]])
    func controlCDuringTheWaitDropsWhatWasTyped(typed: [String]) async throws {
        let client = try #require(await harness.connectedClient())
        let old = try await closing(on: client)
        requestNew(old.id, on: client)
        for text in typed { client.sendInput(Data(text.utf8), to: old.id) }
        #expect(await client.settle().isEmpty)
        endOldShell(old.pid)
        let shell = try await newShell(old.id, on: client)
        #expect(await FakeShellReader.read(fd: shell.shellFD, until: "|") == "ls|")
        client.close()
    }

    @Test func aResizeDuringTheWaitSetsTheNewShellsSize() async throws {
        let client = try #require(await harness.connectedClient())
        let old = try await closing(on: client)
        requestNew(old.id, on: client)
        client.send(.resize(HostResize(sessionID: old.id, cols: 132, rows: 50, xpixel: 1320, ypixel: 1000)))
        let waiting = try #require(await sessions(client).first)
        #expect(waiting.cols == 80, "the old shell's")
        endOldShell(old.pid)
        let shell = try await newShell(old.id, on: client)
        #expect([shell.spec.cols, shell.spec.rows, shell.xpixel, shell.ypixel] == [132, 50, 1320, 1000])
        let info = try #require(await sessions(client).first)
        #expect([info.cols, info.rows] == [132, 50])
        client.close()
    }

    @Test func metadataDuringTheWaitGoesToTheNewShell() async throws {
        let client = try #require(await harness.connectedClient())
        let old = try await closing(on: client)
        requestNew(old.id, on: client)
        client.send(.setMetadata(sessionID: old.id, Data("v2".utf8)))
        #expect(await sessions(client).first?.clientMetadata == nil, "the old shell's")
        endOldShell(old.pid)
        _ = try await newShell(old.id, on: client)
        #expect(await sessions(client).first?.clientMetadata == Data("v2".utf8))
        client.close()
    }

    @Test(arguments: [false, true])
    func closingDuringTheWaitStartsNoShell(forgets: Bool) async throws {
        let client = try #require(await harness.connectedClient())
        let old = try await closing(on: client)
        requestNew(old.id, on: client)
        client.sendInput(Data("ls\r".utf8), to: old.id)
        client.send(forgets ? .forget(sessionID: old.id) : .close(sessionID: old.id))
        #expect(await client.settle().isEmpty)
        endOldShell(old.pid)
        #expect(await harness.event { $0 == .dropped(old.id) } != nil)
        #expect(await sessions(client).isEmpty)
        #expect(harness.spawner.spawned.count == 1)
        client.close()
    }

    @Test func aSecondCreateFromTheSameClientKeepsTheInput() async throws {
        let client = try #require(await harness.connectedClient())
        let old = try await closing(on: client)
        requestNew(old.id, on: client)
        client.sendInput(Data("ls ".utf8), to: old.id)
        requestNew(old.id, cols: 100, on: client)
        client.sendInput(Data("-la|".utf8), to: old.id)
        #expect(await client.settle().isEmpty)
        endOldShell(old.pid)
        let shell = try await newShell(old.id, on: client)
        #expect(shell.spec.cols == 100)
        #expect(await FakeShellReader.read(fd: shell.shellFD, until: "|") == "ls -la|")
        #expect(harness.spawner.spawned.count == 2)
        client.close()
    }

    @Test func anotherClientsCreateStartsWithoutIt() async throws {
        let first = try #require(await harness.connectedClient())
        let old = try await closing(on: first)
        requestNew(old.id, on: first)
        first.sendInput(Data("first".utf8), to: old.id)
        #expect(await first.settle().isEmpty)

        let second = try #require(await harness.connectedClient())
        requestNew(old.id, on: second)
        second.sendInput(Data("second".utf8), to: old.id)
        #expect(await second.settle().isEmpty)
        // Late, from the connection that was given up.
        first.sendInput(Data("late".utf8), to: old.id)
        first.send(.close(sessionID: old.id))
        #expect(await first.settle().isEmpty)
        first.close()
        #expect(await harness.event { $0 == .clientClosed } != nil)

        endOldShell(old.pid)
        let shell = try await newShell(old.id, on: second)
        second.sendInput(Data("|".utf8), to: old.id)
        #expect(await FakeShellReader.read(fd: shell.shellFD, until: "|") == "second|")
        #expect(harness.spawner.spawned.count == 2)
        second.close()
    }

    @Test func aClientThatGoesAwayTakesItsWaitingCreateWithIt() async throws {
        let client = try #require(await harness.connectedClient())
        let old = try await closing(on: client)
        requestNew(old.id, on: client)
        client.sendInput(Data("ls\r".utf8), to: old.id)
        #expect(await client.settle().isEmpty)
        client.close()
        #expect(await harness.event { $0 == .clientClosed } != nil)
        endOldShell(old.pid)
        #expect(await harness.event { $0 == .dropped(old.id) } != nil)
        #expect(harness.supervisor.sessionInfos.isEmpty)
        #expect(harness.spawner.spawned.count == 1)
    }

    @Test func theOldShellGetsNothingDuringTheWait() async throws {
        let client = try #require(await harness.connectedClient())
        let old = try await closing(on: client)
        requestNew(old.id, on: client)
        client.sendInput(Data("ls\r".utf8), to: old.id)
        client.send(.resize(HostResize(sessionID: old.id, cols: 132, rows: 50)))
        #expect(await client.settle().isEmpty)
        // Its PTY is closed, so this reads up to the end.
        #expect(await FakeShellReader.read(fd: try #require(harness.spawner.shell(0)).shellFD, until: "ls") == "")
        #expect(harness.sizes.buffered.isEmpty)
        client.close()
    }

    @Test func inputGoesWithAShellThatCannotStart() async throws {
        let client = try #require(await harness.connectedClient())
        let old = try await closing(on: client)
        requestNew(old.id, on: client)
        client.sendInput(Data("ls\r".utf8), to: old.id)
        #expect(await client.settle().isEmpty)
        harness.spawner.failWith = ENOENT
        endOldShell(old.pid)
        guard case .error(let error)? = await client.next(where: { if case .error = $0 { true } else { false } }) else {
            Issue.record("expected an error")
            return
        }
        #expect(error.code == .spawnFailed)
        #expect(await sessions(client).isEmpty)
        client.close()
    }
}
