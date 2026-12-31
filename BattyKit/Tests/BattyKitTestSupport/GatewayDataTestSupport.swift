// GatewayDataTestSupport.swift

@testable import BattyHostTestSupport
@testable import BattyKit
import BattyGatewayCore
import BelfryClient
import BelfryIdentity
import BelfryProtocol
import BelfryServer
import Foundation
import GatewayProtocol

nonisolated extension TestClock: GatewayClock {}

/// A scripted data connection: hands out a `FakeBelfryDataSubscription` per
/// open, refuses opens on request, and ends when the test says.
nonisolated final class FakeBelfryDataLink: BelfryDataLinking, @unchecked Sendable {
    let epoch: String
    let limits: DataLimits
    /// Each subscription opened, in order.
    let opens = AsyncMailbox<FakeBelfryDataSubscription>()
    let closed = AsyncMailbox<Bool>()
    let pinger = FakePinger()
    private let lock = NSLock()
    private var refusals: [DataError] = []
    private var serviceRefusals: [String: DataError] = [:]
    /// Services the `hello` doesn't offer, as with a missing device permission.
    private var withheld: Set<String> = []
    private var endedValue: BelfryDataConnectionEnd?
    private var endWaiters: [CheckedContinuation<BelfryDataConnectionEnd, Never>] = []
    private var heldOpen: TestTeardownReapGate?
    private var subscriptions: [FakeBelfryDataSubscription] = []
    private var openCount = 0
    private var attemptCount = 0

    init(epoch: String = "e1", limits: DataLimits = .standard) {
        self.epoch = epoch
        self.limits = limits
    }

    func ping() async throws { try await pinger.ping() }

    var isClosed: Bool { lock.withLock { endedValue == .closed } }
    var openedCount: Int { lock.withLock { openCount } }
    /// Every open asked of this connection, refused ones included.
    var openAttemptCount: Int { lock.withLock { attemptCount } }

    /// The next open is refused with `error`.
    func refuse(next error: DataError) {
        lock.withLock { refusals.append(error) }
    }

    /// The next open waits at `gate` before it is answered.
    func holdNextOpen(at gate: TestTeardownReapGate) {
        lock.withLock { heldOpen = gate }
    }

    /// Every open of `service` is refused with `error`. A `notPermitted`
    /// refusal also withholds `service` from the `hello`, as Belfry does for a
    /// missing device permission.
    func refuse(service: String, with error: DataError) {
        lock.withLock {
            serviceRefusals[service] = error
            if error.code == .notPermitted { withheld.insert(service) }
        }
    }

    func offers(_ open: DataOpen) -> Bool {
        lock.withLock { !withheld.contains(open.service) }
    }

    func open(_ open: DataOpen) async throws -> any BelfryDataSubscribing {
        let gate = lock.withLock { () -> TestTeardownReapGate? in
            defer { heldOpen = nil }
            return heldOpen
        }
        await gate?.waitUntilOpen()
        let (refusal, end) = lock.withLock { () -> (DataError?, BelfryDataConnectionEnd?) in
            attemptCount += 1
            if let end = endedValue { return (nil, end) }
            if let refusal = serviceRefusals[open.service] { return (refusal, nil) }
            return (refusals.isEmpty ? nil : refusals.removeFirst(), nil)
        }
        if let end { throw BelfryDataError.disconnected(end) }
        if let refusal { throw BelfryDataError.refused(refusal) }
        let subscription = FakeBelfryDataSubscription(open: open, epoch: epoch)
        lock.withLock {
            openCount += 1
            subscriptions.append(subscription)
        }
        opens.put(subscription)
        return subscription
    }

    func ended() async -> BelfryDataConnectionEnd {
        await withCheckedContinuation { continuation in
            let end = lock.withLock { () -> BelfryDataConnectionEnd? in
                if let endedValue { return endedValue }
                endWaiters.append(continuation)
                return nil
            }
            if let end { continuation.resume(returning: end) }
        }
    }

    /// Ends the connection: its subscriptions throw `.disconnected(end)`.
    func end(_ end: BelfryDataConnectionEnd) {
        let (waiters, subscriptions) = lock.withLock { () -> ([CheckedContinuation<BelfryDataConnectionEnd, Never>], [FakeBelfryDataSubscription]) in
            guard endedValue == nil else { return ([], []) }
            endedValue = end
            let waiters = endWaiters
            endWaiters.removeAll()
            return (waiters, self.subscriptions)
        }
        subscriptions.forEach { $0.finish(throwing: BelfryDataError.disconnected(end)) }
        waiters.forEach { $0.resume(returning: end) }
    }

    func close() {
        closed.put(true)
        end(.closed)
    }
}

