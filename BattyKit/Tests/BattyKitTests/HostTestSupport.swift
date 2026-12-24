// HostTestSupport.swift

import BattyHostCore
import Darwin
import Foundation
import HostProtocol

/// A queue of values that tests await one at a time. Producers call `put`
/// from any thread; `next` resumes as soon as a value is there. The bound is
/// a hang guard only: a `MainQueueProgressGuard`, which keeps waiting while
/// the main queue is backlogged. A mailbox has one consumer at a time: a
/// second concurrent `next` replaces the first waiter, which then gets `nil`
/// at its bound.
nonisolated final class AsyncMailbox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []
    private var waiter: (id: UUID, resume: (T?) -> Void)?
    private var puts = 0
    private let progressGuard: ProgressGuardScheduler

    init(progressGuard: ProgressGuardScheduler = .live) {
        self.progressGuard = progressGuard
    }

    func put(_ item: T) {
        lock.lock()
        puts += 1
        if let waiter {
            self.waiter = nil
            lock.unlock()
            waiter.resume(item)
            return
        }
        items.append(item)
        lock.unlock()
    }

    var buffered: [T] {
        lock.withLock { items }
    }

    func next(bound: TimeInterval = TestBounds.hangGuard) async -> T? {
        await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            let once = ResumeOnce(continuation)
            let id = UUID()
            let hangGuard = MainQueueProgressGuard(
                bound: bound,
                scheduler: progressGuard,
                progress: { [weak self] in
                    guard let self else { return 0 }
                    return lock.withLock { puts }
                },
                onExpire: { [weak self] _ in
                    guard let self else { return }
                    let mine = lock.withLock { () -> Bool in
                        guard waiter?.id == id else { return false }
                        waiter = nil
                        return true
                    }
                    if mine { once.resume(nil) }
                }
            )
            once.setOnResumed { hangGuard.cancel() }
            lock.lock()
            if !items.isEmpty {
                let item = items.removeFirst()
                lock.unlock()
                once.resume(item)
                return
            }
            waiter = (id, { once.resume($0) })
            lock.unlock()
            hangGuard.arm()
        }
    }

    /// Skips values until one matches.
    func next(where predicate: @Sendable (T) -> Bool) async -> T? {
        while let item = await next() {
            if predicate(item) { return item }
        }
        return nil
    }
}

/// Stands in for `forkpty`: each "master" is one end of a socket pair and
/// the test holds the other end, playing the shell.
nonisolated final class FakePTYSpawner: PTYSpawner, @unchecked Sendable {
    struct Spawned {
        var spec: SpawnSpec
        var pid: pid_t
        var shellFD: Int32
        var masterFD: Int32
        var xpixel: UInt16
        var ypixel: UInt16
    }

    private let lock = NSLock()
    private var nextPID: pid_t = 90_001
    private(set) var spawned: [Spawned] = []
    var failWith: Int32?
    /// Off leaves both ends unprotected, so a test can prove the code
    /// under test protects the master itself.
    var suppressesSIGPIPE = true

    func spawn(_ spec: SpawnSpec, xpixel: UInt16, ypixel: UInt16) throws -> SpawnedChild {
        if let failWith { throw PTYSpawnError(errno: failWith) }
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw PTYSpawnError(errno: errno) }
        if suppressesSIGPIPE { for fd in fds { SIGPIPESuppression.apply(to: fd) } }
        return lock.withLock {
            let pid = nextPID
            nextPID += 1
            spawned.append(Spawned(spec: spec, pid: pid, shellFD: fds[1], masterFD: fds[0], xpixel: xpixel, ypixel: ypixel))
            return SpawnedChild(masterFD: fds[0], pid: pid)
        }
    }

    func shell(_ index: Int) -> Spawned? {
        lock.withLock { index < spawned.count ? spawned[index] : nil }
    }

    func closeAll() {
        lock.withLock { spawned.forEach { Darwin.close($0.shellFD) } }
    }
}

/// Exits happen when the test says so.
nonisolated final class FakeChildWatcher: ChildWatching, @unchecked Sendable {
    private let lock = NSLock()
    private var watchers: [pid_t: (DispatchQueue, @Sendable (Int32) -> Void)] = [:]

    func watch(pid: pid_t, queue: DispatchQueue, onExit: @escaping @Sendable (Int32) -> Void) -> HostScheduledWork {
        lock.withLock { watchers[pid] = (queue, onExit) }
        return HostScheduledWork()
    }

    func exit(_ pid: pid_t, status: Int32) {
        guard let (queue, onExit) = lock.withLock({ watchers.removeValue(forKey: pid) }) else { return }
        queue.async { onExit(status) }
    }
}

