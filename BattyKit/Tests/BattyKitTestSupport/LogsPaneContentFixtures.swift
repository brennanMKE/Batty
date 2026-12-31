// LogsPaneContentFixtures.swift

import BelfryProtocol
import Darwin
import Foundation
@testable import BattyKit

/// Records what `LogsPaneContent` asks of its source and lets a test send events.
@MainActor
final class FakeLogsSource: LogsSource {
    enum Call: Equatable {
        case start(LogsStreamSettings, paused: Bool)
        case setPaused(Bool)
        case restart(LogsStreamSettings)
        case stop
    }

    private(set) var calls: [Call] = []
    private var onEvent: (@MainActor (LogsSourceEvent) -> Void)?

    func start(settings: LogsStreamSettings, paused: Bool, onEvent: @escaping @MainActor (LogsSourceEvent) -> Void) {
        calls.append(.start(settings, paused: paused))
        self.onEvent = onEvent
    }

    // As the real sources do, pausing, restarting and stopping cancel a history load.
    func setPaused(_ paused: Bool) {
        calls.append(.setPaused(paused))
        if paused { onHistory = nil }
    }

    func restart(settings: LogsStreamSettings) {
        calls.append(.restart(settings))
        onHistory = nil
    }

    func stop() {
        calls.append(.stop)
        onHistory = nil
    }

    func send(_ event: LogsSourceEvent) { onEvent?(event) }

    /// History calls, kept apart from `calls` so stream assertions stay as they were.
    var historyUnavailableReason: String?
    private(set) var historyRequests: [LogsHistoryRequest] = []
    private(set) var cancelHistoryCount = 0
    private var onHistory: (@MainActor (LogsHistoryResult) -> Void)?

    /// The latest load's callback, kept even after a cancel, to show the content ignores a stray one.
    private(set) var lastOnHistory: (@MainActor (LogsHistoryResult) -> Void)?

    func showHistory(_ request: LogsHistoryRequest, onResult: @escaping @MainActor (LogsHistoryResult) -> Void) {
        historyRequests.append(request)
        onHistory = onResult
        lastOnHistory = onResult
    }

    func cancelHistory() {
        cancelHistoryCount += 1
        onHistory = nil
    }

    /// Answers the latest history load, as the source would.
    func deliverHistory(_ result: LogsHistoryResult) {
        let onResult = onHistory
        onHistory = nil
        onResult?(result)
    }
}
