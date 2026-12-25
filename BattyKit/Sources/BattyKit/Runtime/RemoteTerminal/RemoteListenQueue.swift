// RemoteListenQueue.swift

import BelfryProtocol
import Foundation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "RemoteListenQueue")

/// What became of a Tab's try to listen.
nonisolated enum RemoteListenOutcome: Sendable, Equatable {
    case live(TerminalRole)
    /// Nothing to listen to: the terminal ended, is gone or isn't this Mac's.
    case over
    /// Refused for this Tab alone.
    case later
    /// The server didn't answer, or is restarting.
    case unreachable
    /// An answer that holds for each of the server's Tabs.
    case serverRefused
}

nonisolated protocol RemoteListener: AnyObject, Sendable {
    /// Attaches without a size. `done` is called once, unless the Tab is shown
    /// or closed first. Never called with the queue's lock held.
    func listen(_ done: @escaping @Sendable (RemoteListenOutcome) -> Void)
}

/// The restored remote Tabs that haven't been shown, in one line for each
/// server. Four listen for the first time at once, and while a server can't be
/// reached only one tries. Nothing starts before the paired servers are known.
///
/// Lock order is bridge, then queue; the queue calls no bridge while it holds
/// its lock.
nonisolated final class RemoteListenQueue: @unchecked Sendable {
    static let limit = 4

    private enum State: Equatable {
        case waiting
        case opening(UInt64)
        /// Refused; asked again when the paired servers load.
        case later
    }

    private struct Place {
        weak var listener: (any RemoteListener)?
        var tabID: UUID
        var order: UInt64
        var state = State.waiting
        /// It starts by itself, so the line has it last.
        var onScreen = false
    }

    private enum Pause {
        case backoff(UInt64, Task<Void, Never>)
        /// Until the network changes or the server answers something else.
        case network
        /// Until the list loads again or the network changes.
        case refused
    }

    private struct Line {
        var places: [Place] = []
        var pause: Pause?
        /// Tries in a row that didn't reach the server.
        var failures = 0
        var controllers = 0
        var observers = 0
        var failed = 0

        var waitsForNetwork: Bool {
            if case .network? = pause { !places.isEmpty } else { false }
        }
    }

    private let clock: any SchedulingClock
    private let lock = NSLock()
    private var lines: [String: Line] = [:]
    private var openPins: Set<String> = []
    private var online = true
    private var counter: UInt64 = 0

    init(clock: any SchedulingClock = SystemClock()) {
        self.clock = clock
    }

    deinit {
        for line in lines.values {
            if case .backoff(_, let task)? = line.pause { task.cancel() }
        }
    }

    func add(_ listener: any RemoteListener, pin: String, tabID: UUID) {
        change(pin) { line in
            guard !line.places.contains(where: { $0.tabID == tabID }) else { return }
            line.places.append(Place(listener: listener, tabID: tabID, order: nextLocked()))
        }
    }

    /// The Tab was shown or closed.
    func leave(pin: String, tabID: UUID) {
        change(pin) { $0.places.removeAll { $0.tabID == tabID } }
    }

    func setOnScreen(_ onScreen: Bool, pin: String, tabID: UUID) {
        change(pin) { line in
            guard let index = line.places.firstIndex(where: { $0.tabID == tabID }) else { return }
            line.places[index].onScreen = onScreen
        }
    }

    /// The paired servers loaded. Runs again whenever they change, so it
    /// doesn't cut a backoff short. It does ask once more after the last step.
    func open(pins: Set<String>) {
        lock.withLock { openPins = pins }
        for pin in pins {
            change(pin) { line in
                for index in line.places.indices where line.places[index].state == .later { line.places[index].state = .waiting }
                switch line.pause {
                case .refused?, .network?: line.pause = nil
                case .backoff?, nil: break
                }
            }
        }
    }

    /// The list was cleared: nothing more starts.
    func close() {
        lock.withLock {
            openPins = []
            for pin in lines.keys { resumeLocked(&lines[pin]!) }
        }
    }

    /// Each Tab that isn't connected passes the network's changes on, so all
    /// calls but the first change nothing.
    func networkUnavailable() {
        lock.withLock { online = false }
    }

    func networkAvailable() {
        let waiting = lock.withLock { () -> [String] in
            guard !online || lines.values.contains(where: { $0.pause != nil }) else { return [] }
            online = true
            return Array(lines.keys)
        }
        for pin in waiting { change(pin) { resumeLocked(&$0) } }
    }

    /// The server answered another request. Only a line that gave up on it
    /// goes on: one Tab tries, and once that one is live four at a time. If it
    /// fails, the line waits again at once.
    func serverAnswered(pin: String) {
        guard lock.withLock({ online && lines[pin]?.waitsForNetwork == true }) else { return }
        change(pin) { if $0.waitsForNetwork { $0.pause = nil } }
    }

    /// The servers whose line gave up until the network changes.
    var waitingPins: Set<String> {
        lock.withLock { Set(lines.filter(\.value.waitsForNetwork).keys) }
    }

    /// As after the last retry of a server that stayed away.
    func giveUpForTesting(pin: String) {
        change(pin) { line in
            line.failures = RemoteTerminalBridge.backoff.count
            line.pause = .network
        }
    }

    /// The Tabs that wait on this server, in the order of their turns.
    func waitingForTesting(pin: String) -> [UUID] {
        lock.withLock { lines[pin].map { line in Self.waiting(in: line).map { line.places[$0].tabID } } ?? [] }
    }

    private func finish(pin: String, id: UInt64, _ outcome: RemoteListenOutcome) {
        change(pin) { line in
            guard let index = line.places.firstIndex(where: { $0.state == .opening(id) }) else { return }
            switch outcome {
            case .live(let role):
                line.places.remove(at: index)
                if role == .controller { line.controllers += 1 } else { line.observers += 1 }
                resumeLocked(&line)
            case .over:
                line.places.remove(at: index)
                line.failed += 1
                resumeLocked(&line)
            case .later:
                line.places[index].state = .later
                line.failed += 1
                resumeLocked(&line)
            case .unreachable:
                line.places[index].state = .waiting
                // Another Tab tries next, in case only this one fails.
                line.places[index].order = nextLocked()
                if line.pause == nil { waitLocked(&line, pin: pin) }
            case .serverRefused:
                line.places[index].state = .waiting
                resumeLocked(&line)
                line.pause = .refused
            }
        }
    }

    /// The server answered, or may be asked anew.
    private func resumeLocked(_ line: inout Line) {
        if case .backoff(_, let task)? = line.pause { task.cancel() }
        line.pause = nil
        line.failures = 0
    }

    private func waitLocked(_ line: inout Line, pin: String) {
        let steps = RemoteTerminalBridge.backoff
        guard online, line.failures < steps.count else {
            line.pause = .network
            return
        }
        let delay = steps[line.failures]
        line.failures += 1
        let id = nextLocked()
        let clock = clock
        line.pause = .backoff(id, Task { [weak self] in
            await clock.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.endBackoff(pin, id: id)
        })
    }

    private func endBackoff(_ pin: String, id: UInt64) {
        change(pin) { line in
            guard case .backoff(id, _)? = line.pause else { return }
            line.pause = nil
        }
    }

    private func nextLocked() -> UInt64 {
        counter += 1
        return counter
    }

    private static func waiting(in line: Line) -> [Int] {
        line.places.indices.filter { line.places[$0].state == .waiting }.sorted {
            let (a, b) = (line.places[$0], line.places[$1])
            return a.onScreen == b.onScreen ? a.order < b.order : !a.onScreen
        }
    }

    /// Changes the line, then starts whoever may listen now.
    private func change(_ pin: String, _ body: (inout Line) -> Void) {
        let (starts, summary) = lock.withLock { () -> ([(any RemoteListener, UInt64)], String?) in
            var line = lines[pin] ?? Line()
            body(&line)
            var starts: [(any RemoteListener, UInt64)] = []
            if online, line.pause == nil, openPins.contains(pin) {
                let limit = line.failures == 0 ? Self.limit : 1
                var opening = line.places.count { if case .opening = $0.state { true } else { false } }
                for index in Self.waiting(in: line) where opening < limit {
                    guard let listener = line.places[index].listener else { continue }
                    let id = nextLocked()
                    line.places[index].state = .opening(id)
                    starts.append((listener, id))
                    opening += 1
                }
            }
            var summary: String?
            if line.controllers + line.observers + line.failed > 0, line.places.allSatisfy({ $0.state == .later }) {
                summary = "listening tabs=\(line.controllers + line.observers + line.failed) controller=\(line.controllers) observer=\(line.observers) failed=\(line.failed)"
                (line.controllers, line.observers, line.failed) = (0, 0, 0)
            }
            lines[pin] = line.places.isEmpty && line.pause == nil ? nil : line
            return (starts, summary)
        }
        if let summary { logger.notice("server \(pin.prefix(8), privacy: .public) \(summary, privacy: .public)") }
        for (listener, id) in starts {
            listener.listen { [weak self] outcome in self?.finish(pin: pin, id: id, outcome) }
        }
    }
}
