// RemotePromptAlerts.swift

import BattyChannelCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import Observation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "RemotePromptAlerts")

/// Follows the permission prompts on the screens of the paired servers that
/// Batty is connected to anyway (Belfry's `prompts/1`). It only listens: nothing
/// here answers a prompt, or asks a server to do anything but tell of them.
///
/// Each snapshot is the whole state, and `PromptLedger` finds what is new in it.
/// Only a snapshot changes what is known: a lost connection, a refusal or an end
/// says nothing about the prompts.
///
/// Every write comes from a subscription's event or from `update()`, which is
/// called from events and user actions, never from a view body.
@MainActor
@Observable
final class RemotePromptAlerts {
    /// One opened subscription. Events of an earlier one are dropped.
    private final class Following {
        var subscription: (any RemoteDataSubscription)?
    }

    nonisolated static let capability = "\(DataServiceName.prompts)/\(PromptsService.version)"
    nonisolated static let open = DataOpen(service: DataServiceName.prompts, version: PromptsService.version, topic: PromptsService.topic)
    /// Far more than `PromptsService.maxPrompts` prompts need. It is decoded on the main actor.
    nonisolated static let maxSnapshotBytes = 256 << 10

    /// Pin → what the server's detector does, for Settings.
    private(set) var watchers: [String: PromptWatcherState] = [:]

    @ObservationIgnored private let data: any RemoteDataSubscribing
    @ObservationIgnored private let clock: any SchedulingClock
    @ObservationIgnored private let isEnabled: @MainActor () -> Bool
    @ObservationIgnored private let servers: @MainActor () -> [RemoteServerRef]
    /// The servers that Batty is connected to anyway (`RemoteTerminalRegistry.pollablePins()`).
    @ObservationIgnored private let pins: @MainActor () -> [String]
    /// Pin → the server's capabilities; nil while they aren't known.
    @ObservationIgnored private let capabilities: @MainActor (String) -> [String]?

    /// By pin, also while the server ended the subscription and the next try waits.
    @ObservationIgnored private var following: [String: Following] = [:]
    @ObservationIgnored private var endedAt: [String: Duration] = [:]
    /// By pin. Kept for a server that is no longer followed, so that following
    /// it again doesn't ring for the same prompts.
    @ObservationIgnored private var ledgers: [String: PromptLedger] = [:]
    /// By pin: why the newest snapshot may be incomplete.
    @ObservationIgnored private var reasons: [String: PromptWatchReason] = [:]

    /// Something changed for the prompts of `server`, whose clock said `asOf`.
    @ObservationIgnored var onPrompts: ((_ change: PromptLedger.Change, _ server: RemoteServerRef, _ asOf: Date) -> Void)?
    /// The server with this pin isn't followed any more, so nobody will hear
    /// that its prompts are gone: takes its entries away, and returns the ids of
    /// the unread ones.
    @ObservationIgnored var onLeft: ((_ pin: String) -> Set<String>)?
    /// A Tab may have been opened, a server renamed, or its `reason` changed.
    @ObservationIgnored var onChecked: (() -> Void)?

    init(data: any RemoteDataSubscribing, clock: any SchedulingClock, isEnabled: @escaping @MainActor () -> Bool,
         servers: @escaping @MainActor () -> [RemoteServerRef], pins: @escaping @MainActor () -> [String],
         capabilities: @escaping @MainActor (String) -> [String]?) {
        self.data = data
        self.clock = clock
        self.isEnabled = isEnabled
        self.servers = servers
        self.pins = pins
        self.capabilities = capabilities
    }

    func prompt(pin: String, id: String) -> PermissionPrompt? { ledgers[pin]?.prompts[id] }

    func reason(pin: String) -> PromptWatchReason? { reasons[pin] }

    /// Whether an updated server could be followed that can't be now.
    func lacksCapability(pin: String) -> Bool { isEnabled() && capabilities(pin)?.contains(Self.capability) != true }