/// Time passes only when `advance` is called; due work is queued on its
/// queue in deadline order.
nonisolated final class ManualHostScheduler: HostScheduling, @unchecked Sendable {
    private struct Item {
        var deadline: TimeInterval
        var queue: DispatchQueue
        var handle: HostScheduledWork
        var work: @Sendable () -> Void
    }

    private let lock = NSLock()
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private var elapsed: TimeInterval = 0
    /// How far `now` moved without `uptime`.
    private var clockOffset: TimeInterval = 0
    private var items: [Item] = []

    var now: Date {
        lock.withLock { start.addingTimeInterval(elapsed + clockOffset) }
    }

    var uptime: Duration {
        lock.withLock { .seconds(elapsed) }
    }

    /// The Mac sleeps: the clock goes on, `uptime` and the timers don't.
    func sleepMac(for seconds: TimeInterval) {
        moveClock(by: seconds)
    }

    /// Someone sets the clock, forward or back.
    func moveClock(by seconds: TimeInterval) {
        lock.withLock { clockOffset += seconds }
    }

    func schedule(after seconds: TimeInterval, on queue: DispatchQueue, _ work: @escaping @Sendable () -> Void) -> HostScheduledWork {
        let handle = HostScheduledWork()
        lock.withLock { items.append(Item(deadline: elapsed + seconds, queue: queue, handle: handle, work: work)) }
        return handle
    }

    var pendingCount: Int {
        lock.withLock { items.filter { !$0.handle.isCancelled }.count }
    }

    func advance(by seconds: TimeInterval) {
        let due: [Item] = lock.withLock {
            elapsed += seconds
            let due = items.filter { $0.deadline <= elapsed }.sorted { $0.deadline < $1.deadline }
            items.removeAll { $0.deadline <= elapsed }
            return due
        }
        for item in due where !item.handle.isCancelled {
            item.queue.async {
                guard !item.handle.isCancelled else { return }
                item.work()
            }
        }
    }
}

/// Records group signals; a group is "alive" until the test says otherwise.
nonisolated final class FakeGroupSignals: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var sent: [(pgid: pid_t, signal: Int32)] = []
    private var gone: Set<pid_t> = []

    func send(_ pgid: pid_t, _ signal: Int32) -> Int32 {
        lock.withLock {
            if signal == 0 { return gone.contains(pgid) ? ESRCH : 0 }
            sent.append((pgid, signal))
            return gone.contains(pgid) ? ESRCH : 0
        }
    }

    func markGone(_ pgid: pid_t) {
        lock.withLock { _ = gone.insert(pgid) }
    }

    func signals(to pgid: pid_t) -> [Int32] {
        lock.withLock { sent.filter { $0.pgid == pgid }.map(\.signal) }
    }
}

/// The app's side of a socket pair to the supervisor, speaking frames.
nonisolated final class TestFrameClient: @unchecked Sendable {
    let fd: Int32
    let messages = AsyncMailbox<HostMessage?>()
    private let queue = DispatchQueue(label: "TestFrameClient")
    private var decoder = HostFrameDecoder()
    private var source: DispatchSourceRead?
    private var paused = false

    init(fd: Int32) {
        self.fd = fd
        SIGPIPESuppression.apply(to: fd)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.readAvailable() }
        source.setCancelHandler { Darwin.close(fd) }
        self.source = source
        source.resume()
    }

    /// Returns the supervisor's end.
    static func pair() -> (client: TestFrameClient, helperFD: Int32) {
        var fds: [Int32] = [-1, -1]
        precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        SIGPIPESuppression.apply(to: fds[1])
        return (TestFrameClient(fd: fds[0]), fds[1])
    }

    func send(_ message: HostMessage) {
        sendRaw(message.encoded())
    }

    func sendRaw(_ data: Data) {
        data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                if written <= 0 { return }
                offset += written
            }
        }
    }

    func pauseReading() {
        queue.sync {
            guard !paused else { return }
            paused = true
            source?.suspend()
        }
    }

    func resumeReading() {
        queue.sync {
            guard paused else { return }
            paused = false
            source?.resume()
        }
    }

    func close() {
        queue.sync {
            if paused {
                paused = false
                source?.resume()
            }
            source?.cancel()
            source = nil
        }
    }

    func next() async -> HostMessage? {
        await messages.next() ?? nil
    }

    func next(where predicate: @Sendable (HostMessage) -> Bool) async -> HostMessage? {
        while let message = await next() {
            if predicate(message) { return message }
        }
        return nil
    }

    /// Output bytes for `id` until `marker` shows up in them.
    func output(of id: UUID, containing marker: String) async -> String? {
        var collected = Data()
        while let message = await next() {
            switch message {
            case .output(let sid, let bytes) where sid == id, .snapshot(let sid, let bytes) where sid == id:
                collected.append(bytes)
                let text = String(decoding: collected, as: UTF8.self)
                if text.contains(marker) { return text }
            default:
                continue
            }
        }
        return nil
    }

    private func readAvailable() {
        var buffer = [UInt8](repeating: 0, count: 65536)
        let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        if count < 0, errno == EAGAIN || errno == EINTR { return }
        guard count > 0 else {
            source?.cancel()
            source = nil
            messages.put(nil)
            return
        }
        guard let frames = try? decoder.append(Data(buffer[0..<count])) else {
            messages.put(nil)
            return
        }
        for frame in frames {
            messages.put(try? HostMessage(frame: frame))
        }
    }
}

