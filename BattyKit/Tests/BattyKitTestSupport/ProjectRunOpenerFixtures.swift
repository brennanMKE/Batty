// ProjectRunOpenerFixtures.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattySystemSupport
import BelfryIdentity
import BelfryProtocol
import BelfryServer
import Foundation
import GatewayProtocol

/// The fakes say what an older helper says, unless they say something else.
extension GatewayCalling {
    nonisolated func passesStartIDs() async -> Bool? { false }
    nonisolated func passesInputNotTyped() async -> Bool { false }
    nonisolated func passesRestartGuards() async -> Bool? { false }
}

/// Passes calls on to a Mac's gateway, and loses or delays the starts a test names.
nonisolated final class RunCallProxy: GatewayCalling, @unchecked Sendable {
    enum Fate: Sendable {
        case pass
        /// The server does it. Its answer is lost, once `then` is done.
        case loseAnswer(then: @Sendable () async -> Void)
        /// The answer is lost before the server has one; that comes in `lateAnswers`.
        case loseBeforeAnswer(when: @Sendable () async -> Void)
        /// It never reaches the server, and the sender can't know. `then` runs before the sender hears.
        case drop(then: @Sendable () async -> Void)
        static let drop = Fate.drop {}
    }

    static let lost = GatewayCallError.transport(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost, message: "")

    let lateAnswers = AsyncMailbox<Result<GatewayReply, GatewayCallError>>()
    private let forward: @Sendable (GatewayCall) async -> Result<GatewayReply, GatewayCallError>
    /// Nil while no helper is connected.
    private var passesIDs: Bool?
    private var passesNotTyped: Bool
    private var passesGuards: Bool? = false
    private let lock = NSLock()
    private var fates: [Fate]
    private var recorded: [GatewayCall] = []
    private var steps = 0

    init(starts fates: [Fate] = [], passesStartIDs: Bool? = false, passesInputNotTyped: Bool = false, _ forward: @escaping @Sendable (GatewayCall) async -> Result<GatewayReply, GatewayCallError>) {
        self.fates = fates
        passesIDs = passesStartIDs
        passesNotTyped = passesInputNotTyped
        self.forward = forward
    }

    var calls: [GatewayCall] { lock.withLock { recorded } }
    var kinds: [String] { calls.map(\.kind) }
    /// Counts each call when it is sent and again when it returns.
    var progress: Int { lock.withLock { steps } }

    /// `progress` for one wait. After `limit` more calls it stands still, so the hang guard still ends
    /// the wait for a task that asks without end.
    func progressOfOneWait(limit: Int = 500) -> @Sendable () -> Int {
        let last = progress + 2 * limit
        return { min(self.progress, last) }
    }

    /// Every start sent, adoptions left out.
    var starts: [RunStartRequest] {
        calls.compactMap { if case .runStart(_, _, let request) = $0, request.adopt != true { request } else { nil } }
    }

    func passesStartIDs() async -> Bool? { lock.withLock { passesIDs } }

    func passesInputNotTyped() async -> Bool { lock.withLock { passesNotTyped } }

    func passesRestartGuards() async -> Bool? { lock.withLock { passesGuards } }

    /// Whether the helper passes a Restart's guards on, from now on.
    func passRestartGuards(_ passes: Bool?) { lock.withLock { passesGuards = passes } }

    /// Another helper answers from now on.
    func replaceHelper(passesStartIDs: Bool?, passesInputNotTyped: Bool = false) {
        lock.withLock { (passesIDs, passesNotTyped) = (passesStartIDs, passesInputNotTyped) }
    }

    func call(_ call: GatewayCall) async throws(GatewayCallError) -> GatewayReply {
        let fate = lock.withLock { () -> Fate in
            recorded.append(call)
            steps += 1
            guard case .runStart = call, !fates.isEmpty else { return .pass }
            return fates.removeFirst()
        }
        defer { lock.withLock { steps += 1 } }
        switch fate {
        case .pass:
            return try await forward(call).get()
        case .loseAnswer(let then):
            _ = await forward(call)
            await then()
        case .loseBeforeAnswer(let when):
            let (forward, lateAnswers) = (forward, lateAnswers)
            Task { lateAnswers.put(await forward(call)) }
            await when()
        case .drop(let then):
            await then()
        }
        throw Self.lost
    }
}

/// `TestClock`, except that the opener's pause between two questions runs `onPoll` instead.
nonisolated final class PollClock: SchedulingClock, @unchecked Sendable {
    let base = TestClock()
    private let onPoll: @Sendable (Int) async -> Void
    private let lock = NSLock()
    private var count = 0

    init(onPoll: @escaping @Sendable (Int) async -> Void = { _ in }) { self.onPoll = onPoll }

    var polls: Int { lock.withLock { count } }
    var now: Date { base.now }
    var uptime: Duration { base.uptime }
    func sleepStrictly(for duration: Duration) async { await base.sleepStrictly(for: duration) }
    func sleep(for duration: Duration) async {
        guard duration == .seconds(1) else { return await base.sleep(for: duration) }
        await onPoll(lock.withLock {
            count += 1
            return count
        })
    }
}
