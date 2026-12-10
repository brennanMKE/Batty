// RemoteNetworkEvents.swift

import AppKit
import Foundation
import Network
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "RemoteNetworkEvents")

/// The Mac's network path as remote Tabs care about it.
nonisolated struct RemoteNetworkPath: Sendable, Equatable {
    var satisfied: Bool
    /// The available interfaces' names and types, sorted, so a Tailscale
    /// `utun` coming or going, or a move from Wi-Fi to Ethernet, changes it.
    var signature: String
}

nonisolated enum RemoteNetworkEvent: Sendable, Equatable {
    case path(RemoteNetworkPath)
    case willSleep
    case didWake
}

/// What tells remote Tabs the network changed: `SystemRemoteNetworkEvents`
/// in the app, a scripted fake in tests.
nonisolated protocol RemoteNetworkEventSource: AnyObject, Sendable {
    /// Starts reporting to `handler`, from any thread. Called once per run.
    func start(_ handler: @escaping @Sendable (RemoteNetworkEvent) -> Void)
    func stop()
}

/// `NWPathMonitor` and the workspace's sleep and wake notifications. Neither
/// browses or connects, so neither shows a permission prompt.
nonisolated final class SystemRemoteNetworkEvents: RemoteNetworkEventSource, @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "co.sstools.Batty.RemoteNetworkEvents")
    private var monitor: NWPathMonitor?
    private var observers: [NSObjectProtocol] = []

    init() {}

    func start(_ handler: @escaping @Sendable (RemoteNetworkEvent) -> Void) {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            handler(.path(Self.describe(path)))
        }
        let center = NSWorkspace.shared.notificationCenter
        let sleep = center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: nil) { _ in handler(.willSleep) }
        let wake = center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { _ in handler(.didWake) }
        let previous = lock.withLock { () -> (NWPathMonitor?, [NSObjectProtocol]) in
            defer {
                self.monitor = monitor
                observers = [sleep, wake]
            }
            return (self.monitor, observers)
        }
        Self.tearDown(previous)
        monitor.start(queue: queue)
        logger.notice("watching the network")
    }

    func stop() {
        let previous = lock.withLock { () -> (NWPathMonitor?, [NSObjectProtocol]) in
            defer {
                monitor = nil
                observers = []
            }
            return (monitor, observers)
        }
        Self.tearDown(previous)
        if previous.0 != nil { logger.notice("stopped watching the network") }
    }

    private static func tearDown(_ previous: (NWPathMonitor?, [NSObjectProtocol])) {
        previous.0?.cancel()
        for observer in previous.1 { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    }

    static func describe(_ path: NWPath) -> RemoteNetworkPath {
        let interfaces = path.availableInterfaces.map { "\($0.name):\(String(describing: $0.type))" }.sorted()
        return RemoteNetworkPath(satisfied: path.status == .satisfied, signature: interfaces.joined(separator: ","))
    }
}
