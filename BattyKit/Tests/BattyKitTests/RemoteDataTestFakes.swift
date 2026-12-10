// RemoteDataTestFakes.swift

@testable import BattyKit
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

    init(gateOpen: Bool = true) {
        self.gateOpen = gateOpen
    }

    func subscribe(server: RemoteServerRef, open: DataOpen, paused: Bool,
                   onEvent: @escaping @MainActor (RemoteDataEvent) -> Void) -> (any RemoteDataSubscription)? {
        guard gateOpen else { return nil }
        subscribes.append(Subscribe(server: server, open: open, paused: paused))
        let subscription = FakeRemoteSubscription(onEvent: onEvent)
        subscriptions.append(subscription)
        return subscription
    }
}

@MainActor
final class FakeRemoteSubscription: RemoteDataSubscription {
    private(set) var pausedValues: [Bool] = []
    private(set) var cancelCount = 0
    private(set) var requests: [DataRequest] = []
    /// Answers each request; with none, every request answers `.null`.
    var respond: ((DataRequest) throws(RemoteTerminalError) -> JSONValue)?
    private var onEvent: (@MainActor (RemoteDataEvent) -> Void)?

    init(onEvent: @escaping @MainActor (RemoteDataEvent) -> Void) {
        self.onEvent = onEvent
    }

    func setPaused(_ paused: Bool) {
        pausedValues.append(paused)
    }

    func cancel() {
        cancelCount += 1
        onEvent = nil
    }

    func request(_ request: DataRequest) async throws(RemoteTerminalError) -> JSONValue {
        requests.append(request)
        guard let respond else { return .null }
        return try respond(request)
    }

    /// Delivers `event` now, unless cancelled.
    func send(_ event: RemoteDataEvent) {
        onEvent?(event)
    }
}

nonisolated enum RemoteDataFixtures {
    static let server = RemoteServerRef(pin: "aa11bb22cc33dd44", name: "cameron")

    static func error(_ kind: RemoteErrorKind, remedy: RemoteErrorRemedy = .none) -> RemoteTerminalError {
        RemoteTerminalError(kind: kind, category: .retryable, message: "\(kind.rawValue) message", remedy: remedy)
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
