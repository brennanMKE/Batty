// RemoteAnswerShare.swift

import BelfryProtocol
import Foundation
import GatewayProtocol

/// One answer for all Tabs of a running Project that ask their server the same
/// thing at the same moment. For each server and question one request is under
/// way and one waits: who asks gets an answer that was requested after they
/// asked. Only when nobody answers do they fail with the request before it; a
/// refusal can be from before a sign-in or a new pairing. So a list never tells of a time
/// before the question, when another app of this Mac may not yet have had
/// control. Only what this Mac may do and what the server offers may be a few
/// seconds old, since the server checks both again when a Tab attaches.
///
/// Its lock is a leaf: nothing is called while it is held.
nonisolated final class RemoteAnswerShare: @unchecked Sendable {
    enum Question: Hashable, Sendable {
        case device, info, terminals

        func call(to target: GatewayServerTarget) -> GatewayCall {
            switch self {
            case .device: .device(target)
            case .info: .info(target)
            case .terminals: .terminals(target, labels: [:])
            }
        }

        /// Whether `reply` may also answer who asks a little later.
        func mayBeKept(_ reply: GatewayReply) -> Bool {
            switch (self, reply) {
            case (.device, .device), (.info, .info): true
            default: false
            }
        }

        var mayBeKept: Bool { self != .terminals }
    }

    typealias Answer = Result<GatewayReply, GatewayCallError>
    typealias Moment = RemoteSentCreate.Moment

    /// How old, in seconds from its sending, an answer that may be kept can be.
    static let limit: TimeInterval = 10

    private struct Key: Hashable {
        var pin: String
        var question: Question
    }

    private struct Waiting {
        var target: GatewayServerTarget
        var channel: any RemoteGatewayChannel
        var askers: [UInt64: CheckedContinuation<Answer, Never>] = [:]
    }

    private struct Request {
        var id: UInt64
        var sentAt: Moment
        var task: Task<Void, Never>
        var waiting: Waiting
        /// Who asked after it was sent and may have its reply, but not a refusal.
        var joined: [UInt64: CheckedContinuation<Answer, Never>] = [:]
        /// The connection was lost since, so nobody who asks later gets this answer.
        var isOld = false
    }

    private struct Line {
        var current: Request
        var next: Waiting?
    }

    private struct Kept {
        var reply: GatewayReply
        var sentAt: Moment
    }

    private let clock: any SchedulingClock
    private let lock = NSLock()
    private var lines: [Key: Line] = [:]
    private var kept: [Key: Kept] = [:]
    private var counter: UInt64 = 0
    private var afterAsk: (@Sendable (Question) -> Void)?

    init(clock: any SchedulingClock = SystemClock()) {
        self.clock = clock
    }

    /// Cancelled, it fails at once; the others that wait still get the answer.
    func answer(to question: Question, on target: GatewayServerTarget, through channel: any RemoteGatewayChannel) async -> Answer {
        let key = Key(pin: target.pin, question: question)
        let asker = lock.withLock { nextLocked() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let answer = lock.withLock { () -> Answer? in
                    // Cancelled later, it is found by `leave`.
                    if Task.isCancelled { return .failure(Self.cancelled) }
                    return askLocked(key, asker: asker, continuation, target: target, channel: channel)
                }
                if let answer { continuation.resume(returning: answer) }
                afterAskForTesting?(question)
            }
        } onCancel: {
            leave(key, asker: asker)
        }
    }

    /// A stream of this server was lost: it may be another start of it that
    /// answers next.
    func connectionLost(pin: String) {
        lock.withLock {
            for key in kept.keys where key.pin == pin { kept[key] = nil }
            for key in lines.keys where key.pin == pin { lines[key]?.current.isOld = true }
        }
    }

    /// The network is back or changed. A request sent before that may wait at an
    /// address that is gone, so it is sent anew for all who wait. Every Tab says
    /// this; the first one does it.
    func networkAvailable() {
        lock.withLock {
            let settle = RemoteNetworkCoordinator.settle / .seconds(1)
            kept = kept.filter { isYoungerLocked($0.value.sentAt, than: settle) }
            for (key, line) in lines where !isYoungerLocked(line.current.sentAt, than: settle) {
                line.current.task.cancel()
                var waiting = line.current.waiting
                waiting.askers.merge(line.current.joined) { first, _ in first }
                waiting.askers.merge(line.next?.askers ?? [:]) { first, _ in first }
                sendLocked(key, waiting)
            }
        }
    }

    /// Runs once a question waits for its answer, or has it.
    var afterAskForTesting: (@Sendable (Question) -> Void)? {
        get { lock.withLock { afterAsk } }
        set { lock.withLock { afterAsk = newValue } }
    }

    // MARK: - Under the lock

    private static let cancelled = GatewayCallError.gatewayUnavailable(reason: "cancelled")

    private func nextLocked() -> UInt64 {
        counter += 1
        return counter
    }

    /// False also when the wall clock was set back meanwhile.
    private func isYoungerLocked(_ moment: Moment, than limit: TimeInterval) -> Bool {
        Moment(clock).seconds(since: moment).map { $0 < limit } ?? false
    }

    private func askLocked(_ key: Key, asker: UInt64, _ continuation: CheckedContinuation<Answer, Never>, target: GatewayServerTarget, channel: any RemoteGatewayChannel) -> Answer? {
        if let kept = kept[key] {
            if isYoungerLocked(kept.sentAt, than: Self.limit) { return .success(kept.reply) }
            self.kept[key] = nil
        }
        guard var line = lines[key] else {
            sendLocked(key, Waiting(target: target, channel: channel, askers: [asker: continuation]))
            return nil
        }
        if key.question.mayBeKept, !line.current.isOld, isYoungerLocked(line.current.sentAt, than: Self.limit) {
            line.current.joined[asker] = continuation
        } else {
            var next = line.next ?? Waiting(target: target, channel: channel)
            next.askers[asker] = continuation
            line.next = next
        }
        lines[key] = line
        return nil
    }

    private func sendLocked(_ key: Key, _ waiting: Waiting) {
        let id = nextLocked()
        let sentAt = Moment(clock)
        let task = Task { [self] in
            let answer: Answer
            do throws(GatewayCallError) {
                answer = .success(try await waiting.channel.call(key.question.call(to: waiting.target)))
            } catch {
                answer = .failure(error)
            }
            finish(key, id: id, answer)
        }
        lines[key] = Line(current: Request(id: id, sentAt: sentAt, task: task, waiting: waiting))
    }

    // MARK: - The end of a request

    private func finish(_ key: Key, id: UInt64, _ answer: Answer) {
        let askers = lock.withLock { () -> [CheckedContinuation<Answer, Never>] in
            // Another one was sent in its place, or nobody waits for it.
            guard let line = lines[key], line.current.id == id else { return [] }
            lines[key] = nil
            var askers = Array(line.current.waiting.askers.values)
            switch answer {
            case .success(let reply):
                askers += line.current.joined.values
                if key.question.mayBeKept(reply), !line.current.isOld { kept[key] = Kept(reply: reply, sentAt: line.current.sentAt) }
                if let next = line.next { sendLocked(key, next) }
            case .failure(let error):
                // What answers next can be another start of the server, or another pairing.
                for other in kept.keys where other.pin == key.pin { kept[other] = nil }
                var later = line.next ?? Waiting(target: line.current.waiting.target, channel: line.current.waiting.channel)
                later.askers.merge(line.current.joined) { first, _ in first }
                if case .stop = RemoteStopReason.classify(.failed(error)) {
                    // A Tab stops at it, so it must not be older than its question.
                    if !later.askers.isEmpty { sendLocked(key, later) }
                } else {
                    // They would wait as long for the same, and each Tab tries again.
                    askers += later.askers.values
                }
            }
            return askers
        }
        for asker in askers { asker.resume(returning: answer) }
    }

    /// One that nobody waits for any more is given up, so the next question
    /// doesn't wait for it either.
    private func leave(_ key: Key, asker: UInt64) {
        let continuation = lock.withLock { () -> CheckedContinuation<Answer, Never>? in
            guard var line = lines[key] else { return nil }
            let found = line.current.waiting.askers.removeValue(forKey: asker) ?? line.current.joined.removeValue(forKey: asker) ?? line.next?.askers.removeValue(forKey: asker)
            if line.next?.askers.isEmpty == true { line.next = nil }
            lines[key] = line
            if line.current.waiting.askers.isEmpty, line.current.joined.isEmpty {
                line.current.task.cancel()
                lines[key] = nil
                if let next = line.next { sendLocked(key, next) }
            }
            return found
        }
        continuation?.resume(returning: .failure(Self.cancelled))
    }
}
