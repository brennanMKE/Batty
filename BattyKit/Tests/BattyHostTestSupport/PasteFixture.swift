// PasteFixture.swift

@testable import BattyHostTerminals
@testable import BattySystemSupport
import BattyHostCore
import Darwin
import Foundation
import HostProtocol
import PTYShim

/// Generated text to paste, and a real shell that reads it when told to.
nonisolated enum PasteFixture {
    /// Numbered lines, so a cut or a swap shows.
    static func text(bytes: Int) -> Data {
        var data = Data(capacity: bytes + 64)
        var line = 0
        while data.count < bytes {
            data.append(Data("line \(line) of the pasted text, é日\n".utf8))
            line += 1
        }
        return data
    }

    static func bracketed(_ text: Data) -> Data {
        BracketedPasteScanner.start + text + BracketedPasteScanner.end
    }

    static func chunks(_ data: Data, size: Int = HostFrame.maxDataChunk) -> [Data] {
        stride(from: 0, to: data.count, by: size).map { data.subdata(in: $0..<min($0 + size, data.count)) }
    }
}

/// `/bin/sh` in raw mode: it says "ready", waits for `go()`, then runs `then`.
nonisolated final class PasteReader: @unchecked Sendable {
    let directory: URL
    private let fifo: Int32
    private var output: String { directory.appending(path: "out").path }

    init() throws {
        directory = TestTemporaryDirectory.directory("paste")
        let path = directory.appending(path: "go").path
        guard mkfifo(path, 0o600) == 0 else { throw POSIXError(.EIO) }
        // Read-write, so neither this open nor the write waits for the shell.
        fifo = open(path, O_RDWR | O_CLOEXEC)
    }

    deinit {
        close(fifo)
        try? FileManager.default.removeItem(at: directory)
    }

    func spec(then: String) -> SpawnSpec {
        let script = "stty raw -echo; printf ready; read _ < '\(directory.path)/go'; \(then)"
        return SpawnSpec(path: "/bin/sh", argv: ["sh", "-c", script], env: ["PATH": "/usr/bin:/bin"], cwd: "/", cols: 80, rows: 24)
    }

    /// Reads exactly `count` bytes into a file, then says "done".
    func reading(_ count: Int, then: String = "exit 0") -> SpawnSpec {
        spec(then: "head -c \(count) > '\(output)'; printf done; \(then)")
    }

    func go() {
        _ = write(fifo, "\n", 1)
    }

    var received: Data? {
        FileManager.default.contents(atPath: output)
    }
}

/// A supervisor with real PTYs, reaping and signals, and a client.
nonisolated struct PasteRig {
    let events = AsyncMailbox<HostSupervisor.Event>()
    let supervisor: HostSupervisor

    init(watcher: any ChildWatching = ProcessChildWatcher()) {
        let events = events
        supervisor = HostSupervisor(
            dependencies: HostSupervisorDependencies(
                spawner: HostSupervisorProcessFixtures.AuditedSpawner(),
                scheduler: ManualHostScheduler(),
                childWatcher: watcher,
                signalGroup: { pgid, signal in
                    signal == 0 ? (killpg(pgid, 0) == 0 ? 0 : errno) : ProcessSignal.send(signal, toGroup: pgid)
                },
                setSize: { fd, cols, rows, x, y in batty_pty_set_size(fd, cols, rows, x, y) },
                exitProcess: {}
            ),
            observer: { events.put($0) }
        )
    }

    func client() async throws -> TestFrameClient {
        let (client, helperFD) = TestFrameClient.pair()
        supervisor.addClient(fd: helperFD)
        client.send(.hello(HostHello(protocolVersion: HostProtocolVersion.current, clientKind: "test")))
        guard case .helloAck? = await client.next() else { throw CancellationError() }
        return client
    }

    /// Starts `spec` and waits for "ready".
    func start(_ spec: SpawnSpec, on client: TestFrameClient) async throws -> (id: UUID, pid: pid_t) {
        let id = UUID()
        client.send(.create(HostCreate(sessionID: id, spec: spec)))
        guard case .created(_, let pid, _)? = await client.next(where: { if case .created = $0 { true } else { false } }),
              await client.output(of: id, containing: "ready") != nil else { throw CancellationError() }
        return (id, pid)
    }

    func reaped(_ id: UUID, _ pid: pid_t) async -> Int32? {
        guard case .reaped(_, let status)? = await events.next(where: { if case .reaped(id, _) = $0 { true } else { false } }) else { return nil }
        SpawnedProcessRegistry.markReaped(pid)
        return status
    }
}

nonisolated extension TestFrameClient {
    /// As the app sends it: in frames.
    func sendInput(_ data: Data, to id: UUID) {
        for chunk in PasteFixture.chunks(data) { send(.input(sessionID: id, chunk)) }
    }

    /// Returns once the helper has handled everything sent so far, with the
    /// errors it answered with.
    func settle() async -> [HostErrorReply] {
        send(.listSessions)
        var errors: [HostErrorReply] = []
        while let message = await next() {
            if case .error(let error) = message { errors.append(error) }
            if case .sessions = message { return errors }
        }
        return errors
    }
}

nonisolated extension HostMessage {
    /// Without the input stream's id, which the client makes up.
    var withoutStream: HostMessage {
        if case .attach(let id, _) = self { .attach(sessionID: id) } else { self }
    }

    var inputStream: HostInputStream? {
        switch self {
        case .attach(_, let stream): stream
        case .create(let create): create.inputStream
        default: nil
        }
    }
}
