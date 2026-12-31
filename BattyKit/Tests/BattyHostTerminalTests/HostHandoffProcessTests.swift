// HostHandoffProcessTests.swift

@testable import BattyHostTerminals
@testable import BattySystemSupport
@testable import BattyHostTestSupport
import BattyHostCore
import Darwin
import Foundation
import HostProtocol
import PTYShim
import Testing

/// A handoff with real PTYs and real shells: supervisor A exports, B resumes
/// on a duplicate of A's master, as the next image does on the inherited one
/// (#0716). A never reaps (a fake watcher), so the shell's status reaches B.
@Suite(.auditsSignals)
nonisolated struct HostHandoffProcessTests {
    private struct Rig {
        let events = AsyncMailbox<HostSupervisor.Event>()
        let scheduler = ManualHostScheduler()
        let supervisor: HostSupervisor

        init(watcher: any ChildWatching) {
            let events = events
            supervisor = HostSupervisor(
                dependencies: HostSupervisorDependencies(
                    spawner: HostSupervisorProcessFixtures.AuditedSpawner(),
                    scheduler: scheduler,
                    childWatcher: watcher,
                    signalGroup: { pgid, signal in
                        signal == 0 ? (killpg(pgid, 0) == 0 ? 0 : errno) : ProcessSignal.send(signal, toGroup: pgid)
                    },
                    setSize: { fd, cols, rows, x, y in batty_pty_set_size(fd, cols, rows, x, y) },
                    exitProcess: {},
                    getSize: HostSupervisorDependencies.liveSize
                ),
                observer: { events.put($0) }
            )
        }

        func client() async -> TestFrameClient? {
            let (client, helperFD) = TestFrameClient.pair()
            supervisor.addClient(fd: helperFD)
            client.send(.hello(HostHello(protocolVersion: HostProtocolVersion.current, clientKind: "test")))
            guard case .helloAck? = await client.next() else { return nil }
            return client
        }
    }

    /// Spawns `script` in A, waits for "ready", disconnects and exports.
    private func exported(_ script: String) async throws -> (state: HostHandoffState, id: UUID, pid: pid_t) {
        let a = Rig(watcher: FakeChildWatcher())
        guard let client = await a.client() else { throw CancellationError() }
        let id = UUID()
        client.send(.create(HostCreate(sessionID: id, spec: SpawnSpec(path: "/bin/sh", argv: ["sh", "-c", script], env: ["PATH": "/usr/bin:/bin"], cwd: "/", cols: 80, rows: 24))))
        guard case .created(_, let pid, _)? = await client.next() else { throw CancellationError() }
        #expect(await client.output(of: id, containing: "ready") != nil)
        client.close()
        _ = await a.events.next(where: { $0 == .clientClosed })
        var state = try a.supervisor.sync { try a.supervisor.exportHandoff() }
        state.sessions[0].masterFD = dup(state.sessions[0].masterFD)
        return (state, id, pid)
    }

    /// Waits for the slave side to close (the shell exited), reading a
    /// duplicate of the master until EOF or EIO. The shell isn't reaped.
    private func awaitHangup(master: Int32) async {
        let fd = dup(master)
        _ = await awaitBoundedValue {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let once = ResumeOnce(continuation)
                let queue = DispatchQueue(label: "hangup")
                let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
                source.setEventHandler {
                    var buffer = [UInt8](repeating: 0, count: 1024)
                    let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, 1024) }
                    if count == 0 || (count < 0 && errno != EAGAIN && errno != EINTR) {
                        source.cancel()
                        once.resume(())
                    }
                }
                source.setCancelHandler { close(fd) }
                source.resume()
            }
        }
    }

    @Test func resumedSupervisorKeepsTheShellAndItsOutput() async throws {
        let (state, id, pid) = try await exported("echo ready-marker; read x; exit 7")
        let b = Rig(watcher: ProcessChildWatcher())
        b.supervisor.sync { b.supervisor.resume(from: state, fdControl: LiveHostFDControl()) }
        guard let client = await b.client() else { return }
        client.send(.attach(sessionID: id))
        var replay = Data()
        while let message = await client.next() {
            if case .snapshot(_, let bytes) = message { replay.append(bytes) }
            if case .attached = message { break }
        }
        #expect(String(decoding: replay, as: UTF8.self).contains("ready-marker"))
        client.send(.input(sessionID: id, Data("x\n".utf8)))
        guard case .exited(let exited)? = await client.next(where: { if case .exited = $0 { true } else { false } }) else {
            Issue.record("no exit")
            return
        }
        #expect(exited.status == 7)
        SpawnedProcessRegistry.markReaped(pid)
        #expect(waitpid(pid, nil, WNOHANG) == -1 && errno == ECHILD, "reaped by B, no zombie")
        client.close()
    }

    @Test func shellThatExitsDuringHandoffReportsItsStatus() async throws {
        let (state, id, pid) = try await exported("echo ready; read x; exit 7")
        _ = "x\n".withCString { write(state.sessions[0].masterFD, $0, 2) }
        await awaitHangup(master: state.sessions[0].masterFD)
        let b = Rig(watcher: ProcessChildWatcher())
        b.supervisor.sync { b.supervisor.resume(from: state, fdControl: LiveHostFDControl()) }
        #expect(await b.events.next(where: { $0 == .reaped(id, status: 7) }) != nil)
        SpawnedProcessRegistry.markReaped(pid)
        #expect(waitpid(pid, nil, WNOHANG) == -1 && errno == ECHILD)
    }

    @Test func aWaitingPasteSurvivesTheHandoff() async throws {
        let paste = PasteFixture.bracketed(PasteFixture.text(bytes: 3 * 1024 * 1024))
        let reader = try PasteReader()
        let (state, id, pid) = try await exportedWithWaiting(paste, reader: reader)
        #expect(state.sessions[0].pendingInput.count > 2 * 1024 * 1024)
        #expect(state.sessions[0].writtenPaste?.isInside == true)
        let b = PasteRig()
        b.supervisor.sync { b.supervisor.resume(from: state, fdControl: LiveHostFDControl()) }
        let client = try await b.client()
        client.send(.attach(sessionID: id))
        reader.go()
        #expect(await client.output(of: id, containing: "done") != nil)
        #expect(reader.received == paste)
        #expect(await b.reaped(id, pid) == 0)
        client.close()
    }

    /// The exporting supervisor is gone when this returns, as after exec.
    private func exportedWithWaiting(_ paste: Data, reader: PasteReader) async throws -> (state: HostHandoffState, id: UUID, pid: pid_t) {
        let a = PasteRig(watcher: FakeChildWatcher())
        let client = try await a.client()
        let (id, pid) = try await a.start(reader.reading(paste.count), on: client)
        client.sendInput(paste, to: id)
        #expect(await client.settle().isEmpty)
        client.close()
        _ = await a.events.next(where: { $0 == .clientClosed })
        var state = try a.supervisor.sync { try a.supervisor.exportHandoff() }
        state.sessions[0].masterFD = dup(state.sessions[0].masterFD)
        let data = try HostHandoffEnvelope.encode(state, helperPID: 1)
        return (try HostHandoffEnvelope.decode(data, expectedHelperPID: 1), id, pid)
    }

    @Test func salvageKeepsARealShellAnswering() async throws {
        let (state, _, pid) = try await exported("stty cols 97 rows 31; echo ready; read x; echo got-$x; read y; exit 7")
        let b = Rig(watcher: ProcessChildWatcher())
        let fdControl = SalvageFDControl(children: [pid])
        let master = state.sessions[0].masterFD
        #expect(b.supervisor.sync { b.supervisor.salvage([HostHandoffSalvageEntry(pid: pid, masterFD: master)], fdControl: fdControl) } == .init(kept: 1, ended: 0))
        let kept = try #require(b.supervisor.sessionInfos.first)
        #expect(kept.cols == 97)
        #expect(kept.rows == 31)
        let client = try #require(await b.client())
        client.send(.attach(sessionID: kept.id))
        client.send(.input(sessionID: kept.id, Data("hello\n".utf8)))
        #expect(await client.output(of: kept.id, containing: "got-hello") != nil)
        client.send(.input(sessionID: kept.id, Data("bye\n".utf8)))
        guard case .exited(let exited)? = await client.next(where: { if case .exited = $0 { true } else { false } }) else {
            Issue.record("no exit")
            return
        }
        #expect(exited.status == 7)
        SpawnedProcessRegistry.markReaped(pid)
        #expect(waitpid(pid, nil, WNOHANG) == -1 && errno == ECHILD)
        client.close()
    }
}