    /// Follows the servers that are worth it now and leaves the others. Cheap
    /// and idempotent: call it whenever one of the inputs may have changed.
    func update() {
        let paired = isEnabled() ? servers() : []
        let known = Set(following.keys).union(ledgers.keys).union(endedAt.keys)
        for pin in known where !paired.contains(where: { $0.pin == pin }) {
            leave(pin)
            ledgers[pin] = nil
            endedAt[pin] = nil
        }
        guard !paired.isEmpty else { return }
        let pins = Set(pins())
        for server in paired {
            // A followed server stays so while its capabilities aren't known.
            let offers = capabilities(server.pin).map { $0.contains(Self.capability) } ?? (following[server.pin] != nil)
            if pins.contains(server.pin), offers { follow(server) } else { leave(server.pin) }
        }
        onChecked?()
    }

    private func follow(_ server: RemoteServerRef) {
        let pin = server.pin
        guard following[pin]?.subscription == nil else { return }
        if let ended = endedAt[pin], clock.uptime - ended < RemoteTerminalListFeed.retryAfter { return }
        endedAt[pin] = nil
        let opening = Following()
        following[pin] = opening
        opening.subscription = data.subscribe(server: server, open: Self.open, paused: false) { [weak self, weak opening] event in
            guard let self, let opening, following[pin] === opening else { return }
            receive(event, from: server)
        }
        if opening.subscription == nil { endedAt[pin] = clock.uptime }
    }

    private func leave(_ pin: String) {
        guard let left = following.removeValue(forKey: pin) else { return }
        left.subscription?.cancel()
        if watchers[pin] != nil { watchers[pin] = nil }
        reasons[pin] = nil
        let unread = onLeft?(pin) ?? []
        ledgers[pin]?.leave(unread: unread)
    }

    private func receive(_ event: RemoteDataEvent, from server: RemoteServerRef) {
        switch event {
        case .snapshot(_, let json): take(json, from: server)
        case .ended(let error):
            logger.notice("prompts of \(server.pin.prefix(8), privacy: .public): ended, \(error.kind.rawValue, privacy: .public)")
            following[server.pin]?.subscription = nil
            endedAt[server.pin] = clock.uptime
        case .opened, .events, .interrupted, .notPermitted, .needsUser: break
        }
    }

    private func take(_ json: Data, from server: RemoteServerRef) {
        // Switched off a moment ago.
        guard isEnabled() else { return update() }
        let label = server.pin.prefix(8)
        guard json.count <= Self.maxSnapshotBytes, let snapshot = try? BelfryJSON.decoder().decode(PromptsSnapshot.self, from: json) else {
            logger.error("prompts of \(label, privacy: .public): \(json.count, privacy: .public) bytes can't be read")
            return
        }
        if watchers[server.pin] != snapshot.watcher { watchers[server.pin] = snapshot.watcher }
        let change = ledgers[server.pin, default: PromptLedger()].take(snapshot)
        if reasons[server.pin] != snapshot.reason {
            reasons[server.pin] = snapshot.reason
            // It is part of every prompt's text, also of those that didn't change.
            onChecked?()
        }
        guard !change.isEmpty else { return }
        logger.notice("""
            prompts of \(label, privacy: .public): \(change.new.count, privacy: .public) new \(Self.kinds(change.new), privacy: .public), \
            \(change.changed.count, privacy: .public) changed, \(change.returned.count, privacy: .public) back, \(change.gone.count, privacy: .public) gone
            """)
        for case .unknown(let raw) in (change.new + change.changed).map(\.origin) {
            logger.notice("prompts of \(label, privacy: .public): unknown origin \(ChannelText.shortened(ChannelText.clean(raw), to: 40), privacy: .public)")
        }
        onPrompts?(change, server, snapshot.asOf)
    }

    private static func kinds(_ prompts: [PermissionPrompt]) -> String {
        let names = prompts.map { if case .unknown = $0.kind { "other" } else { $0.kind.rawValue } }
        return "[\(names.joined(separator: " "))]"
    }
}
