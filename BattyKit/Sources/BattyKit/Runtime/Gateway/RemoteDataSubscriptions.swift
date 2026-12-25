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
    /// The server wants a sign-in, or this Mac isn't paired with it. Not
    /// final: nothing is asked until the user signs in or pairs again, and
    /// then `opened` follows.
    case needsUser(RemoteTerminalError)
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
    private let subscriptions = NSHashTable<GatewayRemoteDataSubscription>.weakObjects()
    /// What the user did so far, so that a subscription which asked before it
    /// and hears the answer after it asks once more.
    fileprivate var signIns = 0
    fileprivate var pairedPins: (loads: Int, pins: Set<String>) = (0, [])

    init(client: GatewayClient, network: RemoteNetworkCoordinator? = nil, isEnabled: @escaping @MainActor () -> Bool) {
        self.client = client
        self.network = network
        self.isEnabled = isEnabled
    }

    public func subscribe(server: RemoteServerRef, open: DataOpen, paused: Bool,
                          onEvent: @escaping @MainActor (RemoteDataEvent) -> Void) -> (any RemoteDataSubscription)? {
        guard isEnabled() else { return nil }
        let subscription = GatewayRemoteDataSubscription(client: client, server: server, open: open, paused: paused, network: network, owner: self, onEvent: onEvent)
        subscriptions.add(subscription)
        return subscription
    }

    /// The user signed in to `account`: opens what waited for that, once.
    func signedIn(_ account: GatewayAccountKey) {
        signIns += 1
        reopen { $0 == .signIn(account) || $0 == .signIn(nil) }
    }

    /// The list of paired servers was loaded: opens what waited for one that
    /// is in it, once for each load.
    func serversLoaded(pins: Set<String>) {
        pairedPins = (pairedPins.loads + 1, pins)
        reopen { if case .pairing(let pin) = $0 { pins.contains(pin) } else { false } }
    }

    private func reopen(_ isMet: (GatewayRemoteDataSubscription.Wait) -> Bool) {
        guard isEnabled() else { return }
        for subscription in subscriptions.allObjects.sorted(by: { $0.subscriptionID < $1.subscriptionID }) {
            if let wait = subscription.wait, isMet(wait) { subscription.reopen() }
        }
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

    /// What the user has to do before the server is asked again.
    enum Wait: Equatable {
        /// Nil when the server didn't say for which account.
        case signIn(GatewayAccountKey?)
        case pairing(pin: String)
    }

    /// Another one after each `reopen()`.
    private(set) var subscriptionID: UInt64
    private var handle: GatewayDataHandle
    private let client: GatewayClient
    private let server: RemoteServerRef
    private let open: DataOpen
    private var serverName: String { server.name }
    private var label: String { "\(open.service)/\(open.version) #\(subscriptionID) on \(server.logLabel)" }
    private var onEvent: (@MainActor (RemoteDataEvent) -> Void)?
    private(set) var isPaused: Bool
    private(set) var isCancelled = false
    private var isEnded = false
    private(set) var wait: Wait?
    private weak var owner: GatewayRemoteData?
    /// The owner's counts when this was last opened.
    private var openedAfter: (signIns: Int, loads: Int) = (0, 0)
    /// Keeps the network watched while the subscription lives; the gateway
    /// reconnects it when the network comes back. A lost connection to the
    /// gateway itself is `GatewayClient`'s to retry.
    private let network: RemoteNetworkCoordinator?
    private let presence = RemoteNetworkPresence()

    init(client: GatewayClient, server: RemoteServerRef, open: DataOpen, paused: Bool, network: RemoteNetworkCoordinator? = nil,
         owner: GatewayRemoteData? = nil, onEvent: @escaping @MainActor (RemoteDataEvent) -> Void) {
        let target = Target()
        handle = Self.openHandle(client, server, open, paused: paused, for: target)
        subscriptionID = handle.subscriptionID
        self.client = client
        self.server = server
        self.open = open
        self.owner = owner
        self.onEvent = onEvent
        isPaused = paused
        self.network = network
        target.subscription = self
        noteOpened()
    }

    deinit {
        handle.close()
        network?.unregister(presence)
    }

    /// The client calls the handler on its queue, in order; main-queue hops
    /// keep that order. The caller sets `target`'s subscription before any hop
    /// can run.
    private static func openHandle(_ client: GatewayClient, _ server: RemoteServerRef, _ open: DataOpen, paused: Bool, for target: Target) -> GatewayDataHandle {
        client.openData(target: server.target, open: open, paused: paused) { event in
            DispatchQueue.main.async { MainActor.assumeIsolated { target.subscription?.receive(event) } }
        }
    }

    private func noteOpened() {
        openedAfter = (owner?.signIns ?? 0, owner?.pairedPins.loads ?? 0)
        network?.register(presence)
        logger.info("subscribe \(self.label, privacy: .public)\(self.isPaused ? " paused" : "", privacy: .public)")
    }

    /// Asks the server again, after the user did what `wait` names.
    func reopen() {
        guard !isCancelled, wait != nil else { return }
        wait = nil
        let target = Target()
        target.subscription = self
        handle = Self.openHandle(client, server, open, paused: isPaused, for: target)
        subscriptionID = handle.subscriptionID
        noteOpened()
    }

    /// Whether the user did what `wait` names since the last open.
    private func isAlreadyMet(_ wait: Wait) -> Bool {
        guard let owner else { return false }
        return switch wait {
        case .signIn: owner.signIns != openedAfter.signIns
        case .pairing(let pin): owner.pairedPins.loads != openedAfter.loads && owner.pairedPins.pins.contains(pin)
        }
    }

    private func wait(for reason: GatewayDataEnded.Reason, _ error: RemoteTerminalError) -> Wait? {
        switch error.kind {
        case .signInRequired, .signInRejected, .recentSignInRequired:
            switch reason {
            case .disconnected(.signInRequired(let needed)), .failed(.signInRequired(let needed)): .signIn(GatewayAccountKey(needed.account))
            default: .signIn(nil)
            }
        case .notPaired: .pairing(pin: server.pin)
        default: nil
        }
    }

    func setPaused(_ paused: Bool) {
        guard !isCancelled, !isEnded, paused != isPaused else { return }
        isPaused = paused
        guard wait == nil else { return }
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
        guard !isCancelled, !isEnded, wait == nil, let onEvent else { return }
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
            network?.unregister(presence)
            let error = RemoteTerminalError(dataEnded: reason, serverName: serverName)
            if owner != nil, let wait = wait(for: reason, error) {
                logger.notice("waiting for the user \(self.label, privacy: .public): \(error.kind.rawValue, privacy: .public)")
                self.wait = wait
                if isAlreadyMet(wait) { reopen() } else { onEvent(.needsUser(error)) }
                return
            }
            isEnded = true
            self.onEvent = nil
            logger.notice("ended \(self.label, privacy: .public): \(error.kind.rawValue, privacy: .public)")
            onEvent(.ended(error))
        }
    }
}
