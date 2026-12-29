// GatewayLiveness.swift

import BattyXPCCore
import Foundation
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "GatewayLiveness")

/// Asks every open connection whether its server still answers, because nothing else notices when
/// a server's process is frozen or a path is silently lost. One for the gateway, with one timer.
///
/// Every connection gets a WebSocket ping at the same moment, each `interval`, and one more at
/// once when the user types or the network came back. The pong or anything else from the server
/// is an answer. What no answer means is the connection's `Rule`:
///
/// - `.askServer`, for a terminal stream: after `sayAfter` it is *silent*, and the app says so. It
///   stays open, because giving it up can lose typing. The server is then asked elsewhere, once
///   for all its streams, on a connection of its own. Only a server that answers there quickly,
///   and whose stream stays silent for a while longer, proves that just this connection is dead.
/// - `.giveUp`, for a data connection, which has nothing to lose: it is over after that time.
/// - `.keepOpen`, for a stream during its replay: nothing. The ping only shows the server that this
///   side is there, so it goes out each time, also while earlier ones have no pong.
///
/// Time counts only while this Mac and the gateway run. A timer that comes late gives every
/// server its time again, and so does whatever the network does.
///
/// `silence` is called under the lock, so that its calls stay in order: it may only queue.
public nonisolated final class GatewayLiveness: @unchecked Sendable {
    public enum Rule: Sendable {
        /// `answers` asks the server on another connection.
        case askServer(answers: @Sendable () async -> Bool)
        case giveUp(after: Duration)
        case keepOpen
    }

    /// Below the 20 s after which Belfry's server pings by itself.
    static let interval: Duration = .seconds(15)
    static let sayAfter: Duration = .seconds(5)
    static let sayLimit: Duration = .seconds(60)
    static let endAfter: Duration = .seconds(10)
    /// How long a stream still gets after its server answered elsewhere. A server that was frozen
    /// answers there first and on its streams a moment later, and TCP repeats lost bytes only
    /// after a wait.
    static let graceAfterProof: Duration = .seconds(5)
    /// An answer that took longer comes from a server that isn't well, and proves nothing.
    static let quickAnswer: Duration = .seconds(5)
    /// The waits between two questions elsewhere.
    static let askWaits: [Duration] = [.seconds(5), .seconds(10), .seconds(20), .seconds(30)]
    /// How much later than asked a timer comes when nothing stood still. The system may put off
    /// a long wait by a tenth of it.
    static func lateness(of wait: Duration) -> Duration { max(.seconds(1), wait / 5) }
    /// The slowest uplink that isn't mistaken for silence: a ping waits behind what was sent.
    static let bytesPerSecond = 16 * 1024

    /// One connection's place here. After `end()` every call does nothing.
    public struct Watch: Sendable {
        fileprivate let liveness: GatewayLiveness
        let id: UInt64

        /// Something arrived.
        public func heard() { liveness.heard(id) }
        /// The app takes what arrived, and may be slow: nothing more is read until `delivered`.
        func delivering() { liveness.heard(id, delivering: true) }
        func delivered() { liveness.heard(id, delivering: false) }
        /// `bytes` were accepted for sending.
        func queued(_ bytes: Int, typed: Bool) { liveness.queued(bytes, typed: typed, id) }
        /// They were sent, or given up.
        func written(_ bytes: Int) { liveness.written(bytes, id) }
        public func end() { liveness.end(id) }
    }

    private final class Line {
        let server: String
        let rule: Rule
        let ping: @Sendable () async throws -> Void
        let silence: @Sendable (Bool) -> Void
        let giveUp: @Sendable () -> Void
        /// A question is open. Its ping may have failed already; then the next round asks again.
        var asked = false
        var pinging: Task<Void, Never>?
        var pingToken = 0
        /// Since when nothing was heard, while a question is open.
        var since: Duration = .zero
        var silent = false
        /// When the server answered elsewhere, asked after `since`.
        var provenAt: Duration?
        var delivering = false
        var queued = 0
        var written = 0
        var writtenAtPing = 0
        /// How much of `queued` a pong has shown to have arrived.
        var arrived = 0

        init(server: String, rule: Rule, ping: @escaping @Sendable () async throws -> Void, silence: @escaping @Sendable (Bool) -> Void, giveUp: @escaping @Sendable () -> Void) {
            self.server = server
            self.rule = rule
            self.ping = ping
            self.silence = silence
            self.giveUp = giveUp
        }

        private var forUpload: Duration { .seconds((queued - arrived) / GatewayLiveness.bytesPerSecond) }

        /// When silence would have its next consequence.
        var due: Duration? {
            guard asked, !delivering else { return nil }
            switch rule {
            case .giveUp(let limit): return since + limit + forUpload
            case .askServer:
                guard silent else { return since + min(sayAfter + forUpload, sayLimit) }
                return provenAt.map { max(since + endAfter + forUpload, $0 + graceAfterProof + forUpload) }
            case .keepOpen: return nil
            }
        }

        var pingsAgain: Bool {
            if case .keepOpen = rule { return true }
            return pinging == nil
        }
    }

    /// The questions to one server elsewhere, while it has a silent stream.
    private struct Asking {
        var count = 0
        var token = 0
        /// Nil while one is on its way.
        var due: Duration?
        var task: Task<Void, Never>?
    }

    private let clock: any GatewayClock
    private let lock = NSLock()
    private var lines: [UInt64: Line] = [:]
    private var asking: [String: Asking] = [:]
    private var nextID: UInt64 = 0
    private var askTokens = 0
    private var offline = false
    private var nextRound: Duration?
    private var timer: (due: Duration, token: Int, task: Task<Void, Never>)?
    private var timerTokens = 0

    public init(clock: any GatewayClock) {
        self.clock = clock
    }

    deinit {
        timer?.task.cancel()
        lines.values.forEach { $0.pinging?.cancel() }
        asking.values.forEach { $0.task?.cancel() }
    }

    /// Starts asking a connection that works now. `server` is its key's pin.
    public func watch(server: String, rule: Rule, ping: @escaping @Sendable () async throws -> Void,
                      silence: @escaping @Sendable (Bool) -> Void = { _ in }, giveUp: @escaping @Sendable () -> Void) -> Watch {
        lock.withLock {
            nextID += 1
            lines[nextID] = Line(server: server.lowercased(), rule: rule, ping: ping, silence: silence, giveUp: giveUp)
            if nextRound == nil { nextRound = clock.uptime + Self.interval }
            armLocked()
            return Watch(liveness: self, id: nextID)
        }
    }

    /// The app's network signal; offline also means that the Mac goes to sleep. Then nothing is
    /// asked, and what is said stays said. Back online, every connection is asked anew.
    public func networkChanged(online: Bool) {
        lock.withLock {
            offline = !online
            asking.values.forEach { $0.task?.cancel() }
            asking.removeAll()
            for line in lines.values {
                line.pinging?.cancel()
                line.pinging = nil
                line.pingToken += 1
                line.asked = false
                line.provenAt = nil
            }
            guard online else {
                stopTimerLocked()
                return
            }
            startRoundLocked()
            for server in Set(lines.values.filter(\.silent).map(\.server)) { startAskingLocked(server) }
            armLocked()
        }
    }

    // MARK: - What the connections report

    fileprivate func heard(_ id: UInt64, delivering: Bool? = nil) {
        lock.withLock {
            guard let line = lines[id] else { return }
            if let delivering { line.delivering = delivering }
            answeredLocked(line)
            if delivering == false, line.asked { armLocked() }
        }
    }

    fileprivate func queued(_ bytes: Int, typed: Bool, _ id: UInt64) {
        lock.withLock {
            guard let line = lines[id] else { return }
            line.queued += bytes
            guard typed, !line.asked, !offline else { return }
            askLocked(line, id)
            armLocked()
        }
    }

    fileprivate func written(_ bytes: Int, _ id: UInt64) {
        lock.withLock { lines[id]?.written += bytes }
    }

    fileprivate func end(_ id: UInt64) {
        lock.withLock { removeLocked(id) }
    }

    private func pinged(_ id: UInt64, token: Int, answered: Bool) {
        lock.withLock {
            guard let line = lines[id], line.pingToken == token else { return }
            line.pinging = nil
            guard answered else { return }
            line.asked = false
            line.arrived = max(line.arrived, line.writtenAtPing)
            answeredLocked(line)
        }
    }

    private func answeredLocked(_ line: Line) {
        line.since = clock.uptime
        line.provenAt = nil
        guard line.silent else { return }
        line.silent = false
        line.silence(false)
        stopAskingIfAnsweredLocked(line.server)
    }

    private func removeLocked(_ id: UInt64) {
        guard let line = lines.removeValue(forKey: id) else { return }
        line.pinging?.cancel()
        stopAskingIfAnsweredLocked(line.server)
        guard lines.isEmpty else { return }
        nextRound = nil
        stopTimerLocked()
    }

    // MARK: - Asking

    private func askLocked(_ line: Line, _ id: UInt64) {
        if !line.asked { line.since = clock.uptime }
        line.asked = true
        line.writtenAtPing = line.written
        line.pingToken += 1
        let (token, ping) = (line.pingToken, line.ping)
        line.pinging?.cancel()
        line.pinging = Task { [weak self] in
            var answered = true
            do { try await ping() } catch { answered = false }
            self?.pinged(id, token: token, answered: answered)
        }
    }

    private func startRoundLocked() {
        nextRound = lines.isEmpty ? nil : clock.uptime + Self.interval
        for (id, line) in lines where line.pingsAgain { askLocked(line, id) }
    }

    private func startAskingLocked(_ server: String) {
        guard asking[server] == nil else { return }
        asking[server] = Asking()
        askServerLocked(server)
    }

    private func askServerLocked(_ server: String) {
        let answers = lines.values.lazy.compactMap { line -> (@Sendable () async -> Bool)? in
            guard line.server == server, line.silent, case .askServer(let answers) = line.rule else { return nil }
            return answers
        }.first
        guard let answers, var state = asking[server] else { return }
        askTokens += 1
        let (token, started) = (askTokens, clock.uptime)
        state.token = token
        state.due = nil
        state.task = Task { [weak self] in
            let answered = await answers()
            self?.serverAsked(server, token: token, started: started, answered: answered)
        }
        asking[server] = state
    }

    private func serverAsked(_ server: String, token: Int, started: Duration, answered: Bool) {
        lock.withLock {
            guard var state = asking[server], state.token == token else { return }
            let now = clock.uptime
            state.task = nil
            state.due = max(now, started + Self.askWaits[min(state.count, Self.askWaits.count - 1)])
            state.count += 1
            asking[server] = state
            let isProof = answered && now - started <= Self.quickAnswer
            if isProof {
                for line in lines.values where line.server == server && line.asked && line.provenAt == nil && line.since <= started {
                    line.provenAt = now
                }
            }
            logger.notice("server \(server.prefix(8), privacy: .public) asked on another connection: \(isProof ? "answers" : answered ? "answers slowly" : "no answer", privacy: .public)")
            armLocked()
        }
    }

    private func stopAskingIfAnsweredLocked(_ server: String) {
        guard let state = asking[server], !lines.values.contains(where: { $0.server == server && $0.silent }) else { return }
        state.task?.cancel()
        asking[server] = nil
    }

    // MARK: - The timer

    /// Sets the timer for the next thing that is due, unless it comes in time already.
    private func armLocked() {
        guard !offline else { return }
        let dues = lines.values.compactMap(\.due) + asking.values.compactMap(\.due) + [nextRound].compactMap(\.self)
        guard let due = dues.min(), timer.map({ $0.due > due }) ?? true else { return }
        timer?.task.cancel()
        timerTokens += 1
        let (token, clock) = (timerTokens, clock)
        let (uptime, date) = (clock.uptime, clock.now)
        let wait = max(.zero, due - uptime)
        let task = Task { [weak self] in
            await clock.sleep(for: wait)
            guard !Task.isCancelled else { return }
            // The date too: it goes on while this Mac sleeps.
            let passed = max(clock.uptime - uptime, .seconds(clock.now.timeIntervalSince(date)))
            self?.fired(token, isLate: passed - wait > Self.lateness(of: wait))
        }
        timer = (due, token, task)
    }

    private func stopTimerLocked() {
        timer?.task.cancel()
        timer = nil
    }

    private func fired(_ token: Int, isLate: Bool) {
        let over = lock.withLock { () -> [Line] in
            guard timer?.token == token else { return [] }
            timer = nil
            let now = clock.uptime
            if isLate {
                for line in lines.values where line.asked {
                    line.since = now
                    line.provenAt = nil
                }
            }
            if let nextRound, nextRound <= now { startRoundLocked() }
            var over: [Line] = []
            for (id, line) in lines {
                if !line.silent, case .askServer = line.rule, let due = line.due, due <= now {
                    line.silent = true
                    line.silence(true)
                    startAskingLocked(line.server)
                }
                if line.silent || { if case .giveUp = line.rule { true } else { false } }(), let due = line.due, due <= now {
                    over.append(line)
                    removeLocked(id)
                }
            }
            for (server, state) in asking where state.due.map({ $0 <= now }) ?? false { askServerLocked(server) }
            armLocked()
            return over
        }
        over.forEach { $0.giveUp() }
    }

    // MARK: - For tests

    func pingTask(_ watch: Watch) -> Task<Void, Never>? { lock.withLock { lines[watch.id]?.pinging } }
    func serverTask(_ server: String) -> Task<Void, Never>? { lock.withLock { asking[server]?.task } }
    var timerDue: Duration? { lock.withLock { timer?.due } }
}
