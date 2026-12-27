// HostSupervisorProcessTests.swift

@testable import BattyKit
import BattyHostCore
import Darwin
import Foundation
import HostProtocol
import PTYShim
import Testing

/// The supervisor with real PTYs, real reaping and real signals (through the
/// audited `ProcessSignal`), and a manual clock for the escalation delays.
@Suite(.auditsSignals)
nonisolated struct HostSupervisorProcessTests {
    /// Registers each shell with the signal audit, which owns its own group.
    final class AuditedSpawner: PTYSpawner, @unchecked Sendable {
        func spawn(_ spec: SpawnSpec, xpixel: UInt16, ypixel: UInt16) throws -> SpawnedChild {
            let child = try ShimPTYSpawner().spawn(spec, xpixel: xpixel, ypixel: ypixel)
            SpawnedProcessRegistry.register(child.pid, ownGroup: true)
            return child
        }
    }

    private func makeSupervisor(events: AsyncMailbox<HostSupervisor.Event>, scheduler: ManualHostScheduler) -> HostSupervisor {
        HostSupervisor(
            dependencies: HostSupervisorDependencies(
                spawner: AuditedSpawner(),
                scheduler: scheduler,
                childWatcher: ProcessChildWatcher(),
                signalGroup: { pgid, signal in
                    signal == 0 ? (killpg(pgid, 0) == 0 ? 0 : errno) : ProcessSignal.send(signal, toGroup: pgid)
                },
                setSize: { fd, cols, rows, x, y in batty_pty_set_size(fd, cols, rows, x, y) },
                exitProcess: {}
            ),
            observer: { events.put($0) }
        )
    }

    private func spec(_ script: String) -> SpawnSpec {
        SpawnSpec(path: "/bin/sh", argv: ["sh", "-c", script], env: ["PATH": "/usr/bin:/bin"], cwd: "/", cols: 80, rows: 24)
    }

    private func start(_ script: String, supervisor: HostSupervisor) async throws -> (TestFrameClient, UUID, pid_t) {
        let (client, helperFD) = TestFrameClient.pair()
        supervisor.addClient(fd: helperFD)
        client.send(.hello(HostHello(protocolVersion: HostProtocolVersion.current, clientKind: "test")))
        guard case .helloAck? = await client.next() else { throw CancellationError() }
        let id = UUID()
        client.send(.create(HostCreate(sessionID: id, spec: spec(script))))
        guard case .created(_, let pid, _)? = await client.next() else { throw CancellationError() }
        #expect(await client.output(of: id, containing: "ready") != nil)
        return (client, id, pid)
    }

    @Test func closeHangsUpAndReapsTheShell() async throws {
        let events = AsyncMailbox<HostSupervisor.Event>()
        let scheduler = ManualHostScheduler()
        let supervisor = makeSupervisor(events: events, scheduler: scheduler)
        let (client, id, pid) = try await start("echo ready; exec cat", supervisor: supervisor)
        client.send(.close(sessionID: id))
        guard case .reaped(_, let status)? = await events.next(where: { if case .reaped = $0 { true } else { false } }) else {
            Issue.record("not reaped")
            return
        }
        SpawnedProcessRegistry.markReaped(pid)
        #expect(status == 128 + SIGHUP)
        #expect(await events.next(where: { $0 == .dropped(id) }) != nil)
        #expect(await events.next(where: { $0 == .terminationFinished(pgid: pid) }) != nil)
        #expect(supervisor.sessionInfos.isEmpty)
        #expect(waitpid(pid, nil, WNOHANG) == -1 && errno == ECHILD, "already reaped, no zombie")
        client.close()
    }

    /// The decisions' acceptance test: a shell that ignores SIGHUP and SIGTERM
    /// still ends reaped, driven by the injected clock.
    @Test func escalationReapsAShellThatIgnoresHangupAndTerm() async throws {
        let events = AsyncMailbox<HostSupervisor.Event>()
        let scheduler = ManualHostScheduler()
        let supervisor = makeSupervisor(events: events, scheduler: scheduler)
        let folder = TestTemporaryDirectory.directory("escalation")
        let lifeline = ChildLifeline(at: folder.appending(path: "lifeline").path)
        defer {
            lifeline.release()
            try? FileManager.default.removeItem(at: folder)
        }
        let (client, id, pid) = try await start("trap '' HUP TERM; \(lifeline.attach); echo ready; \(ChildLifeline.hold)", supervisor: supervisor)
        client.send(.close(sessionID: id))
        #expect(await events.next(where: { $0 == .signalled(pgid: pid, signal: SIGHUP) }) != nil)
        scheduler.advance(by: 2)
        #expect(await events.next(where: { $0 == .signalled(pgid: pid, signal: SIGTERM) }) != nil)
        // Still running: both were ignored.
        #expect(supervisor.sessionInfos.first?.state == .closing)
        scheduler.advance(by: 2)
        #expect(await events.next(where: { $0 == .signalled(pgid: pid, signal: SIGKILL) }) != nil)
        guard case .reaped(_, let status)? = await events.next(where: { if case .reaped = $0 { true } else { false } }) else {
            Issue.record("not reaped")
            return
        }
        SpawnedProcessRegistry.markReaped(pid)
        #expect(status == 128 + SIGKILL)
        #expect(await events.next(where: { $0 == .dropped(id) }) != nil)
        #expect(supervisor.sessionInfos.isEmpty)
        #expect(waitpid(pid, nil, WNOHANG) == -1 && errno == ECHILD, "already reaped, no zombie")
        client.close()
    }

    @Test func shellExitIsReportedWithItsStatus() async throws {
        let events = AsyncMailbox<HostSupervisor.Event>()
        let supervisor = makeSupervisor(events: events, scheduler: ManualHostScheduler())
        let (client, id, pid) = try await start("echo ready; read x; echo bye; exit 4", supervisor: supervisor)
        client.send(.input(sessionID: id, Data("go\r".utf8)))
        guard case .exited(let exited)? = await client.next(where: { if case .exited = $0 { true } else { false } }) else {
            Issue.record("no exited frame")
            return
        }
        SpawnedProcessRegistry.markReaped(pid)
        #expect(exited.status == 4)
        #expect(supervisor.sessionInfos.first?.state == .exited(status: 4))
        client.close()
    }
}
