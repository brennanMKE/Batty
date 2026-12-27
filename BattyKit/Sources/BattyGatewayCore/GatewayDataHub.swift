// GatewayDataHub.swift

import BattyXPCCore
import BelfryClient
import BelfryIdentity
import BelfryProtocol
import Foundation
import GatewayProtocol
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "GatewayDataHub")

/// The app's data subscriptions and the Belfry data connections behind them:
/// one connection per server, kept `linger` after its last subscription ends;
/// one Belfry subscription per server, service, topic and params, shared by
/// every app subscription asking for the same thing. Belfry pauses a shared
/// subscription only when every app subscriber is paused. A dropped
/// connection is reconnected on the #0832 backoff while any subscriber is
/// unpaused, and every live subscription is opened again. One that never got
/// going keeps backing off; only one that delivered data and stayed up
/// `GatewayDataBackoff.healthyAfter` starts again at 1 s. A permissions change
/// (4001) reconnects once at once, and again only after the link is healthy.
/// A connection is opened at one address, after a search for one that answers
/// (`GatewayRelay.locate`), and never beside another to the same server. A
/// search that finds none is one failed attempt.
/// A policy close (1008) ends every subscriber only for a reason that is final
/// (`BelfryPolicyClose`); any other, such as Belfry 0.3.0 still counting this
/// Mac's dead connections, backs off like a lost connection.
/// An open connection whose server stops answering (`GatewayLiveness`) counts as
/// lost after `silenceLimit`: it is closed and reconnected like any other. If that
/// was a mistake, the next one gets twice the time, since a large snapshot on a
/// slow link holds a pong back too.
/// A server that refuses this Mac's certificate is asked again like one that can't be
/// reached, so a new pairing is noticed. The app hears of the refusal once it is
/// confirmed (`GatewayRelay.confirmed`).
/// An open refused `notPermitted` for a service the server's `hello` doesn't
/// offer is parked, not ended: it keeps the link open and is opened again on
/// the link's next reconnect, which a grant causes (4001).
///
/// An open refused for the server's budget of opens and requests (`limit`,
/// `operationBudget`) waits in the link's queue. The hub opens one waiting
/// share at a time, the first after 1 s and each next one 1 s after the last
/// opened, backing off while refused. A share opened meanwhile joins the end,
/// so it can't use up the budget. While the queue isn't empty, a timer runs or
/// its first share is being opened (`continueQueue`).
///
/// A share that was open before a drop and is now refused `perDevice` waits on
/// its own (`waitForSlot`): the server counts this Mac's subscriptions on dead
/// connections too, for up to about 30 s. It is asked again after 1, 2, 4, 8,
/// 16 and 30 s, then ends. Every other refusal ends the subscription at once.
///
/// Confined to `queue`: async Belfry work runs in tasks that hop back, and a
/// generation on each link and share drops stale completions. Belfry calls on
/// one connection (open, pause, resume, close) go out in order, one at a time.
///
/// Logs carry the service name, subscription ids, the pin prefix, codes,
/// durations and byte counts: never params, paths, process names, predicates
/// or payloads.
public nonisolated final class GatewayDataHub: @unchecked Sendable {
    struct SubscriberKey: Hashable {
        var clientID: UInt64
        var subscriptionID: UInt64
    }

    struct ShareKey: Hashable {
        var service: String
        var version: Int
        var topic: String
        /// `JSONValue`'s equality ignores key order, so equal params share.
        var params: JSONValue?

        init(_ open: DataOpen) {
            service = open.service
            version = open.version
            topic = open.topic
            params = open.params
        }
    }

    private final class Subscriber {
        let key: SubscriberKey
        let pin: String
        let share: ShareKey
        let outbox: GatewayDataOutbox
        var paused = false

        init(key: SubscriberKey, pin: String, share: ShareKey, outbox: GatewayDataOutbox) {
            self.key = key
            self.pin = pin
            self.share = share
            self.outbox = outbox
        }
    }

    private enum ShareState {
        case dormant
        case opening
        case live(any BelfryDataSubscribing, pump: Task<Void, Never>)
        /// Refused for want of a permission; opened again on the link's next reconnect.
        case parked(DataError)
        /// Refused for the server's operation budget, or behind a share that was; in its link's `queue`.
        case waiting(DataError)
        /// Refused `perDevice` though it was open before; `timer` asks again.
        case waitingForSlot(DataError, timer: Task<Void, Never>)
    }

    private final class Share: @unchecked Sendable {
        let key: ShareKey
        let open: DataOpen
        var subscribers: [SubscriberKey] = []
        var state: ShareState = .dormant
        var belfryPaused = false
        var latestSnapshot: (seq: UInt64, json: Data)?
        var generation = 0
        var openStarted: ContinuousClock.Instant?
        /// The server opened it at least once.
        var wasOpened = false
        /// `perDevice` refusals in a row on this connection.
        var slotRefusals = 0

        init(key: ShareKey, open: DataOpen) {
            self.key = key
            self.open = open
        }

        var subscription: (any BelfryDataSubscribing)? {
            if case .live(let subscription, _) = state { subscription } else { nil }
        }

        /// The wait for a place on the server is over, whatever comes next.
        func stopSlotWait() {
            slotRefusals = 0
            guard case .waitingForSlot(_, let timer) = state else { return }
            timer.cancel()
            state = .dormant
        }
    }

    private enum LinkState {
        case idle
        /// Looking for an address that answers; nothing is opened yet. Some subscriber is unpaused.
        case searching(Task<Void, Never>)
        case connecting(Task<Void, Never>)
        case live(any BelfryDataLinking, watch: Task<Void, Never>)
        case waiting(Task<Void, Never>)
        case lingering(any BelfryDataLinking, watch: Task<Void, Never>, timer: Task<Void, Never>)
    }

    private final class Link: @unchecked Sendable {
        let pin: String
        /// From the first subscriber; later ones with another address reuse it.
        let target: GatewayServerTarget
        var relay: GatewayRelay
        var shares: [ShareKey: Share] = [:]
        var epoch: String?
        var attempt = 0
        var connectedAt: Date?
        var deliveredPayload = false
        var lastError: GatewayCallError?
        /// The one immediate reconnect after a permissions change is spent until the link is healthy.
        var reconnectedForPermissions = false
        var generation = 0
        /// Bumped by each linger, so a timer from an earlier one never closes the link.
        var lingerToken = 0
        var state: LinkState = .idle
        /// Where the newest connection was opened, or tried.
        var place: (pin: KeyPin, address: GatewayServerAddress)?
        /// Where no connection could be opened since the last one that opened, the newest last.
        /// They are tried after every other address: one can answer the search and open nothing.
        var unopened: [GatewayServerAddress] = []
        /// Shares waiting for the server's operation budget, in turn. Each has an unpaused
        /// subscriber. The first stays here while it is being opened.
        var queue: [Share] = []
        var queueTimer: Task<Void, Never>?
        /// Bumped with each queue timer, so an earlier one never opens a share.
        var queueToken = 0
        /// Budget refusals in a row since a waiting share last opened.
        var queueRefusals = 0
        /// Set while a connection is open.
        var watch: GatewayLiveness.Watch? {
            didSet { oldValue?.end() }
        }
        /// Connections closed as silent, one after the other, since the network changed or the
        /// server really was away.
        var silentLosses = 0
        /// The tail of the Belfry calls on this connection, so they go out in order.
        var chain: Task<Void, Never>?

        init(pin: String, target: GatewayServerTarget, relay: GatewayRelay) {
            self.pin = pin
            self.target = target
            self.relay = relay
        }

        var prefix: String { String(pin.prefix(8)) }

        var connection: (any BelfryDataLinking)? {
            switch state {
            case .live(let connection, _), .lingering(let connection, _, _): connection
            default: nil
            }
        }

        func enqueue(_ body: @escaping @Sendable () async -> Void) {
            let previous = chain
            chain = Task {
                await previous?.value
                await body()
            }
        }
    }

    private enum Outcome {
        case retry(GatewayCallError)
        case reconnectNow(GatewayCallError)
        case final(GatewayDataEnded.Reason)
    }

    private let queue: DispatchQueue
    private let clock: any GatewayClock
    private let liveness: GatewayLiveness
    private let linger: Duration
    private let onDataPulled: (@Sendable (UInt64) -> Void)?
    private var links: [String: Link] = [:]
    /// The newest opening to each server. It ends once the hub has taken or closed its connection,
    /// and the next one waits for that, also when its link is a new one.
    private var openings: [String: Task<Void, Never>] = [:]
    private var subscribers: [SubscriberKey: Subscriber] = [:]
    /// The app said the Mac has no network (or is asleep): a failed link
    /// waits for `networkChanged(online: true)` instead of backing off.
    private var offline = false

    public init(queue: DispatchQueue, clock: any GatewayClock, liveness: GatewayLiveness, linger: Duration = .seconds(30), onDataPulled: (@Sendable (UInt64) -> Void)? = nil) {
        self.queue = queue
        self.clock = clock
        self.liveness = liveness
        self.linger = linger
        self.onDataPulled = onDataPulled
    }

    /// Runs `body` on `queue` with the hub, from a task.
    private func hop(_ body: @escaping @Sendable (GatewayDataHub) -> Void) {
        queue.async { [self] in body(self) }
    }

    /// Like `hop`, and returns once `body` has run.
    private func hopAndWait(_ body: @escaping @Sendable (GatewayDataHub) -> Void) async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                body(self)
                continuation.resume()
            }
        }
    }

    // MARK: - App side

    public func open(_ request: GatewayDataOpen, clientID: UInt64, relay: GatewayRelay, outbox: GatewayDataOutbox) {
        dispatchPrecondition(condition: .onQueue(queue))
        let key = SubscriberKey(clientID: clientID, subscriptionID: request.subscriptionID)
        if subscribers[key] != nil { close(clientID: clientID, subscriptionID: request.subscriptionID) }
        let pin: String
        switch relay.resolve(request.target) {
        case .failure(let error):
            logger.notice("\(request.open.service, privacy: .public) subscription \(request.subscriptionID, privacy: .public) not opened: \(GatewayRelay.summary(error), privacy: .public)")
            outbox.end(GatewayDataEnded(subscriptionID: request.subscriptionID, reason: .failed(error)))
            return
        case .success(let resolved):
            pin = resolved.pin.hex.lowercased()
        }
        let link = links[pin] ?? {
            let link = Link(pin: pin, target: request.target, relay: relay)
            links[pin] = link
            return link
        }()
        link.relay = relay
        let shareKey = ShareKey(request.open)
        let share: Share
        let isNew: Bool
        if let existing = link.shares[shareKey] {
            share = existing
            isNew = false
        } else {
            let cap = link.connection?.limits.subscriptionsPerConnection ?? DataLimits.standard.subscriptionsPerConnection
            guard link.shares.count < cap else {
                logger.notice("\(request.open.service, privacy: .public) subscription \(request.subscriptionID, privacy: .public) to \(link.prefix, privacy: .public) refused: \(cap, privacy: .public) subscriptions already")
                outbox.end(GatewayDataEnded(subscriptionID: request.subscriptionID,
                                            reason: .refused(DataError(code: .limit, message: "too many subscriptions to this server",
                                                                               reason: DataErrorReason.perConnectionSubscriptions))))
                if link.shares.isEmpty { sharesChanged(link) }
                return
            }
            share = Share(key: shareKey, open: request.open)
            link.shares[shareKey] = share
            isNew = true
        }
        let subscriber = Subscriber(key: key, pin: pin, share: shareKey, outbox: outbox)
        subscriber.paused = request.paused
        subscribers[key] = subscriber
        share.subscribers.append(key)
        logger.info("\(request.open.service, privacy: .public) subscription \(request.subscriptionID, privacy: .public) to \(link.prefix, privacy: .public): \(isNew ? "new" : "shared", privacy: .public)")
        switch link.state {
        case .idle:
            if !subscriber.paused { connect(link) }
        case .lingering(let connection, let watch, let timer):
            timer.cancel()
            link.lingerToken += 1
            link.state = .live(connection, watch: watch)
            openShare(share, on: link)
        case .live:
            switch share.state {
            case .dormant: openOrQueue(share, on: link)
            case .opening: break
            case .live(let subscription, _): join(subscriber, share: share, link: link, subscription: subscription)
            case .parked(let refusal): subscriber.outbox.send(parkedInterruption(refusal, for: subscriber))
            case .waiting(let refusal):
                subscriber.outbox.send(waitingInterruption(refusal, attempt: link.queueRefusals, for: subscriber))
            case .waitingForSlot(let refusal, _):
                subscriber.outbox.send(waitingInterruption(refusal, attempt: share.slotRefusals, for: subscriber))
            }
        case .searching, .connecting:
            break
        case .waiting:
            if let error = link.lastError {
                outbox.send(.dataInterrupted(GatewayDataInterrupted(subscriptionID: key.subscriptionID, error: error, attempt: link.attempt, retrying: true)))
            }
        }
    }

    public func pause(clientID: UInt64, subscriptionID: UInt64) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let subscriber = subscribers[SubscriberKey(clientID: clientID, subscriptionID: subscriptionID)], !subscriber.paused else { return }
        subscriber.paused = true
        subscriber.outbox.remove(subscriptionID)
        guard let (link, share) = location(of: subscriber) else { return }
        pauseBelfryIfIdle(share, on: link)
        stopWaitingIfIdle(share, on: link)
        stopRetryIfIdle(link)
    }

    public func resume(clientID: UInt64, subscriptionID: UInt64) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let subscriber = subscribers[SubscriberKey(clientID: clientID, subscriptionID: subscriptionID)], subscriber.paused else { return }
        subscriber.paused = false
        guard let (link, share) = location(of: subscriber) else { return }
        switch share.state {
        case .live(let subscription, _):
            if share.belfryPaused {
                share.belfryPaused = false
                link.enqueue { await subscription.resume() }
            } else if let latest = share.latestSnapshot {
                put(latest.seq, latest.json, kind: .snapshot, to: subscriber)
            }
        case .opening, .parked, .waiting, .waitingForSlot:
            break
        case .dormant:
            switch link.state {
            case .live: openOrQueue(share, on: link)
            case .idle: connect(link)
            case .searching, .connecting, .waiting, .lingering: break
            }
        }
    }

    /// Ends one subscription; nothing is sent to the app.
    public func close(clientID: UInt64, subscriptionID: UInt64) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let subscriber = subscribers.removeValue(forKey: SubscriberKey(clientID: clientID, subscriptionID: subscriptionID)) else { return }
        subscriber.outbox.remove(subscriptionID)
        detach(subscriber)
    }

    /// The app client went away: its subscriptions end without a message.
    public func removeClient(_ clientID: UInt64) {
        dispatchPrecondition(condition: .onQueue(queue))
        for key in subscribers.keys where key.clientID == clientID {
            close(clientID: clientID, subscriptionID: key.subscriptionID)
        }
    }

    /// No app is left: closes every connection that only lingers, now.
    public func closeIdleLinks() {
        dispatchPrecondition(condition: .onQueue(queue))
        for link in links.values where link.shares.isEmpty {
            logger.info("data connection to \(link.prefix, privacy: .public) closed: no app is left")
            remove(link)
        }
    }

    /// The server was unpaired: its subscriptions end as not paired.
    public func endServer(pin: String) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let link = links[pin.lowercased()] else { return }
        finish(link, .failed(.notPaired(pin: pin)))
    }

    /// The app's network signal. Offline: every waiting retry and every search
    /// stops, and its subscribers hear the link isn't retrying. Online: every
    /// link that failed or isn't connected yet starts over now, its backoff too,
    /// if it has an unpaused subscriber; a try begun on the old network may wait
    /// at an address that is gone. A live link asks again now for its first waiting share and
    /// for each that waits for a place, their waits started over too. Other live
    /// and lingering links are left alone; `GatewayLiveness` asks whether they still work.
    public func networkChanged(online: Bool) {
        dispatchPrecondition(condition: .onQueue(queue))
        offline = !online
        if !online {
            var parked = 0
            for link in links.values {
                if link.lastError?.isDeviceRefused == true { link.lastError = GatewayCallError(URLError(.notConnectedToInternet)) }
                switch link.state {
                case .waiting(let task):
                    task.cancel()
                case .searching(let task):
                    task.cancel()
                    link.attempt = max(link.attempt, 1)
                    link.lastError = link.lastError ?? GatewayCallError(URLError(.notConnectedToInternet))
                default:
                    continue
                }
                link.generation += 1
                link.state = .idle
                parked += 1
                notifyInterrupted(link, retrying: false)
            }
            logger.notice("network changed: online=false; \(parked, privacy: .public) links stop retrying")
            return
        }
        var reconnecting = 0
        for link in links.values {
            link.unopened = []
            link.silentLosses = 0
            guard hasUnpaused(link) else {
                // A resume then connects, instead of waiting for this try.
                if case .connecting(let task) = link.state {
                    task.cancel()
                    link.generation += 1
                    link.state = .idle
                }
                continue
            }
            switch link.state {
            case .live:
                if !link.queue.isEmpty {
                    link.queueRefusals = 0
                    openFirstWaiting(link)
                }
                for share in link.shares.values {
                    guard case .waitingForSlot = share.state else { continue }
                    share.stopSlotWait()
                    openOrQueue(share, on: link)
                }
                continue
            case .waiting(let task), .searching(let task), .connecting(let task):
                task.cancel()
                link.generation += 1
            case .idle where link.lastError != nil:
                break
            default:
                continue
            }
            link.state = .idle
            link.attempt = 0
            reconnecting += 1
            connect(link)
        }
        logger.notice("network changed: online=true; reconnecting \(reconnecting, privacy: .public) links")
    }

    private func notifyInterrupted(_ link: Link, retrying: Bool) {
        guard let error = link.lastError else { return }
        for share in link.shares.values {
            for subscriber in all(share) {
                subscriber.outbox.send(.dataInterrupted(GatewayDataInterrupted(subscriptionID: subscriber.key.subscriptionID, error: error,
                                                                                attempt: link.attempt, retrying: retrying)))
            }
        }
    }

    /// Runs a request on the subscription's Belfry subscription. Call from any task.
    public func request(clientID: UInt64, subscriptionID: UInt64, _ request: DataRequest) async -> GatewayResult {
        let key = SubscriberKey(clientID: clientID, subscriptionID: subscriptionID)
        let subscription: (any BelfryDataSubscribing)? = await withCheckedContinuation { continuation in
            queue.async { [self] in
                guard let subscriber = subscribers[key], let (_, share) = location(of: subscriber) else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: share.subscription)
            }
        }
        guard let subscription else { return .failure(.dataSubscriptionNotLive) }
        do {
            return .success(.dataResponse(try await subscription.request(request)))
        } catch BelfryDataError.requestFailed(let error) {
            logger.notice("request on subscription \(subscriptionID, privacy: .public) failed: \(error.code.rawValue, privacy: .public)")
            return .failure(.dataRequestFailed(error))
        } catch BelfryDataError.closed {
            return .failure(.other("cancelled"))
        } catch BelfryDataError.ended(let ended) {
            logger.notice("request on subscription \(subscriptionID, privacy: .public) ended: \(ended.reason.rawValue, privacy: .public)")
            return .failure(.other("cancelled"))
        } catch BelfryDataError.disconnected {
            return .failure(.dataSubscriptionNotLive)
        } catch {
            return .failure(GatewayCallError(error))
        }
    }

    // MARK: - Subscribers

    private func location(of subscriber: Subscriber) -> (Link, Share)? {
        guard let link = links[subscriber.pin], let share = link.shares[subscriber.share] else { return nil }
        return (link, share)
    }

    private func unpaused(_ share: Share) -> [Subscriber] {
        share.subscribers.compactMap { subscribers[$0] }.filter { !$0.paused }
    }

    private func all(_ share: Share) -> [Subscriber] {
        share.subscribers.compactMap { subscribers[$0] }
    }

    private func detach(_ subscriber: Subscriber) {
        guard let (link, share) = location(of: subscriber) else { return }
        share.subscribers.removeAll { $0 == subscriber.key }
        if share.subscribers.isEmpty {
            removeShare(share, from: link, closeBelfry: true)
        } else {
            pauseBelfryIfIdle(share, on: link)
            stopWaitingIfIdle(share, on: link)
        }
        // The views left on the link may all be hidden.
        stopRetryIfIdle(link)
    }

    private func join(_ subscriber: Subscriber, share: Share, link: Link, subscription: any BelfryDataSubscribing) {
        subscriber.outbox.send(.dataOpened(GatewayDataOpened(subscriptionID: subscriber.key.subscriptionID, opened: subscription.opened, epoch: link.epoch ?? "")))
        guard !subscriber.paused else { return }
        if share.belfryPaused {
            share.belfryPaused = false
            link.enqueue { await subscription.resume() }
        } else if let latest = share.latestSnapshot {
            put(latest.seq, latest.json, kind: .snapshot, to: subscriber)
        }
    }

    private func put(_ seq: UInt64, _ json: Data, kind: GatewayDataPayload.Kind, to subscriber: Subscriber) {
        subscriber.outbox.put(subscriptionID: subscriber.key.subscriptionID, kind: kind, seq: seq, json: json)
        onDataPulled?(subscriber.key.subscriptionID)
    }

    /// A snapshot kept while Belfry is paused would be stale when a
    /// subscriber resumes, so it is dropped; the resume brings a fresh one.
    private func pauseBelfryIfIdle(_ share: Share, on link: Link) {
        guard case .live(let subscription, _) = share.state, !share.belfryPaused, unpaused(share).isEmpty else { return }
        share.belfryPaused = true
        share.latestSnapshot = nil
        link.enqueue { await subscription.pause() }
    }

    /// With every subscriber paused, a waiting retry or a search is cancelled; a resume connects.
    private func stopRetryIfIdle(_ link: Link) {
        guard !hasUnpaused(link) else { return }
        switch link.state {
        case .waiting(let task), .searching(let task): task.cancel()
        default: return
        }
        link.generation += 1
        link.state = .idle
        logger.info("data connection to \(link.prefix, privacy: .public): every subscriber is paused, so the retry waits for a resume")
    }

    private func hasUnpaused(_ link: Link) -> Bool {
        link.shares.values.contains { !unpaused($0).isEmpty }
    }

    // MARK: - Shares

    private func openShare(_ share: Share, on link: Link) {
        guard let connection = link.connection, !unpaused(share).isEmpty else { return }
        share.generation += 1
        let generation = share.generation
        let linkGeneration = link.generation
        share.state = .opening
        share.openStarted = .now
        let open = share.open
        link.enqueue { [weak self] in
            do {
                let subscription = try await connection.open(open)
                self?.hop { $0.shareOpened(share, link: link, generation: generation, linkGeneration: linkGeneration, subscription: subscription) }
            } catch {
                self?.hop { $0.shareOpenFailed(share, link: link, generation: generation, error: error) }
            }
        }
    }

    private func isCurrent(_ share: Share, on link: Link, generation: Int) -> Bool {
        links[link.pin] === link && link.shares[share.key] === share && share.generation == generation
    }

    private func shareOpened(_ share: Share, link: Link, generation: Int, linkGeneration: Int, subscription: any BelfryDataSubscribing) {
        guard isCurrent(share, on: link, generation: generation), link.generation == linkGeneration else {
            link.enqueue { await subscription.close() }
            return
        }
        let milliseconds = share.openStarted.map { ($0.duration(to: .now)) / .milliseconds(1) } ?? 0
        logger.info("\(share.open.service, privacy: .public) opened on \(link.prefix, privacy: .public) in \(Int(milliseconds), privacy: .public) ms for \(share.subscribers.count, privacy: .public) subscribers")
        let pump = Task { [weak self] in
            do {
                for try await update in subscription.updates {
                    self?.hop { $0.received(update, share: share, link: link, generation: generation) }
                }
                self?.hop { $0.pumpEnded(share, link: link, generation: generation, error: nil) }
            } catch {
                self?.hop { $0.pumpEnded(share, link: link, generation: generation, error: error) }
            }
        }
        share.state = .live(subscription, pump: pump)
        share.wasOpened = true
        share.slotRefusals = 0
        share.belfryPaused = false
        share.latestSnapshot = nil
        for subscriber in all(share) {
            subscriber.outbox.send(.dataOpened(GatewayDataOpened(subscriptionID: subscriber.key.subscriptionID, opened: subscription.opened, epoch: link.epoch ?? "")))
        }
        pauseBelfryIfIdle(share, on: link)
        if leaveQueue(share, on: link) { continueQueue(link) }
    }

    private func shareOpenFailed(_ share: Share, link: Link, generation: Int, error: any Error) {
        guard isCurrent(share, on: link, generation: generation) else { return }
        switch error {
        case BelfryDataError.refused(let refusal) where refusal.code == .notPermitted && !offers(link, share.open):
            park(share, on: link, refusal)
        case BelfryDataError.refused(let refusal) where refusal.code == .limit && refusal.reason == DataErrorReason.operationBudget:
            refusedForBudget(share, on: link, refusal)
        case BelfryDataError.refused(let refusal) where refusal.code == .limit && refusal.reason == DataErrorReason.perDevice
            && share.wasOpened && share.slotRefusals < Self.slotWaits:
            waitForSlot(share, on: link, refusal)
        case BelfryDataError.refused(let refusal):
            logger.notice("\(share.open.service, privacy: .public) refused on \(link.prefix, privacy: .public): \(refusal.code.rawValue, privacy: .public) \(refusal.message ?? "", privacy: .private)")
            end(share, on: link, .refused(refusal))
        case BelfryDataError.disconnected:
            // The link's watch reconnects.
            share.state = .dormant
            if leaveQueue(share, on: link) { continueQueue(link) }
        default:
            let mapped = GatewayCallError(error)
            logger.notice("\(share.open.service, privacy: .public) open on \(link.prefix, privacy: .public) failed: \(GatewayRelay.summary(mapped), privacy: .public)")
            end(share, on: link, .failed(mapped))
        }
    }

    private func received(_ update: BelfryDataUpdate<Data>, share: Share, link: Link, generation: Int) {
        guard isCurrent(share, on: link, generation: generation) else { return }
        link.watch?.heard()
        guard update.epoch == link.epoch else {
            logger.debug("\(share.open.service, privacy: .public): a payload from an older epoch was dropped")
            return
        }
        link.deliveredPayload = true
        let kind: GatewayDataPayload.Kind = update.kind == .snapshot ? .snapshot : .events
        // Sent before Belfry took the pause: never kept, as it is stale by the resume.
        if kind == .snapshot, !share.belfryPaused { share.latestSnapshot = (update.seq, update.value) }
        logger.debug("\(share.open.service, privacy: .public) seq \(update.seq, privacy: .public): \(update.value.count, privacy: .public) bytes")
        for subscriber in unpaused(share) {
            put(update.seq, update.value, kind: kind, to: subscriber)
        }
    }

    private func pumpEnded(_ share: Share, link: Link, generation: Int, error: (any Error)?) {
        guard isCurrent(share, on: link, generation: generation), let error else { return }
        switch error {
        case BelfryDataError.ended(let ended):
            logger.notice("\(share.open.service, privacy: .public) on \(link.prefix, privacy: .public) ended by the server: \(ended.reason.rawValue, privacy: .public)")
            end(share, on: link, .ended(ended))
        case BelfryDataError.disconnected, BelfryDataError.closed:
            break
        default:
            end(share, on: link, .failed(GatewayCallError(error)))
        }
    }

    /// Without a connection there is no `hello` to judge by, so it doesn't park.
    private func offers(_ link: Link, _ open: DataOpen) -> Bool {
        link.connection?.offers(open) ?? true
    }

    /// Keeps `share` on its link, so the link stays open for the 4001 a grant brings.
    private func park(_ share: Share, on link: Link, _ refusal: DataError) {
        logger.notice("\(share.open.service, privacy: .public) refused on \(link.prefix, privacy: .public): notPermitted; waiting for a permissions change")
        share.state = .parked(refusal)
        // The server answered the open, so the connection works: a link holding only parked shares turns healthy too.
        link.deliveredPayload = true
        share.belfryPaused = false
        share.latestSnapshot = nil
        if leaveQueue(share, on: link) { continueQueue(link) }
        for subscriber in all(share) {
            subscriber.outbox.send(parkedInterruption(refusal, for: subscriber))
        }
    }

    private func parkedInterruption(_ refusal: DataError, for subscriber: Subscriber) -> GatewayMessage {
        .dataInterrupted(GatewayDataInterrupted(subscriptionID: subscriber.key.subscriptionID, error: .dataRequestFailed(refusal),
                                                attempt: 0, retrying: false))
    }

    // MARK: - Waiting for the operation budget

    /// Opens `share`, or puts it behind the shares that wait already.
    private func openOrQueue(_ share: Share, on link: Link) {
        guard !unpaused(share).isEmpty, let last = link.queue.last else {
            openShare(share, on: link)
            return
        }
        let refusal: DataError = if case .waiting(let refusal) = last.state { refusal } else {
            DataError(code: .limit, reason: DataErrorReason.operationBudget)
        }
        wait(share, on: link, refusal)
    }

    private func refusedForBudget(_ share: Share, on link: Link, _ refusal: DataError) {
        logger.notice("\(share.open.service, privacy: .public) refused on \(link.prefix, privacy: .public): the server's operation budget is used up")
        guard !unpaused(share).isEmpty else {
            share.state = .dormant
            if leaveQueue(share, on: link) { continueQueue(link) }
            return
        }
        // Several shares can be refused at once after a reconnect; that is one refusal in a row.
        if link.queue.isEmpty || link.queue.first === share { link.queueRefusals += 1 }
        wait(share, on: link, refusal)
    }

    private func wait(_ share: Share, on link: Link, _ refusal: DataError) {
        share.state = .waiting(refusal)
        if !link.queue.contains(where: { $0 === share }) { link.queue.append(share) }
        for subscriber in all(share) {
            subscriber.outbox.send(waitingInterruption(refusal, attempt: link.queueRefusals, for: subscriber))
        }
        continueQueue(link)
    }

    /// 1, 2, 4, 8, 16 and 30 s: twice as long as Belfry needs to forget a dead connection.
    private static let slotWaits = 6

    /// Not in the queue: no other share waits for this one's place.
    private func waitForSlot(_ share: Share, on link: Link, _ refusal: DataError) {
        if leaveQueue(share, on: link) { continueQueue(link) }
        guard !unpaused(share).isEmpty else {
            share.stopSlotWait()
            share.state = .dormant
            return
        }
        share.slotRefusals += 1
        let generation = share.generation
        let delay = GatewayDataBackoff.delay(attempt: share.slotRefusals)
        let clock = clock
        let timer = Task { [weak self] in
            await clock.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.hop { $0.slotWaitEnded(share, link: link, generation: generation) }
        }
        share.state = .waitingForSlot(refusal, timer: timer)
        logger.notice("\(share.open.service, privacy: .public) refused on \(link.prefix, privacy: .public): the server still counts this Mac's earlier ones; asking again in \(delay.components.seconds, privacy: .public) s")
        for subscriber in all(share) {
            subscriber.outbox.send(waitingInterruption(refusal, attempt: share.slotRefusals, for: subscriber))
        }
    }

    private func slotWaitEnded(_ share: Share, link: Link, generation: Int) {
        guard isCurrent(share, on: link, generation: generation), case .waitingForSlot = share.state else { return }
        openOrQueue(share, on: link)
    }

    /// Starts the wait before the first waiting share is opened, unless it
    /// runs or that share is being opened; stops it once nothing waits. Called
    /// whenever the queue changes or its first share is no longer being opened.
    private func continueQueue(_ link: Link) {
        guard let first = link.queue.first else {
            clearQueue(link)
            return
        }
        if case .opening = first.state { return }
        guard link.queueTimer == nil else { return }
        link.queueToken += 1
        let token = link.queueToken
        let delay = GatewayDataBackoff.delay(attempt: link.queueRefusals)
        let clock = clock
        link.queueTimer = Task { [weak self] in
            await clock.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.hop { $0.queueWaitEnded(link, token: token) }
        }
        logger.info("data connection to \(link.prefix, privacy: .public): \(link.queue.count, privacy: .public) subscriptions wait for the server's budget; opening one in \(delay.components.seconds, privacy: .public) s")
    }

    private func queueWaitEnded(_ link: Link, token: Int) {
        guard links[link.pin] === link, link.queueToken == token, link.queueTimer != nil else { return }
        openFirstWaiting(link)
    }

    private func openFirstWaiting(_ link: Link) {
        link.queueTimer?.cancel()
        link.queueTimer = nil
        guard let first = link.queue.first else { return }
        if case .opening = first.state { return }
        openShare(first, on: link)
    }

    /// Whether `share` was in the queue. The caller goes on with `continueQueue`.
    /// The refusals in a row were the first share's, so they go with it.
    private func leaveQueue(_ share: Share, on link: Link) -> Bool {
        guard let index = link.queue.firstIndex(where: { $0 === share }) else { return false }
        link.queue.remove(at: index)
        if index == 0 { link.queueRefusals = 0 }
        return true
    }

    private func clearQueue(_ link: Link) {
        link.queueTimer?.cancel()
        link.queueTimer = nil
        link.queue.removeAll()
        link.queueRefusals = 0
    }

    /// A share nobody sees gives up its turn; a resume puts it at the end, or
    /// asks again for its place.
    private func stopWaitingIfIdle(_ share: Share, on link: Link) {
        guard unpaused(share).isEmpty else { return }
        share.stopSlotWait()
        guard case .waiting = share.state else { return }
        share.state = .dormant
        if leaveQueue(share, on: link) { continueQueue(link) }
    }

    private func waitingInterruption(_ refusal: DataError, attempt: Int, for subscriber: Subscriber) -> GatewayMessage {
        .dataInterrupted(GatewayDataInterrupted(subscriptionID: subscriber.key.subscriptionID, error: .dataRequestFailed(refusal),
                                                attempt: max(attempt, 1), retrying: true))
    }

    /// Ends every subscriber of `share` with `reason`.
    private func end(_ share: Share, on link: Link, _ reason: GatewayDataEnded.Reason) {
        for subscriber in all(share) {
            subscribers[subscriber.key] = nil
            subscriber.outbox.end(GatewayDataEnded(subscriptionID: subscriber.key.subscriptionID, reason: reason))
        }
        share.subscribers.removeAll()
        removeShare(share, from: link, closeBelfry: true)
    }

    private func removeShare(_ share: Share, from link: Link, closeBelfry: Bool) {
        link.shares[share.key] = nil
        share.generation += 1
        share.stopSlotWait()
        if case .live(let subscription, let pump) = share.state {
            pump.cancel()
            if closeBelfry { link.enqueue { await subscription.close() } }
        }
        share.state = .dormant
        if leaveQueue(share, on: link) { continueQueue(link) }
        sharesChanged(link)
    }

    // MARK: - Links

    private func sharesChanged(_ link: Link) {
        guard link.shares.isEmpty, links[link.pin] === link else { return }
        switch link.state {
        case .live(let connection, let watch):
            link.lingerToken += 1
            let token = link.lingerToken
            let clock = clock
            let linger = linger
            let timer = Task { [weak self] in
                await clock.sleep(for: linger)
                guard !Task.isCancelled else { return }
                self?.hop { $0.lingerEnded(link, token: token) }
            }
            link.state = .lingering(connection, watch: watch, timer: timer)
            logger.info("data connection to \(link.prefix, privacy: .public) idle; closing in \(self.linger.components.seconds, privacy: .public) s")
        case .searching(let task), .connecting(let task), .waiting(let task):
            task.cancel()
            remove(link)
        case .idle:
            remove(link)
        case .lingering:
            break
        }
    }

    private func lingerEnded(_ link: Link, token: Int) {
        guard links[link.pin] === link, link.lingerToken == token, link.shares.isEmpty,
              case .lingering = link.state else { return }
        logger.info("data connection to \(link.prefix, privacy: .public) closed after its linger")
        remove(link)
    }

    /// Forgets `link`, closing its connection and cancelling what it waits on.
    private func remove(_ link: Link) {
        link.generation += 1
        link.watch = nil
        clearQueue(link)
        switch link.state {
        case .live(let connection, let watch):
            watch.cancel()
            connection.close()
        case .lingering(let connection, let watch, let timer):
            timer.cancel()
            watch.cancel()
            connection.close()
        case .searching(let task), .connecting(let task), .waiting(let task):
            task.cancel()
        case .idle:
            break
        }
        link.state = .idle
        if links[link.pin] === link { links[link.pin] = nil }
    }

    /// Opens a connection at an address that answers, looking for one first if needed.
    private func connect(_ link: Link) {
        let relay = link.relay
        let target = link.target
        let last = link.unopened
        guard relay.needsSearch(target, last: last) else {
            openConnection(link, at: relay.addresses(for: target, last: last))
            return
        }
        link.generation += 1
        let generation = link.generation
        link.state = .searching(Task { [weak self] in
            let found = await relay.locate(target, last: last)
            self?.hop { $0.searchEnded(link, generation: generation, found: found) }
        })
        logger.info("data connection to \(link.prefix, privacy: .public): looking for an address that answers, attempt \(link.attempt + 1, privacy: .public)")
    }

    private func searchEnded(_ link: Link, generation: Int, found: Result<(pin: KeyPin, addresses: [GatewayServerAddress]), GatewayCallError>) {
        guard links[link.pin] === link, link.generation == generation, case .searching = link.state else { return }
        link.state = .idle
        if case .failure(let error) = found {
            handle(Self.classify(error), on: link)
        } else {
            openConnection(link, at: found)
        }
    }

    /// Opens one connection at the first of the addresses, once an earlier opening has ended.
    private func openConnection(_ link: Link, at found: Result<(pin: KeyPin, addresses: [GatewayServerAddress]), GatewayCallError>) {
        let resolved: GatewayRelay.Resolved
        switch found.flatMap({ link.relay.resolved(pin: $0.pin, address: $0.addresses[0]) }) {
        case .failure(let error):
            finish(link, .failed(error))
            return
        case .success(let value):
            resolved = value
        }
        link.generation += 1
        let generation = link.generation
        let client = resolved.client
        let relay = link.relay
        let previous = openings[link.pin]
        let task = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled else { return }
            do {
                let connection = try await client.openDataLink()
                guard let self else {
                    connection.close()
                    return
                }
                await hopAndWait { $0.connected(link, generation: generation, connection: connection, resolved: resolved) }
            } catch {
                let error: any Error = error is BelfryDeviceRefused ? await relay.confirmed(error, pin: resolved.pin, address: resolved.address) : error
                await self?.hopAndWait { $0.connectFailed(link, generation: generation, error: error) }
            }
        }
        link.place = (resolved.pin, resolved.address)
        openings[link.pin] = task
        link.state = .connecting(task)
        logger.info("connecting a data connection to \(link.prefix, privacy: .public) at \(resolved.address.host, privacy: .public), attempt \(link.attempt + 1, privacy: .public)")
    }

    /// Keeps what the end of a connection, or of an attempt to open one, says about its address.
    /// A server that refuses for now has answered, so the next try goes there again.
    private func note(_ link: Link, serverAnswered: Bool) {
        guard let place = link.place else { return }
        if serverAnswered {
            link.relay.reachability.answered(place.address, pin: place.pin)
        } else {
            link.relay.reachability.failed(place.address, pin: place.pin)
        }
    }

    private func connected(_ link: Link, generation: Int, connection: any BelfryDataLinking, resolved: GatewayRelay.Resolved) {
        guard links[link.pin] === link, link.generation == generation, case .connecting = link.state else {
            connection.close()
            return
        }
        note(link, serverAnswered: true)
        link.unopened = []
        do {
            try link.relay.store.recordSuccess(pin: resolved.pin, address: resolved.address, at: link.relay.now())
        } catch {
            logger.error("couldn't record a success for \(link.prefix, privacy: .public): \(String(describing: error), privacy: .public)")
        }
        if let epoch = link.epoch, epoch != connection.epoch {
            logger.notice("data connection to \(link.prefix, privacy: .public): the server restarted")
        }
        link.epoch = connection.epoch
        link.connectedAt = clock.now
        link.deliveredPayload = false
        link.lastError = nil
        let watch = Task { [weak self] in
            let end = await connection.ended()
            self?.hop { $0.connectionEnded(link, generation: generation, end: end) }
        }
        link.state = .live(connection, watch: watch)
        link.watch = liveness.watch(
            server: link.pin,
            rule: .giveUp(after: Self.silenceLimit(losses: link.silentLosses)),
            ping: { try await connection.ping() },
            giveUp: { [weak self] in self?.hop { $0.connectionSilent(link, generation: generation, connection: connection) } }
        )
        logger.info("data connection to \(link.prefix, privacy: .public) open")
        for share in Array(link.shares.values) where !unpaused(share).isEmpty {
            openShare(share, on: link)
        }
        sharesChanged(link)
    }

    private func connectFailed(_ link: Link, generation: Int, error: any Error) {
        guard links[link.pin] === link, link.generation == generation, case .connecting = link.state else { return }
        link.state = .idle
        // `handle` logs no server text, and a reason Batty doesn't know is retried for as long as a view is visible.
        if case BelfryDataError.disconnected(let end) = error {
            logger.notice("data connection to \(link.prefix, privacy: .public) refused: \(String(describing: end), privacy: .public)")
        }
        if let place = link.place, let answered = Self.serverAnswered(error) {
            note(link, serverAnswered: answered)
            link.unopened.removeAll { $0 == place.address }
            if !answered {
                link.unopened.append(place.address)
                link.silentLosses = 0
            }
        }
        handle(Self.classify(error), on: link)
    }

    /// 10 s, and twice as long after each connection that was closed for nothing, to 160 s.
    static func silenceLimit(losses: Int) -> Duration {
        .seconds(10 << min(losses, 4))
    }

    /// The server doesn't answer on this connection. Closing it can't lose anything, and Belfry
    /// counts it no longer than any other dead one.
    private func connectionSilent(_ link: Link, generation: Int, connection: any BelfryDataLinking) {
        guard links[link.pin] === link, link.generation == generation, link.connection != nil else { return }
        logger.notice("data connection to \(link.prefix, privacy: .public): the server doesn't answer")
        link.silentLosses += 1
        switch link.state {
        case .live(_, let watch), .lingering(_, let watch, _): watch.cancel()
        default: break
        }
        connection.close()
        connectionEnded(link, generation: generation, end: .failed(code: nil, reason: "no answer"))
    }

    private func connectionEnded(_ link: Link, generation: Int, end: BelfryDataConnectionEnd) {
        guard links[link.pin] === link, link.generation == generation, end != .closed else { return }
        let wasLingering = if case .lingering = link.state { true } else { false }
        logger.notice("data connection to \(link.prefix, privacy: .public) ended: \(String(describing: end), privacy: .public)")
        if case .lingering(_, _, let timer) = link.state { timer.cancel() }
        note(link, serverAnswered: Self.serverAnswered(end))
        link.watch = nil
        link.state = .idle
        clearQueue(link)
        for share in link.shares.values {
            share.generation += 1
            share.stopSlotWait()
            if case .live(_, let pump) = share.state { pump.cancel() }
            share.state = .dormant
            share.belfryPaused = false
            share.latestSnapshot = nil
            // A payload from this connection must not reach the app after the next `dataOpened`.
            for subscriber in all(share) { subscriber.outbox.remove(subscriber.key.subscriptionID) }
        }
        if wasLingering || link.shares.isEmpty {
            remove(link)
            return
        }
        resetBackoffIfHealthy(link)
        handle(Self.classify(end), on: link)
    }

    /// Only a connection that delivered data and stayed up `healthyAfter`
    /// starts the schedule over; one that drops at once keeps backing off.
    private func resetBackoffIfHealthy(_ link: Link) {
        defer {
            link.connectedAt = nil
            link.deliveredPayload = false
        }
        guard link.deliveredPayload, let connectedAt = link.connectedAt else { return }
        if Duration.seconds(clock.now.timeIntervalSince(connectedAt)) >= GatewayDataBackoff.healthyAfter {
            link.attempt = 0
            link.reconnectedForPermissions = false
        }
    }

    private func handle(_ outcome: Outcome, on link: Link) {
        switch outcome {
        case .final(let reason):
            finish(link, reason)
        case .reconnectNow where !link.reconnectedForPermissions:
            link.state = .idle
            guard hasUnpaused(link) else {
                logger.notice("data connection to \(link.prefix, privacy: .public): permissions changed; every subscriber is paused, so it waits for a resume")
                return
            }
            link.reconnectedForPermissions = true
            link.lastError = nil
            logger.notice("data connection to \(link.prefix, privacy: .public): permissions changed; reconnecting now")
            connect(link)
        case .retry(let error), .reconnectNow(let error):
            link.attempt += 1
            link.lastError = offline && error.isDeviceRefused ? GatewayCallError(URLError(.notConnectedToInternet)) : error
            let retrying = hasUnpaused(link) && !offline
            if offline {
                link.state = .idle
                logger.notice("data connection to \(link.prefix, privacy: .public): attempt \(link.attempt, privacy: .public) failed while offline; it waits for the network")
            } else if retrying {
                link.generation += 1
                let generation = link.generation
                let delay = GatewayDataBackoff.delay(attempt: link.attempt)
                let clock = clock
                let task = Task { [weak self] in
                    await clock.sleep(for: delay)
                    guard !Task.isCancelled else { return }
                    self?.hop { $0.backoffEnded(link, generation: generation) }
                }
                link.state = .waiting(task)
                logger.notice("data connection to \(link.prefix, privacy: .public): attempt \(link.attempt, privacy: .public) failed (\(GatewayRelay.summary(error), privacy: .public)); retrying in \(delay.components.seconds, privacy: .public) s")
            } else {
                link.state = .idle
                logger.notice("data connection to \(link.prefix, privacy: .public): attempt \(link.attempt, privacy: .public) failed; every subscriber is paused, so it waits for a resume")
            }
            notifyInterrupted(link, retrying: retrying)
        }
    }

    private func backoffEnded(_ link: Link, generation: Int) {
        guard links[link.pin] === link, link.generation == generation, case .waiting = link.state else { return }
        link.state = .idle
        guard hasUnpaused(link) else { return }
        connect(link)
    }

    /// Ends every subscriber on `link` with `reason` and forgets the link.
    private func finish(_ link: Link, _ reason: GatewayDataEnded.Reason) {
        logger.notice("data subscriptions to \(link.prefix, privacy: .public) ended: \(String(describing: reason), privacy: .public)")
        let shares = Array(link.shares.values)
        link.shares.removeAll()
        for share in shares {
            share.generation += 1
            share.stopSlotWait()
            if case .live(let subscription, let pump) = share.state {
                pump.cancel()
                link.enqueue { await subscription.close() }
            }
            share.state = .dormant
            for subscriber in all(share) {
                subscribers[subscriber.key] = nil
                subscriber.outbox.end(GatewayDataEnded(subscriptionID: subscriber.key.subscriptionID, reason: reason))
            }
        }
        remove(link)
    }

    // MARK: - Classification

    private static let endDomain = BelfryPolicyClose.dataConnectionDomain

    /// Whether the server said why; a lost or impossible connection has no close code.
    private static func serverAnswered(_ end: BelfryDataConnectionEnd) -> Bool {
        if case .failed(code: nil, _) = end { false } else { true }
    }

    /// Nil when `error` says nothing about the address, such as a sign-in the app has to do.
    private static func serverAnswered(_ error: any Error) -> Bool? {
        if case BelfryDataError.disconnected(let end) = error { return serverAnswered(end) }
        switch GatewayCallError(error) {
        case .transport: return false
        case .belfry: return true
        default: return nil
        }
    }

    private static func classify(_ end: BelfryDataConnectionEnd) -> Outcome {
        switch end {
        case .restarting(let reason):
            .retry(.transport(domain: endDomain, code: BelfryCloseCode.tryAgainLater, message: reason))
        case .permissionsChanged(let reason):
            .reconnectNow(.transport(domain: endDomain, code: BelfryCloseCode.permissionsChanged, message: reason))
        case .failed(let code, let reason):
            .retry(.transport(domain: endDomain, code: code ?? 0, message: reason))
        case .http(let status) where status >= 500:
            .retry(.belfry(.http(status: status, message: "")))
        case .http(let status):
            .final(.disconnected(.http(status: status)))
        case .policy(let reason) where BelfryPolicyClose.isFinal(reason: reason):
            .final(.disconnected(.policy(reason: reason)))
        case .policy(let reason):
            .retry(.transport(domain: endDomain, code: BelfryCloseCode.policy, message: reason))
        case .protocolError(let code, _):
            .final(.disconnected(.protocolError(code: code)))
        case .unauthorized(let challenge):
            .final(.disconnected(.unauthorized(GatewayAuthChallenge(challenge))))
        case .closed:
            .final(.failed(.other("the data connection was closed")))
        }
    }

    private static func classify(_ error: any Error) -> Outcome {
        if case BelfryDataError.disconnected(let end) = error { return classify(end) }
        if let error = error as? GatewaySignInError {
            return error.needed.isTemporary ? .retry(.signInRequired(error.needed)) : .final(.disconnected(.signInRequired(error.needed)))
        }
        if let error = error as? BelfryClientError, case .unauthorized(let challenge) = error {
            return .final(.disconnected(.unauthorized(GatewayAuthChallenge(challenge))))
        }
        let mapped = GatewayCallError(error)
        switch mapped {
        case .transport:
            return .retry(mapped)
        case .belfry(.http(let status, _)) where status >= 500:
            return .retry(mapped)
        case .belfry(.http(let status, _)):
            return .final(.disconnected(.http(status: status)))
        default:
            return .final(.failed(mapped))
        }
    }
}
