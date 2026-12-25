// RemoteReturnLine.swift

import Foundation

/// A remote Tab that gave up on its server and waits for it to answer.
nonisolated protocol RemoteReturner: AnyObject, Sendable {
    var waitsForServer: Bool { get }
    var isOnScreen: Bool { get }
    /// Starts one try; false when the Tab doesn't wait any more. `done` is
    /// called once, when that try has an outcome, maybe with the Tab's lock held.
    func serverAnswered(_ done: @escaping @Sendable () -> Void) -> Bool
}

/// The waiting Tabs of a server that answered: each tries once, at most
/// `limit` at a time for each server, those on screen first. A Tab is in the
/// line once, however often its server answers meanwhile.
@MainActor
final class RemoteReturnLine {
    nonisolated static let limit = RemoteListenQueue.limit

    private struct Place {
        weak var tab: (any RemoteReturner)?
    }

    private struct Line {
        var waiting: [Place] = []
        var trying = 0
    }

    private var lines: [String: Line] = [:]

    func serverAnswered(pin: String, tabs: [any RemoteReturner]) {
        var line = lines[pin] ?? Line()
        let new = tabs.filter { tab in tab.waitsForServer && !line.waiting.contains { $0.tab === tab } }
        line.waiting += (new.filter(\.isOnScreen) + new.filter { !$0.isOnScreen }).map { Place(tab: $0) }
        lines[pin] = line
        advance(pin)
    }

    /// The list was cleared: nothing more starts.
    func close() {
        for pin in lines.keys { lines[pin]?.waiting = [] }
    }

    private func advance(_ pin: String) {
        guard var line = lines[pin] else { return }
        while line.trying < Self.limit, !line.waiting.isEmpty {
            guard let tab = line.waiting.removeFirst().tab else { continue }
            let starts = tab.serverAnswered { [weak self] in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.finished(pin) } }
            }
            if starts { line.trying += 1 }
        }
        lines[pin] = line.trying == 0 && line.waiting.isEmpty ? nil : line
    }

    private func finished(_ pin: String) {
        lines[pin]?.trying -= 1
        advance(pin)
    }
}
