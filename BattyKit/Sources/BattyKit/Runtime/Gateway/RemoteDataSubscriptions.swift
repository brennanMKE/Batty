// RemoteDataSubscriptions.swift

import BelfryProtocol
import Foundation
import GatewayProtocol
import OSLog

// Callers drive `setPaused` from `PaneContentLifecycle.setVisible` (an event
// transition), never from `body`, `onAppear`, geometry or focus callbacks
// (`docs/swiftui-observation-rules.md`). Pausing and cancelling only send a
// gateway message and set this file's own unobserved flags.

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "RemoteDataSubscriptions")

/// What a remote data subscription reports, on the main actor, in order.
public nonisolated enum RemoteDataEvent: Sendable, Equatable {
    /// The server opened the subscription; again after every reconnect.
    case opened(DataOpened)
    /// Belfry's payload, as the server sent it.
    case snapshot(seq: UInt64, json: Data)
    /// A log batch; `droppedHere` counts records the gateway dropped for this
    /// subscriber since the last batch it delivered.
    case events(seq: UInt64, json: Data, droppedHere: UInt64)
    /// The connection to the server, or to BattyGateway itself, dropped; the
    /// subscription is still alive and `opened` follows. With `retrying`
    /// false it waits for a resume.
    case interrupted(RemoteTerminalError, attempt: Int, retrying: Bool)
    /// The server refused the open for want of a permission. Not final: the
    /// subscription stays, and `opened` follows if the server's permissions
    /// change to allow it.
    case notPermitted(RemoteTerminalError)
    /// Final; nothing follows.
    case ended(RemoteTerminalError)
}

/// Opens Belfry data subscriptions on paired servers through BattyGateway.
///
/// A remote view source keeps one subscription per Belfry topic and maps a
/// local source contract straight onto it. For `SystemMetricsSource`:
///
/// | `SystemMetricsSource` | `RemoteDataSubscription` |
/// |---|---|
/// | `start(interval:paused:onSnapshot:)` | `subscribe(..., paused:)`, with `interval` in the open's params |
/// | `setPaused` | `setPaused` |
/// | `stop` | `cancel` |
/// | `refresh` | returns at once: the server pushes |
///
/// Every delivery is a main-actor call. No payload is delivered while paused,
/// and a resume brings one fresh snapshot. Nothing at all is delivered after
/// `cancel()` returns. Every Pane that shows a server opens its own
/// subscription and the gateway shares identical ones, so a shared Belfry
/// subscription pauses only when every Pane, in every Window, is hidden.
@MainActor
public protocol RemoteDataSubscribing: AnyObject {
    /// Nil, with nothing sent and no channel opened, while the remote views
    /// gate is closed.
    func subscribe(server: RemoteServerRef, open: DataOpen, paused: Bool,
                   onEvent: @escaping @MainActor (RemoteDataEvent) -> Void) -> (any RemoteDataSubscription)?
}

@MainActor
public protocol RemoteDataSubscription: AnyObject {
    /// Idempotent; one gateway message per change. While paused no snapshot
    /// or log batch is delivered; lifecycle events (`opened`, `interrupted`,
    /// `ended`) still are.
    func setPaused(_ paused: Bool)
    /// Final, synchronous and idempotent. No event is delivered after it returns.
    func cancel()
    /// Sends `request` on this subscription and returns the server's answer.
    /// A `.cancelled` error means the subscription closed or ended under the
    /// request; treat it as silent, not as an error to show.
    func request(_ request: DataRequest) async throws(RemoteTerminalError) -> JSONValue
}

/// The app's `RemoteDataSubscribing`. `subscribe` is the `remoteViews` gate
/// site for data subscriptions (`docs/feature-flags.md`).
@MainActor
public final class GatewayRemoteData: RemoteDataSubscribing {
    public static let shared = GatewayRemoteData(client: .shared, network: .shared) {
        SettingsPreference.remoteViewsEnabled(flags: .resolved(), defaults: .standard,
                                              hasPairedServer: !RemoteServerDirectory.shared.servers.isEmpty)
    }

    private let client: GatewayClient
    private let network: RemoteNetworkCoordinator?
    private let isEnabled: @MainActor () -> Bool

    init(client: GatewayClient, network: RemoteNetworkCoordinator? = nil, isEnabled: @escaping @MainActor () -> Bool) {
        self.client = client
        self.network = network
        self.isEnabled = isEnabled
    }

    public func subscribe(server: RemoteServerRef, open: DataOpen, paused: Bool,
                          onEvent: @escaping @MainActor (RemoteDataEvent) -> Void) -> (any RemoteDataSubscription)? {
        guard isEnabled() else { return nil }
        return GatewayRemoteDataSubscription(client: client, server: server, open: open, paused: paused, network: network, onEvent: onEvent)
    }
}