/// The live one, except that only the test's own shell counts as a child: the
/// test runner has others, which a salvage must never see.
nonisolated private struct SalvageFDControl: HostFDControl {
    let children: [pid_t]
    private let live = LiveHostFDControl()

    init(children: [pid_t]) {
        self.children = children
    }

    func listFDs() -> [Int32] { live.listFDs() }
    func setCloseOnExec(_ fd: Int32, _ on: Bool) -> Bool { live.setCloseOnExec(fd, on) }
    func isValidTerminal(_ fd: Int32) -> Bool { live.isValidTerminal(fd) }
    func close(_ fd: Int32) { live.close(fd) }
    func childPIDs() -> [pid_t] { children }
}

nonisolated struct HostHandoffProbeProcessTests {
    private func run(_ probe: ProcessHandoffProbe, path: String, afterStart: @escaping @Sendable () -> Void = {}) async -> HandoffProbeResult? {
        let results = AsyncMailbox<HandoffProbeResult>()
        probe.probe(path: path, timeout: 5) { results.put($0) }
        afterStart()
        return await results.next()
    }

    private func makeLifeline() -> (ChildLifeline, cleanUp: () -> Void) {
        let folder = TestTemporaryDirectory.directory("probe")
        let lifeline = ChildLifeline(at: folder.appending(path: "lifeline").path)
        return (lifeline, {
            lifeline.release()
            try? FileManager.default.removeItem(at: folder)
        })
    }

    @Test func probeReadsVersionsFromAChild() async {
        // /bin/echo stands in for the candidate: a freshly written script
        // would wait on the system's first-run scan of a new executable.
        let probe = ProcessHandoffProbe(scheduler: ManualHostScheduler(), arguments: [#"{"handoffReadable":[1],"handoffCurrent":1,"protocolVersion":1,"helperVersion":"t"}"#])
        let result = await run(probe, path: "/bin/echo")
        #expect(result == .reply(HostHandoffProbeReply(handoffReadable: [1], handoffCurrent: 1, protocolVersion: 1, helperVersion: "t")))
    }

    @Test func probeKillsAndReapsAChildThatNeverAnswers() async {
        let scheduler = ManualHostScheduler()
        let (lifeline, cleanUp) = makeLifeline()
        defer { cleanUp() }
        let result = await run(ProcessHandoffProbe(scheduler: scheduler, arguments: ["-c", "\(lifeline.attach); \(ChildLifeline.hold)"]), path: "/bin/sh") {
            scheduler.advance(by: 5)
        }
        #expect(result == .noAnswer("timed out"))
    }

    @Test func probeKillsAChildThatClosesStdoutButKeepsRunning() async {
        let scheduler = ManualHostScheduler()
        let closedOutput = AsyncMailbox<Void>()
        let (lifeline, cleanUp) = makeLifeline()
        defer { cleanUp() }
        let probe = ProcessHandoffProbe(scheduler: scheduler, arguments: ["-c", "\(lifeline.attach); exec 1>&-; \(ChildLifeline.hold) > /dev/null"], onEndOfOutput: { closedOutput.put(()) })
        let results = AsyncMailbox<HandoffProbeResult>()
        probe.probe(path: "/bin/sh", timeout: 5) { results.put($0) }
        #expect(await closedOutput.next() != nil)
        scheduler.advance(by: 5)
        #expect(await results.next() == .noAnswer("timed out"))
    }

    @Test func missingCandidateIsASpawnFailure() async {
        let result = await run(ProcessHandoffProbe(scheduler: ManualHostScheduler()), path: "/nonexistent/BattyHost")
        #expect(result == .spawnFailed(ENOENT))
    }
}

nonisolated struct HostVnodeWatcherTests {
    private func await(_ events: AsyncMailbox<Void>) async -> Bool {
        await events.next() != nil
    }

    @Test func renameOverTheWatchedFileFires() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "watch-\(UUID())")
        let bin = dir.appending(path: "Batty.app/Contents/Resources/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let exe = bin.appending(path: "BattyHost").path
        try Data("a".utf8).write(to: URL(fileURLWithPath: exe))
        let queue = DispatchQueue(label: "watch")
        let identity = HostExecutableIdentity(path: exe, bundlePath: dir.appending(path: "Batty.app").path, device: 0, inode: 0, cdhash: nil, teamIdentifier: nil, signingIdentifier: nil)
        let watcher = HostVnodeWatcher(identity: identity, queue: queue)
        let events = AsyncMailbox<Void>()
        queue.sync { watcher.start { events.put(()) } }
        try Data("b".utf8).write(to: URL(fileURLWithPath: exe + ".new"))
        #expect(rename(exe + ".new", exe) == 0)
        #expect(await self.await(events))
        queue.sync { watcher.stop() }
    }

    @Test func bundleSwapInParentFires() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "watch-\(UUID())")
        let app = dir.appending(path: "Batty.app")
        try FileManager.default.createDirectory(at: app.appending(path: "Contents/Resources/bin"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let exe = app.appending(path: "Contents/Resources/bin/BattyHost").path
        try Data("a".utf8).write(to: URL(fileURLWithPath: exe))
        let queue = DispatchQueue(label: "watch")
        let identity = HostExecutableIdentity(path: exe, bundlePath: app.path, device: 0, inode: 0, cdhash: nil, teamIdentifier: nil, signingIdentifier: nil)
        let watcher = HostVnodeWatcher(identity: identity, queue: queue)
        let events = AsyncMailbox<Void>()
        queue.sync { watcher.start { events.put(()) } }
        #expect(rename(app.path, dir.appending(path: "Old.app").path) == 0)
        #expect(await self.await(events))
        queue.sync { watcher.stop() }
    }
}