/// Reads from a fake shell's end of its "PTY" as events.
nonisolated enum FakeShellReader {
    static func read(fd: Int32, until marker: String) async -> String? {
        await awaitBoundedValue {
            await withCheckedContinuation { (continuation: CheckedContinuation<String, Never>) in
                let once = ResumeOnce(continuation)
                let queue = DispatchQueue(label: "FakeShellReader")
                let collected = LockedData()
                let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
                source.setEventHandler {
                    var buffer = [UInt8](repeating: 0, count: 4096)
                    let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, 4096) }
                    if count > 0 { collected.append(Data(buffer[0..<count])) }
                    let text = String(decoding: collected.value, as: UTF8.self)
                    if text.contains(marker) || count == 0 {
                        source.cancel()
                        once.resume(text)
                    }
                }
                source.resume()
            }
        }
    }

    static func write(fd: Int32, _ text: String) {
        let data = Data(text.utf8)
        _ = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
    }
}

/// A supervisor wired to fakes, plus the events it reports.
nonisolated final class SupervisorHarness: @unchecked Sendable {
    let spawner = FakePTYSpawner()
    let watcher = FakeChildWatcher()
    let scheduler = ManualHostScheduler()
    let signals = FakeGroupSignals()
    let events = AsyncMailbox<HostSupervisor.Event>()
    let exits = AsyncMailbox<Void>()
    let sizes = AsyncMailbox<(cols: UInt16, rows: UInt16)>()
    let supervisor: HostSupervisor

    init(configure: (inout HostSupervisor.Configuration) -> Void = { _ in }, foregroundGroup: @escaping @Sendable (Int32) -> pid_t = { _ in -1 }, sizeOfAMaster: (cols: UInt16, rows: UInt16)? = nil) {
        var configuration = HostSupervisor.Configuration()
        configuration.helperPID = 4242
        configure(&configuration)
        let signals = signals
        let exits = exits
        let sizes = sizes
        let events = events
        supervisor = HostSupervisor(
            configuration: configuration,
            dependencies: HostSupervisorDependencies(
                spawner: spawner,
                scheduler: scheduler,
                childWatcher: watcher,
                signalGroup: { signals.send($0, $1) },
                setSize: { _, cols, rows, _, _ in
                    sizes.put((cols, rows))
                    return 0
                },
                exitProcess: { exits.put(()) },
                foregroundGroup: foregroundGroup,
                getSize: { _ in sizeOfAMaster }
            ),
            observer: { events.put($0) }
        )
    }

    deinit {
        spawner.closeAll()
    }

    /// A client that has said hello and got its ack.
    func connectedClient(version: Int = HostProtocolVersion.current) async -> TestFrameClient? {
        let (client, helperFD) = TestFrameClient.pair()
        supervisor.addClient(fd: helperFD)
        client.send(.hello(HostHello(protocolVersion: version, clientKind: "test")))
        guard case .helloAck = await client.next() else { return nil }
        return client
    }

    static func spec(_ cols: UInt16 = 80, _ rows: UInt16 = 24) -> SpawnSpec {
        SpawnSpec(path: "/bin/zsh", argv: ["-zsh"], env: ["TERM": "xterm-ghostty"], cwd: "/", cols: cols, rows: rows)
    }

    /// Creates a Terminal Session and waits for `created`.
    func create(_ id: UUID = UUID(), on client: TestFrameClient) async -> (id: UUID, pid: pid_t)? {
        client.send(.create(HostCreate(sessionID: id, spec: Self.spec())))
        guard case .created(let sid, let pid, _)? = await client.next(where: { if case .created = $0 { true } else { false } }) else { return nil }
        return (sid, pid)
    }

    func event(_ predicate: @Sendable (HostSupervisor.Event) -> Bool) async -> HostSupervisor.Event? {
        await events.next(where: predicate)
    }
}
