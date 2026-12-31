// RemoteDataTestFakes.swift

@testable import BattyKit
@testable import BattySystemSupport
import BelfryProtocol
import Foundation

/// A synchronous `RemoteDataSubscribing`: records every subscribe and hands
/// back a `FakeRemoteSubscription` the test drives with `send`.
@MainActor
final class FakeRemoteData: RemoteDataSubscribing {
    struct Subscribe: Equatable {
        var server: RemoteServerRef
        var open: DataOpen
        var paused: Bool
    }

    var gateOpen = true
    private(set) var subscribes: [Subscribe] = []
    private(set) var subscriptions: [FakeRemoteSubscription] = []
    /// Called with each new subscription before `subscribe` returns.
    var onSubscribe: ((FakeRemoteSubscription) -> Void)?

    init(gateOpen: Bool = true) {
        self.gateOpen = gateOpen
    }

    func subscribe(server: RemoteServerRef, open: DataOpen, paused: Bool,
                   onEvent: @escaping @MainActor (RemoteDataEvent) -> Void) -> (any RemoteDataSubscription)? {
        guard gateOpen else { return nil }
        subscribes.append(Subscribe(server: server, open: open, paused: paused))
        let subscription = FakeRemoteSubscription(open: open, onEvent: onEvent)
        subscriptions.append(subscription)
        onSubscribe?(subscription)
        return subscription
    }

    /// The latest subscription opened for `service`.
    func subscription(service: String) -> FakeRemoteSubscription? {
        subscriptions.last { $0.open.service == service }
    }

    func subscribes(service: String) -> [Subscribe] {
        subscribes.filter { $0.open.service == service }
    }
}

@MainActor
final class FakeRemoteSubscription: RemoteDataSubscription {
    let open: DataOpen
    private(set) var pausedValues: [Bool] = []
    private(set) var cancelCount = 0
    private(set) var requests: [DataRequest] = []
    /// Answers each request; with none, every request answers `.null`.
    var respond: ((DataRequest) throws(RemoteTerminalError) -> JSONValue)?
    private var onEvent: (@MainActor (RemoteDataEvent) -> Void)?

    init(open: DataOpen, onEvent: @escaping @MainActor (RemoteDataEvent) -> Void) {
        self.open = open
        self.onEvent = onEvent
    }

    func setPaused(_ paused: Bool) {
        pausedValues.append(paused)
    }

    func cancel() {
        cancelCount += 1
        onEvent = nil
    }

    /// While set, each request waits for `answerHeld(at:with:)`.
    var holdsRequests = false
    private var held: [CheckedContinuation<Result<JSONValue, RemoteTerminalError>, Never>?] = []
    private var heldWaiters: [(count: Int, once: ResumeOnce<Bool>)] = []
    private let heldProgress = HeldRequestProgress()

    /// Requests held so far, answered or not.
    var heldRequestCount: Int { held.count }

    func request(_ request: DataRequest) async throws(RemoteTerminalError) -> JSONValue {
        requests.append(request)
        if holdsRequests {
            let result = await withCheckedContinuation { continuation in
                held.append(continuation)
                heldProgress.set(held.count)
                let ready = heldWaiters.filter { $0.count <= held.count }
                heldWaiters.removeAll { $0.count <= held.count }
                ready.forEach { $0.once.resume(true) }
            }
            return try result.get()
        }
        guard let respond else { return .null }
        return try respond(request)
    }

    func answerHeld(at index: Int, with result: Result<JSONValue, RemoteTerminalError>) {
        guard held.indices.contains(index), let continuation = held[index] else { return }
        held[index] = nil
        continuation.resume(returning: result)
    }

    /// Returns once `count` requests have been held; false if the hang guard
    /// expired first.
    func waitForHeldRequests(_ count: Int, bound: TimeInterval = TestBounds.hangGuard) async -> Bool {
        if held.count >= count { return true }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let once = ResumeOnce(continuation)
            let progress = heldProgress
            let progressGuard = MainQueueProgressGuard(bound: bound, progress: { progress.value }) { _ in
                once.resume(false)
            }
            once.setOnResumed { progressGuard.cancel() }
            heldWaiters.append((count, once))
            progressGuard.arm()
        }
    }

    /// Delivers `event` now, unless cancelled.
    func send(_ event: RemoteDataEvent) {
        onEvent?(event)
    }
}

nonisolated final class HeldRequestProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int { lock.withLock { count } }

    func set(_ value: Int) {
        lock.withLock { count = value }
    }
}

