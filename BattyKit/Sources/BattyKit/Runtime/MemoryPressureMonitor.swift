// MemoryPressureMonitor.swift

import Dispatch
import Foundation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "MemoryPressureMonitor")

public enum MemoryPressureLevel: Sendable, Equatable, CustomStringConvertible {
    case normal, warning, critical

    init(_ event: DispatchSource.MemoryPressureEvent) {
        if event.contains(.critical) {
            self = .critical
        } else if event.contains(.warning) {
            self = .warning
        } else {
            self = .normal
        }
    }

    var isElevated: Bool { self != .normal }

    public var description: String {
        switch self {
        case .normal: "normal"
        case .warning: "warning"
        case .critical: "critical"
        }
    }
}

protocol MemoryPressureEventSource: AnyObject {
    func start(_ handler: @escaping @MainActor (MemoryPressureLevel) -> Void)
    func cancel()
}

final class DispatchMemoryPressureEventSource: MemoryPressureEventSource {
    private var source: DispatchSourceMemoryPressure?

    func start(_ handler: @escaping @MainActor (MemoryPressureLevel) -> Void) {
        guard source == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        source.setEventHandler { [weak source] in
            guard let source else { return }
            let level = MemoryPressureLevel(source.data)
            MainActor.assumeIsolated { handler(level) }
        }
        self.source = source
        source.resume()
    }

    func cancel() {
        source?.cancel()
        source = nil
    }
}

/// Redraws every on-screen terminal when the system's memory pressure level
/// changes, and keeps redrawing while it stays elevated: under pressure the
/// window server can purge the IOSurface holding a terminal's last frame, and
/// an idle terminal would otherwise show whatever is behind the window until
/// something forces a new frame. On an elevated level it also drops caches
/// that are rebuilt on demand.
@MainActor
public final class MemoryPressureMonitor {
    /// DispatchSource fires only on a level change, but purges keep
    /// happening while the level stays at warning.
    static let repeatInterval: Duration = .seconds(3)

    public static let shared = MemoryPressureMonitor(
        redraw: { TerminalHostStore.shared.redrawVisibleSurfaces() },
        release: { _ = AppStateStore.shared.releaseMemoryForPressure() }
    )

    private let source: MemoryPressureEventSource
    private let clock: SchedulingClock
    private let redraw: @MainActor () -> Int
    private let release: @MainActor () -> Void
    private var started = false
    private var repeatTask: Task<Void, Never>?

    init(
        source: MemoryPressureEventSource = DispatchMemoryPressureEventSource(),
        clock: SchedulingClock = SystemClock(),
        redraw: @escaping @MainActor () -> Int,
        release: @escaping @MainActor () -> Void
    ) {
        self.source = source
        self.clock = clock
        self.redraw = redraw
        self.release = release
    }

    public func start() {
        guard !started else { return }
        started = true
        source.start { [weak self] level in self?.handle(level) }
    }

    func handle(_ level: MemoryPressureLevel) {
        let count = redraw()
        logger.notice("memory pressure level=\(level.description, privacy: .public) redrew=\(count, privacy: .public) surfaces released=\(level.isElevated, privacy: .public)")
        if level.isElevated {
            release()
            armRepeat()
        } else {
            repeatTask?.cancel()
            repeatTask = nil
        }
    }

    var isRepeatingForTesting: Bool { repeatTask != nil }

    private func armRepeat() {
        guard repeatTask == nil else { return }
        let clock = clock
        repeatTask = Task { [weak self] in
            while true {
                await clock.sleep(for: Self.repeatInterval)
                guard !Task.isCancelled, let self else { return }
                let count = self.redraw()
                logger.debug("memory pressure repeat redrew=\(count, privacy: .public) surfaces")
            }
        }
    }
}