/// One subscription over `GatewayClient`. Releasing it without `cancel()`
/// closes the gateway subscription too.
@MainActor
final class GatewayRemoteDataSubscription: RemoteDataSubscription {
    /// Lets the client's events find the subscription without keeping it alive.
    @MainActor private final class Target {
        weak var subscription: GatewayRemoteDataSubscription?
    }

    let subscriptionID: UInt64
    private let handle: GatewayDataHandle
    private let serverName: String
    private let label: String
    private var onEvent: (@MainActor (RemoteDataEvent) -> Void)?
    private(set) var isPaused: Bool
    private(set) var isCancelled = false
    private var isEnded = false
    /// Keeps the network watched while the subscription lives; the gateway
    /// reconnects it when the network comes back. A lost connection to the
    /// gateway itself is `GatewayClient`'s to retry.
    private let network: RemoteNetworkCoordinator?
    private let presence = RemoteNetworkPresence()

    init(client: GatewayClient, server: RemoteServerRef, open: DataOpen, paused: Bool, network: RemoteNetworkCoordinator? = nil,
         onEvent: @escaping @MainActor (RemoteDataEvent) -> Void) {
        let target = Target()
        // The client calls this on its queue, in order; main-queue hops keep
        // that order. `target` is set below, before any hop can run.
        handle = client.openData(target: server.target, open: open, paused: paused) { event in
            DispatchQueue.main.async { MainActor.assumeIsolated { target.subscription?.receive(event) } }
        }
        subscriptionID = handle.subscriptionID
        serverName = server.name
        label = "\(open.service)/\(open.version) #\(handle.subscriptionID) on \(server.logLabel)"
        self.onEvent = onEvent
        isPaused = paused
        self.network = network
        target.subscription = self
        network?.register(presence)
        logger.info("subscribe \(self.label, privacy: .public)\(paused ? " paused" : "", privacy: .public)")
    }

    deinit {
        handle.close()
        network?.unregister(presence)
    }

    func setPaused(_ paused: Bool) {
        guard !isCancelled, !isEnded, paused != isPaused else { return }
        isPaused = paused
        paused ? handle.pause() : handle.resume()
    }

    func cancel() {
        guard !isCancelled else { return }
        isCancelled = true
        onEvent = nil
        handle.close()
        network?.unregister(presence)
        logger.info("cancel \(self.label, privacy: .public)")
    }

    func request(_ request: DataRequest) async throws(RemoteTerminalError) -> JSONValue {
        guard !isCancelled else {
            throw RemoteTerminalError(.other("cancelled"), operation: .data, serverName: serverName)
        }
        do {
            return try await handle.request(request)
        } catch {
            throw RemoteTerminalError(error, operation: .data, serverName: serverName)
        }
    }

    private func receive(_ event: GatewayDataEvent) {
        guard !isCancelled, !isEnded, let onEvent else { return }
        switch event {
        case .opened(let opened, _):
            onEvent(.opened(opened))
        case .payload(let payload):
            guard !isPaused else { return }
            switch payload.kind {
            case .snapshot: onEvent(.snapshot(seq: payload.seq, json: payload.json))
            case .events: onEvent(.events(seq: payload.seq, json: payload.json, droppedHere: payload.droppedHere))
            }
        case .interrupted(let interrupted):
            if case .dataRequestFailed(let refusal) = interrupted.error {
                let error = RemoteTerminalError(dataEnded: .refused(refusal), serverName: serverName)
                if error.serverCode == DataErrorCode.notPermitted.rawValue {
                    logger.notice("not permitted \(self.label, privacy: .public); waiting")
                    onEvent(.notPermitted(error))
                    return
                }
            }
            var error = RemoteTerminalError(interrupted.error, operation: .data, serverName: serverName)
            // Views say "Reconnecting" for a busy server, which is wrong while nothing is retried.
            if error.kind == .serverBusy, !interrupted.retrying {
                error = RemoteTerminalError(.dataSubscriptionNotLive, operation: .data, serverName: serverName)
            }
            logger.notice("interrupted \(self.label, privacy: .public): \(error.kind.rawValue, privacy: .public), attempt \(interrupted.attempt, privacy: .public)")
            onEvent(.interrupted(error, attempt: interrupted.attempt, retrying: interrupted.retrying))
        case .ended(let reason):
            isEnded = true
            self.onEvent = nil
            network?.unregister(presence)
            let error = RemoteTerminalError(dataEnded: reason, serverName: serverName)
            logger.notice("ended \(self.label, privacy: .public): \(error.kind.rawValue, privacy: .public)")
            onEvent(.ended(error))
        }
    }
}