nonisolated enum RemoteDataFixtures {
    static let server = RemoteServerRef(pin: "aa11bb22cc33dd44", name: "cameron")

    static func error(_ kind: RemoteErrorKind, category: RemoteErrorCategory = .retryable, remedy: RemoteErrorRemedy = .none) -> RemoteTerminalError {
        RemoteTerminalError(kind: kind, category: category, message: "\(kind.rawValue) message", remedy: remedy)
    }

    static let macSnapshot = HostSnapshot(
        cpu: .init(coreCount: 4, aggregatePercent: 25, perCorePercent: [10, 20, 30, 40]),
        memory: .init(totalBytes: 16_000, usedBytes: 9_000, freeBytes: 7_000, activeBytes: 4_000, wiredBytes: 3_000,
                      compressedBytes: 2_000),
        pressure: .warn,
        load: .init(one: 1.5, five: 1.25, fifteen: 1),
        thermal: .init(state: .fair),
        uptimeSeconds: 3_600,
        sampledAt: Date(timeIntervalSince1970: 1_850_000_000)
    )

    static func json(_ snapshot: HostSnapshot) throws -> Data {
        try BelfryJSON.encoder().encode(snapshot)
    }

    private static let startedAt = Date(timeIntervalSince1970: 1_849_000_000)

    /// One row with every field, one without CPU, one with only pid and name.
    static let macProcessList = ProcessListSnapshot(
        processes: [
            ProcessListRow(pid: 10, name: "Xcode", path: "/Applications/Xcode.app/Contents/MacOS/Xcode", cpuPercent: 12.5,
                           memoryBytes: 2_000, startedAt: startedAt),
            ProcessListRow(pid: 20, name: "zsh", path: "/bin/zsh", memoryBytes: 500, startedAt: startedAt),
            ProcessListRow(pid: 5, name: "launchd", startedAt: startedAt),
        ],
        totalCount: 3,
        sampledAt: Date(timeIntervalSince1970: 1_850_000_001)
    )

    /// No CPU or memory in any row.
    static let linuxProcessList = ProcessListSnapshot(
        processes: [
            ProcessListRow(pid: 300, name: "sshd", path: "/proc/300/exe", startedAt: startedAt),
            ProcessListRow(pid: 12, name: "bash", path: "/proc/12/exe", startedAt: startedAt),
            ProcessListRow(pid: 77, name: "belfry", path: "/proc/77/exe", startedAt: startedAt),
        ],
        totalCount: 3,
        sampledAt: Date(timeIntervalSince1970: 1_850_000_001)
    )

    static func cappedProcessList(shown: Int, total: Int) -> ProcessListSnapshot {
        ProcessListSnapshot(
            processes: (0..<shown).map { ProcessListRow(pid: Int32($0 + 1), name: "p\($0)", memoryBytes: UInt64($0), startedAt: startedAt) },
            totalCount: total,
            sampledAt: Date(timeIntervalSince1970: 1_850_000_001)
        )
    }

    static func json(_ list: ProcessListSnapshot) throws -> Data {
        try BelfryJSON.encoder().encode(list)
    }

    static func json<T: Encodable>(encoding value: T) throws -> Data {
        try BelfryJSON.encoder().encode(value)
    }

    static let processSampledAt = Date(timeIntervalSince1970: 1_850_000_100)

    static func processDetail(pid: Int32 = 42, name: String = "node", memoryMetric: ProcessMemoryMetric = .physFootprint,
                              commandLine: String? = "node server.js", commandLineTruncated: Bool? = nil,
                              workingDirectory: String? = nil) -> ProcessDetail {
        ProcessDetail(pid: pid, name: name, path: "/usr/local/bin/\(name)", cpuPercent: 12.5, memoryBytes: 4_000,
                      startedAt: startedAt, commandLine: commandLine, commandLineTruncated: commandLineTruncated,
                      memoryMetric: memoryMetric, residentBytes: 8_000, threadCount: 7, openFileCount: 21,
                      workingDirectory: workingDirectory)
    }

    /// A Linux server's reading: PSS, no path, threads or open-file count.
    static let linuxProcessDetail = ProcessDetail(pid: 300, name: "python3", cpuPercent: nil, memoryBytes: 2_048,
                                                  startedAt: startedAt, commandLine: "python3 -m http.server",
                                                  memoryMetric: .pss, residentBytes: 4_096)

    static func processSnapshot(_ runState: ProcessRunState, pid: Int32? = 42, process: ProcessDetail? = nil,
                                lastSeenAt: Date? = nil, sampledAt: Date = processSampledAt) -> BelfryProtocol.ProcessSnapshot {
        BelfryProtocol.ProcessSnapshot(runState: runState, pid: pid, process: process, lastSeenAt: lastSeenAt, sampledAt: sampledAt)
    }

    static func json(_ update: GitStatusUpdate) throws -> Data {
        try BelfryJSON.encoder().encode(update)
    }

    static let scannedAt = Date(timeIntervalSince1970: 1_850_000_000)

    static func statusFixture(
        toplevel: String = "/Users/b/Developer/Batty",
        branch: String? = "main",
        staged: GitStatusList = GitStatusList(entries: [GitStatusEntry(path: "a.txt", kind: .modified)]),
        worktrees: [GitWorktree] = []
    ) -> GitRepositoryStatus {
        GitRepositoryStatus(repoName: (toplevel as NSString).lastPathComponent, toplevel: toplevel, branch: branch,
                            staged: staged, worktrees: worktrees, scannedAt: scannedAt)
    }
}
