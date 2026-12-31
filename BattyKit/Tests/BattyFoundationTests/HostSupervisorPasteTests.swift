// HostSupervisorPasteTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BattyHostCore
import Darwin
import Foundation
import HostProtocol
import Testing

/// Large pastes through BattyHost into a real PTY whose program reads only
/// when the test says so.
@Suite(.auditsSignals)
nonisolated struct HostSupervisorPasteTests {
    private let rig = PasteRig()

    /// Where a paste that never arrived has stopped. Closes the client, which the helper's state needs.
    private func stopped(_ reader: PasteReader, _ expected: Int, _ id: UUID, _ pid: pid_t, _ client: TestFrameClient) async -> String {
        let shell = kill(pid, 0) == 0 ? "lives" : "is gone"
        let read = reader.received.map { "\($0.count)" } ?? "no file,"
        client.close()
        let closed = await rig.events.next(where: { $0 == .clientClosed }) != nil
        let state = closed ? try? rig.supervisor.sync({ try rig.supervisor.exportHandoff() }) : nil
        let waiting = state?.sessions.first { $0.id == id }.map { "\($0.pendingInput.count) bytes" } ?? "an unknown number"
        return "the shell \(shell); its file has \(read) of \(expected) bytes; \(waiting) wait in the helper's queue"
    }

    @Test func aFiveMegabytePasteReachesASlowReaderWhole() async throws {
        let paste = PasteFixture.bracketed(PasteFixture.text(bytes: 5 * 1024 * 1024))
        let reader = try PasteReader()
        let client = try await rig.client()
        let (id, pid) = try await rig.start(reader.reading(paste.count), on: client)
        client.sendInput(paste, to: id)
        #expect(await client.settle().isEmpty)
        reader.go()
        #expect(await client.output(of: id, containing: "done") != nil)
        #expect(reader.received == paste)
        #expect(await rig.reaped(id, pid) == 0)
        client.close()
    }

    @Test func keysTypedAfterAPasteStayBehindIt() async throws {
        let paste = PasteFixture.bracketed(PasteFixture.text(bytes: 1536 * 1024))
        let keys = ["\u{1B}", ":", "w", "q", "\r"].map { Data($0.utf8) }
        let expected = keys.reduce(paste, +)
        let reader = try PasteReader()
        let client = try await rig.client()
        let (id, pid) = try await rig.start(reader.reading(expected.count), on: client)
        client.sendInput(paste, to: id)
        reader.go()
        keys.forEach { client.sendInput($0, to: id) }
        if await client.output(of: id, containing: "done") == nil {
            Issue.record("no output; \(await stopped(reader, expected.count, id, pid, client))")
        }
        #expect(reader.received == expected)
        #expect(await rig.reaped(id, pid) == 0)
        client.close()
    }

    @Test func anotherSessionAnswersWhileOneDoesNotRead() async throws {
        let paste = PasteFixture.bracketed(PasteFixture.text(bytes: 5 * 1024 * 1024))
        let reader = try PasteReader()
        let other = try PasteReader()
        let client = try await rig.client()
        let (id, pid) = try await rig.start(reader.reading(paste.count), on: client)
        let (otherID, otherPID) = try await rig.start(other.reading(4), on: client)
        client.sendInput(paste, to: id)
        client.sendInput(Data("ping".utf8), to: otherID)
        other.go()
        #expect(await client.output(of: otherID, containing: "done") != nil)
        #expect(other.received == Data("ping".utf8))
        #expect(await rig.reaped(otherID, otherPID) == 0)
        reader.go()
        #expect(await client.output(of: id, containing: "done") != nil)
        #expect(reader.received == paste)
        #expect(await rig.reaped(id, pid) == 0)
        client.close()
    }

    /// `read` has no line editor, so the terminal itself erases.
    @Test(arguments: ["é", "日"])
    func backspaceErasesAnAccentedLetter(text: String) async throws {
        let client = try await rig.client()
        let script = "printf ready; read -r line; printf '['; printf '%s' \"$line\" | od -An -tx1 | tr -d ' \\n'; printf ']done'"
        let spec = SpawnSpec(path: "/bin/sh", argv: ["sh", "-c", script], env: ["PATH": "/usr/bin:/bin"], cwd: "/", cols: 80, rows: 24)
        let (id, pid) = try await rig.start(spec, on: client)
        client.sendInput(Data("\(text)\u{7F}a\n".utf8), to: id)
        let output = try #require(await client.output(of: id, containing: "done"))
        #expect(output.contains("[61]"), "\(output)")
        #expect(await rig.reaped(id, pid) == 0)
        client.close()
    }

    @Test func disconnectingInsideAPasteClosesIt() async throws {
        let cut = BracketedPasteScanner.start + PasteFixture.text(bytes: 200 * 1024)
        let expected = cut + BracketedPasteScanner.end + Data("q".utf8)
        let reader = try PasteReader()
        let client = try await rig.client()
        let (id, pid) = try await rig.start(reader.reading(expected.count), on: client)
        client.sendInput(cut, to: id)
        client.close()
        #expect(await rig.events.next(where: { $0 == .clientClosed }) != nil)
        let second = try await rig.client()
        second.send(.attach(sessionID: id))
        second.sendInput(Data("q".utf8), to: id)
        reader.go()
        #expect(await second.output(of: id, containing: "done") != nil)
        #expect(reader.received == expected)
        #expect(await rig.reaped(id, pid) == 0)
        second.close()
    }

    /// With line editing and signals on, the terminal's own queue is full
    /// and takes not even Ctrl-C.
    @Test func controlCInterruptsAProgramThatNeverReads() async throws {
        let reader = try PasteReader()
        let client = try await rig.client()
        let spec = SpawnSpec(path: "/bin/sh", argv: ["sh", "-c", "stty -echo; trap 'printf stopped; exit 5' INT; printf ready; cat '\(reader.directory.path)/go'"], env: ["PATH": "/usr/bin:/bin"], cwd: "/", cols: 80, rows: 24)
        let (id, pid) = try await rig.start(spec, on: client)
        client.sendInput(PasteFixture.bracketed(PasteFixture.text(bytes: 5 * 1024 * 1024)), to: id)
        #expect(await client.settle().isEmpty)
        client.sendInput(Data([0x03]), to: id)
        #expect(await client.output(of: id, containing: "stopped") != nil)
        #expect(await rig.reaped(id, pid) == 5)
        client.close()
    }

    @Test func controlCInRawModeEndsThePaste() async throws {
        let paste = PasteFixture.bracketed(PasteFixture.text(bytes: 5 * 1024 * 1024))
        let reader = try PasteReader()
        let client = try await rig.client()
        let (id, pid) = try await rig.start(reader.spec(then: "exec cat"), on: client)
        client.sendInput(paste, to: id)
        #expect(await client.settle().isEmpty)
        client.sendInput(Data([0x03]), to: id)
        client.sendInput(Data("after".utf8), to: id)
        #expect(await client.settle().isEmpty)
        reader.go()
        let output = Data(try #require(await client.output(of: id, containing: "after")).utf8)
        let tail = BracketedPasteScanner.end + Data("\u{03}after".utf8)
        #expect(output.suffix(tail.count) == tail)
        let begun = output.dropLast(tail.count)
        #expect(begun.count > 6 && begun.count < 128 * 1024)
        #expect(paste.starts(with: begun))
        client.send(.close(sessionID: id))
        #expect(await rig.reaped(id, pid) == 128 + SIGHUP)
        client.close()
    }

    @Test func closingATabWithInputWaitingEndsTheShell() async throws {
        let reader = try PasteReader()
        let client = try await rig.client()
        let (id, pid) = try await rig.start(reader.spec(then: "exec cat"), on: client)
        client.sendInput(PasteFixture.bracketed(PasteFixture.text(bytes: 5 * 1024 * 1024)), to: id)
        #expect(await client.settle().isEmpty)
        client.send(.close(sessionID: id))
        #expect(await rig.reaped(id, pid) == 128 + SIGHUP)
        #expect(await rig.events.next(where: { $0 == .dropped(id) }) != nil)
        client.close()
    }

    @Test func aRefusedPasteIsReportedOnce() async throws {
        let harness = SupervisorHarness()
        let client = try #require(await harness.connectedClient())
        let created = try #require(await harness.create(on: client))
        // Leaves less than one paste's room; nobody reads the other end.
        client.sendInput(PasteFixture.bracketed(Data(repeating: 0x61, count: 50 * 1024 * 1024)), to: created.id)
        #expect(await client.settle().isEmpty)
        client.sendInput(PasteFixture.bracketed(PasteFixture.text(bytes: 300 * 1024)), to: created.id)
        client.sendInput(Data("x".utf8), to: created.id)
        let errors = await client.settle()
        #expect(errors.map(\.code) == [.inputRefused])
        #expect(errors.first?.sessionID == created.id)
        client.close()
    }

    /// #1106: past the limit the answers are dropped, without the alert that
    /// a refused paste shows.
    @Test func queriesNobodyReadsSendNoRefusal() async throws {
        let harness = SupervisorHarness()
        let client = try #require(await harness.connectedClient())
        let created = try #require(await harness.create(on: client))
        client.sendInput(PasteFixture.bracketed(Data(repeating: 0x61, count: PTYInputQueue.defaultLimit)), to: created.id)
        #expect(await client.settle().isEmpty)
        let reply = Data(String(repeating: "\u{1B}[24;80R", count: 100).utf8)
        for _ in 0..<(3 * PTYInputQueue.defaultSmallWriteRoom / reply.count) { client.sendInput(reply, to: created.id) }
        #expect(await client.settle().isEmpty)
        client.close()
        #expect(await harness.event { $0 == .clientClosed } != nil)
        let state = try harness.supervisor.sync { try harness.supervisor.exportHandoff() }
        let waiting = try #require(state.sessions.first).pendingInput.count
        #expect(waiting > PTYInputQueue.defaultLimit)
        #expect(waiting <= PTYInputQueue.defaultLimit + PTYInputQueue.defaultSmallWriteRoom)
    }

    /// #1123, with real shells: the old one ignores the hangup, so the new
    /// one starts only once `go()` lets the old one end.
    @Test func linesTypedWhileTheOldShellClosesRunInTheNewOneOnce() async throws {
        let old = try PasteReader()
        let client = try await rig.client()
        let env = ["PATH": "/usr/bin:/bin"]
        let ignoring = SpawnSpec(path: "/bin/sh", argv: ["sh", "-c", "trap '' HUP; \(ChildLifeline.attach("'\(old.directory.path)/go'")); printf ready; read -r _ <&4; exit 0"], env: env, cwd: "/", cols: 80, rows: 24)
        let (id, pid) = try await rig.start(ignoring, on: client)
        client.send(.close(sessionID: id))
        #expect(await rig.events.next(where: { $0 == .signalled(pgid: pid, signal: SIGHUP) }) != nil)

        let script = "read -r a; read -r b; read -r c; printf '[%s][%s][%s]' \"$a\" \"$b\" \"$c\"; printf done"
        client.send(.create(HostCreate(sessionID: id, spec: SpawnSpec(path: "/bin/sh", argv: ["sh", "-c", script], env: env, cwd: "/", cols: 80, rows: 24))))
        client.sendInput(Data("one\ntw".utf8), to: id)
        client.sendInput(Data("o\n".utf8), to: id)
        #expect(await client.settle().isEmpty)
        old.go()
        #expect(await rig.reaped(id, pid) == 0)
        guard case .created(_, let newPID, _)? = await client.next(where: { if case .created = $0 { true } else { false } }) else {
            Issue.record("no new shell")
            return
        }
        client.sendInput(Data("three\n".utf8), to: id)
        let output = try #require(await client.output(of: id, containing: "]done"))
        #expect(output.contains("[one][two][three]done"), "\(output)")
        #expect(await rig.reaped(id, newPID) == 0)
        client.close()
    }
}
