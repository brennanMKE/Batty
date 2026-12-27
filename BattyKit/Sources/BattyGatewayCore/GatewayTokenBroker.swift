// GatewayTokenBroker.swift

import BattyXPCCore
import BelfryClient
import BelfryProtocol
import Foundation
import GatewayProtocol
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "GatewayTokenBroker")

/// A call to a bound server couldn't get a token from the app. Its description never holds a
/// token: there is none to hold.
public nonisolated enum GatewaySignInError: Error, Sendable, Equatable, CustomStringConvertible {
    case signInRequired(GatewaySignInNeeded)

    public var needed: GatewaySignInNeeded {
        switch self {
        case .signInRequired(let needed): needed
        }
    }

    public var description: String {
        let needed = needed
        return "sign-in required (recent: \(needed.recent), app unavailable: \(needed.appUnavailable))"
    }
}

/// The tokens bound servers need, asked of the app and cached here by issuer and audience, so a
/// request costs no round trip while its token is fresh. Concurrent asks for the same account
/// and need share one `tokenRequest`. Memory only: nothing is written to disk.
///
/// Logs carry the need, the result kind and the issuer's host, never a token.
public nonisolated final class GatewayTokenBroker: @unchecked Sendable {
    /// Asks the app; throws when no app channel provides tokens or it closes first.
    public typealias Ask = @Sendable (_ account: AccountRequirements, _ serverName: String?, _ need: GatewayTokenNeed) async throws -> GatewayTokenResponse.Result

    /// A token this close to `exp` is asked for again.
    public static let expiryMargin: TimeInterval = 60
    /// A recent sign-in this close to the server's window is asked for again.
    public static let recentMargin: TimeInterval = 30

    private struct Flight: Hashable {
        var key: GatewayAccountKey
        var need: GatewayTokenNeed

        func hash(into hasher: inout Hasher) {
            hasher.combine(key)
            switch need {
            case .signedIn: hasher.combine(0)
            case .recentSignIn(let maxAge): hasher.combine(1); hasher.combine(maxAge)
            }
        }
    }

    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var ask: Ask?
    private var cache: [GatewayAccountKey: GatewayBearerToken] = [:]
    private var flights: [Flight: Task<GatewayBearerToken, any Error>] = [:]
    /// Bumped by `evictAll`, so an ask answered before it isn't cached after it.
    private var generation = 0
    /// Called when a request joins an ask already in flight; for tests.
    var onJoinedFlight: (@Sendable () -> Void)?

    public init(now: @escaping @Sendable () -> Date = Date.init, ask: Ask? = nil) {
        self.now = now
        self.ask = ask
    }

    /// Set once the gateway's channels exist.
    public func setAsk(_ ask: @escaping Ask) {
        lock.withLock { self.ask = ask }
    }

    /// What Belfry calls before every request to a server bound to `account`.
    public func provider(account: AccountRequirements, serverName: String?) -> BelfryTokenProvider {
        { [self] need in try await token(account: account, serverName: serverName, need: GatewayTokenNeed(need)) }
    }

    public func token(account: AccountRequirements, serverName: String?, need: GatewayTokenNeed) async throws -> String {
        let key = GatewayAccountKey(account)
        let flight = Flight(key: key, need: need)
        let cachedValue: String?
        let task: Task<GatewayBearerToken, any Error>?
        (cachedValue, task) = lock.withLock { () -> (String?, Task<GatewayBearerToken, any Error>?) in
            if let cached = cache[key], satisfies(cached, need: need, account: account) {
                return (cached.value, nil)
            }
            if let running = flights[flight] {
                onJoinedFlight?()
                return (nil, running)
            }
            let ask = ask
            let started = generation
            let running = Task { [self] in
                do {
                    let token = try await fetch(ask, account: account, serverName: serverName, need: need)
                    lock.withLock {
                        flights[flight] = nil
                        if generation == started { cache[key] = token }
                    }
                    return token
                } catch {
                    lock.withLock { flights[flight] = nil }
                    throw error
                }
            }
            flights[flight] = running
            return (nil, running)
        }
        if let cachedValue { return cachedValue }
        return try await task!.value.value
    }

    /// Drops the cached token, so the next request asks the app.
    public func evict(_ key: GatewayAccountKey) {
        lock.withLock { cache[key] = nil }
        logger.info("token for \(key.issuerHost, privacy: .public) evicted")
    }

    /// Drops every cached token: no app is left.
    public func evictAll() {
        lock.withLock {
            generation += 1
            cache.removeAll()
        }
    }

    /// Whether a cached token serves `need` now; for tests.
    func hasCached(_ key: GatewayAccountKey) -> Bool {
        lock.withLock { cache[key] != nil }
    }

    private func satisfies(_ token: GatewayBearerToken, need: GatewayTokenNeed, account: AccountRequirements) -> Bool {
        let now = now()
        guard now < token.expiresAt.addingTimeInterval(-Self.expiryMargin) else { return false }
        guard case .recentSignIn(let maxAge) = need else { return true }
        guard let authTime = token.authTime else { return false }
        let window = TimeInterval(maxAge ?? account.recentSignInSeconds) - Self.recentMargin
        return now.timeIntervalSince(authTime) <= window
    }

    private func fetch(_ ask: Ask?, account: AccountRequirements, serverName: String?, need: GatewayTokenNeed) async throws -> GatewayBearerToken {
        let host = GatewayAccountKey(account).issuerHost
        func needed(recent: Bool? = nil, appUnavailable: Bool, accountUnreachable: Bool? = nil) -> GatewaySignInError {
            .signInRequired(GatewaySignInNeeded(account: account, serverName: serverName, recent: recent ?? need.isRecent,
                                                appUnavailable: appUnavailable, accountUnreachable: accountUnreachable))
        }
        guard let ask else {
            logger.notice("token for \(host, privacy: .public) (\(need.kind, privacy: .public)): no app to ask")
            throw needed(appUnavailable: true)
        }
        let result: GatewayTokenResponse.Result
        do {
            result = try await ask(account, serverName, need)
        } catch GatewayService.TokenAskError.timedOut {
            logger.notice("token for \(host, privacy: .public) (\(need.kind, privacy: .public)): the app didn't answer in time")
            throw needed(appUnavailable: true, accountUnreachable: true)
        } catch {
            logger.notice("token for \(host, privacy: .public) (\(need.kind, privacy: .public)): the app isn't available")
            throw needed(appUnavailable: true)
        }
        switch result {
        case .token(let token):
            logger.info("token for \(host, privacy: .public) (\(need.kind, privacy: .public)): from the app")
            return token
        case .signInRequired(let recent, let accountUnreachable):
            logger.notice("token for \(host, privacy: .public) (\(need.kind, privacy: .public)): \(accountUnreachable == true ? "the account's service can't be reached" : "sign-in required", privacy: .public), recent \(recent, privacy: .public)")
            throw needed(recent: recent, appUnavailable: false, accountUnreachable: accountUnreachable)
        }
    }
}

extension GatewayTokenNeed {
    public nonisolated init(_ need: BelfryTokenNeed) {
        switch need {
        case .signedIn: self = .signedIn
        case .recentSignIn(let maxAge): self = .recentSignIn(maxAge: maxAge)
        }
    }
}