/// A scripted subscription. `yield` queues updates the gateway's pump takes
/// one at a time; pause, resume and close are counted.
nonisolated final class FakeBelfryDataSubscription: BelfryDataSubscribing, @unchecked Sendable {
    private enum Item: Sendable {
        case update(BelfryDataUpdate<Data>)
        case finish
        case fail(any Error)
    }

    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var pulls = 0
        var done = false
    }

    let open: DataOpen
    let opened: DataOpened
    let epoch: String
    let updates: AsyncThrowingStream<BelfryDataUpdate<Data>, any Error>
    /// The running count of updates the pump asked for.
    let pulls = AsyncMailbox<Int>()
    let pauses = AsyncMailbox<Int>()
    let resumes = AsyncMailbox<Int>()
    let closes = AsyncMailbox<Int>()
    let requests = AsyncMailbox<DataRequest>()
    private let script = AsyncMailbox<Item>()
    private let lock = NSLock()
    private var counts = (pauses: 0, resumes: 0, closes: 0)
    private var answer: @Sendable (DataRequest) throws -> JSONValue = { $0.params ?? .null }

    init(open: DataOpen, epoch: String) {
        self.open = open
        self.epoch = epoch
        opened = DataOpened(service: open.service, version: open.version)
        let script = script
        let pulls = pulls
        let state = State()
        updates = AsyncThrowingStream(unfolding: {
            guard let n = state.lock.withLock({ state.done ? nil : { state.pulls += 1; return state.pulls }() }) else { return nil }
            pulls.put(n)
            let item = await script.next(bound: 3600)
            switch item {
            case .update(let update)?:
                return update
            case .fail(let error)?:
                state.lock.withLock { state.done = true }
                throw error
            case .finish?, nil:
                state.lock.withLock { state.done = true }
                return nil
            }
        })
    }

    var pauseCount: Int { lock.withLock { counts.pauses } }
    var resumeCount: Int { lock.withLock { counts.resumes } }
    var closeCount: Int { lock.withLock { counts.closes } }

    func snapshot(seq: UInt64, _ json: String, epoch: String? = nil) {
        script.put(.update(BelfryDataUpdate(kind: .snapshot, seq: seq, epoch: epoch ?? self.epoch, value: Data(json.utf8))))
    }

    func snapshot(seq: UInt64, data: Data) {
        script.put(.update(BelfryDataUpdate(kind: .snapshot, seq: seq, epoch: epoch, value: data)))
    }

    func events(seq: UInt64, _ json: String) {
        script.put(.update(BelfryDataUpdate(kind: .events, seq: seq, epoch: epoch, value: Data(json.utf8))))
    }

    func finish(throwing error: (any Error)? = nil) {
        script.put(error.map { .fail($0) } ?? .finish)
    }

    func answer(with body: @escaping @Sendable (DataRequest) throws -> JSONValue) {
        lock.withLock { answer = body }
    }

    func pause() async {
        pauses.put(lock.withLock { counts.pauses += 1; return counts.pauses })
    }

    func resume() async {
        resumes.put(lock.withLock { counts.resumes += 1; return counts.resumes })
    }

    func close() async {
        closes.put(lock.withLock { counts.closes += 1; return counts.closes })
        finish()
    }

    func request(_ request: DataRequest) async throws -> JSONValue {
        requests.put(request)
        return try lock.withLock { answer }(request)
    }
}

/// A `DataClock` for an in-process `DataHub`: time passes only on `advance`.
nonisolated final class TestDataClock: DataClock, @unchecked Sendable {
    private struct Sleeper {
        let id: UUID
        let deadline: Duration
        let continuation: CheckedContinuation<Void, any Error>
    }

    private let lock = NSLock()
    private var current: Duration = .zero
    private var sleepers: [Sleeper] = []

    var now: Duration { lock.withLock { current } }

    func sleep(until deadline: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                } else if deadline <= current {
                    lock.unlock()
                    continuation.resume()
                } else {
                    sleepers.append(Sleeper(id: id, deadline: deadline, continuation: continuation))
                    lock.unlock()
                }
            }
        } onCancel: {
            let sleeper = lock.withLock { () -> Sleeper? in
                guard let index = sleepers.firstIndex(where: { $0.id == id }) else { return nil }
                return sleepers.remove(at: index)
            }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }

    func advance(by duration: Duration) {
        let due = lock.withLock { () -> [Sleeper] in
            current += duration
            let due = sleepers.filter { $0.deadline <= current }
            sleepers.removeAll { $0.deadline <= current }
            return due
        }
        due.forEach { $0.continuation.resume() }
    }
}

/// A data connection served by a real `DataHub` without a network, for tests
/// that need the hub to count one or to say why it refuses one.
nonisolated final class InProcessDataConnection: Sendable {
    private final class Transport: DataTransport {
        let frames = AsyncMailbox<Data>()
        let closed = AsyncMailbox<String>()

        func send(_ data: Data) async throws { frames.put(data) }
        func close(code: UInt16, reason: String) async { closed.put("\(code) \(reason)") }
    }

    private let transport = Transport()
    private let inbound: AsyncStream<Data>.Continuation
    private let task: Task<Void, Never>

    init(_ hub: DataHub, pin: KeyPin?, devices: any PairedDeviceStore) {
        let (stream, inbound) = AsyncStream<Data>.makeStream()
        self.inbound = inbound
        let transport = transport
        task = Task { await hub.serve(transport: transport, inbound: stream, pin: pin, devices: devices) }
    }

    /// The `hello` arrived, so the hub has counted this connection.
    func isCounted() async -> Bool { await transport.frames.next() != nil }

    /// Close code and reason, as `1008 device unpaired`.
    func closed() async -> String? { await transport.closed.next() }

    /// Hangs up; once this returns true, the hub no longer counts it.
    func end() async -> Bool {
        inbound.finish()
        let task = task
        return await awaitBounded { await task.value }
    }
}

/// `counter/1`: topic `state` with params `{source, interval}` sends `{"n": k}`,
/// counting samples per source. Request `echo` returns its params. Source
/// `gone` ends with `targetEnded`.
nonisolated final class CounterDataService: DataService, @unchecked Sendable {
    let name = "counter"
    let version = 1
    private let lock = NSLock()
    private var counts: [String: Int] = [:]

    struct Params: Codable {
        var source: String
        var interval: Double
    }

    func isOffered(to caller: Caller) -> Bool {
        caller.permissions.contains(.controlOwn)
    }

    func subscribe(_ open: DataOpen, for caller: Caller) async throws(DataError) -> DataSubscriptionPlan {
        guard open.topic == "state" else { throw DataError(code: .unknownRequest, message: "no such topic") }
        guard let params = try? (open.params ?? .null).decode(Params.self) else { throw DataError(code: .badParams) }
        let source = params.source
        return DataSubscriptionPlan(opened: DataOpened(service: name, version: version), source: source,
                                    interval: .seconds(params.interval)) { [self] in
            if source == "gone" { throw DataEnded(reason: .targetEnded) }
            let n = lock.withLock { counts[source, default: 0] += 1; return counts[source, default: 0] }
            return Data("{\"n\":\(n)}".utf8)
        }
    }

    func request(_ request: DataRequest, on open: DataOpen, for caller: Caller) async throws(DataError) -> JSONValue {
        guard request.name == "echo" else { throw DataError(code: .unknownRequest) }
        return request.params ?? .null
    }

    /// Whole seconds: `JSONValue` decodes a whole number as `.int`, so the
    /// open compares equal after a trip over the wire.
    static func open(source: String, interval: Int64 = 3600) -> DataOpen {
        DataOpen(service: "counter", version: 1, topic: "state",
                 params: .object(["source": .string(source), "interval": .int(interval)]))
    }
}
