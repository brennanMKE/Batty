// AccountSignInStore.swift

import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import Observation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "AccountSignInStore")

/// Signs in to the accounts bound Belfry servers name, and answers the gateway's token
/// requests. Tokens live in this process's memory only: never on disk, in the Keychain, in
/// logs or in diagnostics, so quitting signs out. A sign-in starts only from the user's action;
/// a token request never shows UI.
///
/// One sign-in per issuer and audience, shared by every server that names the account.
@MainActor
@Observable
final class AccountSignInStore {
    static let shared = AccountSignInStore()

    enum SignInState: Equatable, Sendable {
        case signedOut
        case signingIn
        case signedIn(displayName: String?, authTime: Date?)
        /// The last sign-in failed; the text names why, never a secret.
        case failed(String)
    }

    /// A token from a refresh is asked for again this close to `exp`.
    static let expiryMargin: TimeInterval = 60
    /// A sign-in this close to a server's recent window no longer counts as recent.
    static let recentMargin: TimeInterval = 30

    /// Display state only; everything secret is ignored by observation.
    private(set) var states: [GatewayAccountKey: SignInState] = [:]

    /// A renewal that failed for now is asked for again only after 5, 10 and 20 s and then every
    /// 30 s while the account's service can't be reached, or up to every 5 min while it answers
    /// with something unusable. However often servers need a token, and however long it lasts.
    private struct Pause {
        var failures: Int
        var until: Date

        static func limit(answered: Bool) -> TimeInterval { answered ? 300 : 30 }
    }

    private enum Refreshed: Sendable {
        case session(Session)
        /// The refresh token is no longer good, or never led to a usable token.
        case refused
        /// Nobody said that. `answered` when the account's service did reply.
        case unavailable(answered: Bool)
    }

    /// A gateway's ask waits 30 s, so a renewal gives up before that.
    static let refreshTimeout: TimeInterval = 20

    private struct Session: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
        var idToken: String
        var refreshToken: String?
        var expiresAt: Date
        var authTime: Date?
        var displayName: String?

        var description: String { "<session>" }
        var debugDescription: String { "<session>" }
        var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
    }

    @ObservationIgnored private var sessions: [GatewayAccountKey: Session] = [:]
    @ObservationIgnored private var signingIn: [GatewayAccountKey: Task<Bool, Never>] = [:]
    @ObservationIgnored private var refreshing: [GatewayAccountKey: Task<Refreshed, Never>] = [:]
    @ObservationIgnored private var pauses: [GatewayAccountKey: Pause] = [:]
    /// The server the last sign-in was asked for, for tests.
    @ObservationIgnored private(set) var lastServerNameForTesting: String?
    @ObservationIgnored private let presenter: any WebAuthenticationPresenting
    @ObservationIgnored private let fetcher: any HTTPFetching
    @ObservationIgnored private let discovery: OIDCDiscovery
    @ObservationIgnored let redirectURI: URL
    @ObservationIgnored private let now: () -> Date
    /// Sends a call to the gateway; `.signOut` drops its cached token.
    @ObservationIgnored var sendToGateway: (GatewayCall) async -> Void
    /// Called after each sign-in, once the gateway has dropped its older token.
    @ObservationIgnored var onSignedIn: (@MainActor (GatewayAccountKey) -> Void)?

    init(
        presenter: any WebAuthenticationPresenting = ASWebAuthenticationSessionPresenter(),
        fetcher: any HTTPFetching = URLSessionFetcher(),
        variant: ServiceNames.Variant = ServiceNames.Variant(bundleIdentifier: Bundle.main.bundleIdentifier) ?? .prod,
        now: @escaping () -> Date = Date.init,
        sendToGateway: @escaping (GatewayCall) async -> Void = { call in _ = try? await GatewayClient.shared.call(call) }
    ) {
        self.presenter = presenter
        self.fetcher = fetcher
        discovery = OIDCDiscovery(fetcher: fetcher)
        redirectURI = Self.redirectURI(for: variant)
        self.now = now
        self.sendToGateway = sendToGateway
    }

    /// RFC 8252 §7.1 reverse-DNS schemes, one per variant, so Beta and Prod never take each
    /// other's redirect.
    nonisolated static func redirectScheme(for variant: ServiceNames.Variant) -> String {
        switch variant {
        case .prod: "co.sstools.batty"
        case .beta: "co.sstools.batty.beta"
        }
    }

    nonisolated static func redirectURI(for variant: ServiceNames.Variant) -> URL {
        URL(string: "\(redirectScheme(for: variant)):/oauth2/callback")!
    }

    func state(for account: AccountRequirements) -> SignInState {
        states[GatewayAccountKey(account)] ?? .signedOut
    }

    var isSigningIn: Bool {
        states.values.contains(.signingIn)
    }

    /// The sign-in is recent enough for `account`'s create, control, end and forget.
    func hasRecentSignIn(_ account: AccountRequirements) -> Bool {
        guard let session = sessions[GatewayAccountKey(account)] else { return false }
        return isRecent(session, maxAge: nil, account: account)
    }

    /// Shows the issuer's sign-in page. Call only from a user's action. `recent` asks the issuer
    /// for a fresh sign-in. Returns whether the user ended up signed in; a cancel is silent.
    @discardableResult
    func signIn(account: AccountRequirements, serverName: String?, recent: Bool) async -> Bool {
        lastServerNameForTesting = serverName
        let key = GatewayAccountKey(account)
        if let running = signingIn[key] { return await running.value }
        let task = Task { await performSignIn(account: account, recent: recent) }
        signingIn[key] = task
        let result = await task.value
        signingIn[key] = nil
        return result
    }

    private func performSignIn(account: AccountRequirements, recent: Bool) async -> Bool {
        let key = GatewayAccountKey(account)
        let previous = states[key] ?? .signedOut
        setState(.signingIn, for: key)
        logger.notice("sign-in to \(key.issuerHost, privacy: .public) started, recent \(recent, privacy: .public)")
        do {
            let metadata = try await discovery.metadata(issuer: account.issuer)
            let secrets = OIDCRequestSecrets.generate()
            // Half the server's window, so the new sign-in stays recent while the action runs.
            let maxAge = recent ? account.recentSignInSeconds / 2 : nil
            guard let url = OIDCAuthorization.authorizationURL(metadata: metadata, clientID: account.audience, redirectURI: redirectURI,
                                                               secrets: secrets, maxAge: maxAge) else {
                throw OIDCError.invalidIssuer
            }
            let callback = try await presenter.authenticate(url: url, callbackScheme: redirectURI.scheme ?? "")
            let code = try OIDCAuthorization.code(fromCallback: callback, expectedState: secrets.state)
            let request = OIDCAuthorization.codeExchangeRequest(metadata: metadata, code: code, redirectURI: redirectURI,
                                                                verifier: secrets.pkce.verifier, clientID: account.audience)
            let (data, response) = try await fetcher.data(for: request)
            let tokens = try OIDCAuthorization.tokenResponse(data: data, response: response)
            let session = try makeSession(tokens, account: account, nonce: secrets.nonce, previous: nil)
            sessions[key] = session
            pauses[key] = nil
            setState(.signedIn(displayName: session.displayName, authTime: session.authTime), for: key)
            logger.notice("sign-in to \(key.issuerHost, privacy: .public) succeeded")
            // The gateway may hold an older token for the account; the next request asks again.
            await sendToGateway(.signOut(issuer: account.issuer, audience: account.audience))
            onSignedIn?(key)
            return true
        } catch OIDCError.cancelled {
            logger.notice("sign-in to \(key.issuerHost, privacy: .public) cancelled")
            setState(sessions[key] == nil ? .signedOut : previous, for: key)
            return false
        } catch {
            let message = (error as? OIDCError)?.description ?? String(localized: "Sign-in failed: \(error.localizedDescription)")
            logger.notice("sign-in to \(key.issuerHost, privacy: .public) failed: \((error as? OIDCError).map { "\($0)" } ?? "\(type(of: error))", privacy: .public)")
            setState(sessions[key] == nil ? .failed(message) : previous, for: key)
            return false
        }
    }

    /// Forgets the account's tokens here and in the gateway.
    func signOut(account: AccountRequirements) async {
        let key = GatewayAccountKey(account)
        sessions[key] = nil
        pauses[key] = nil
        refreshing[key]?.cancel()
        refreshing[key] = nil
        setState(.signedOut, for: key)
        logger.notice("signed out of \(key.issuerHost, privacy: .public)")
        await sendToGateway(.signOut(issuer: account.issuer, audience: account.audience))
    }

    /// The gateway's token request: the cached token when it is fresh and recent enough, else a
    /// refresh when there is a refresh token (which keeps the old sign-in time, so it never
    /// satisfies a recent need), else `signInRequired`. While the account's service can't be
    /// reached, it says so and keeps the sign-in. Never shows UI.
    func answer(_ request: GatewayTokenRequest) async -> GatewayTokenResponse.Result {
        let account = request.account
        let key = GatewayAccountKey(account)
        let recentNeed: Int?? = if case .recentSignIn(let maxAge) = request.need { .some(maxAge) } else { .none }
        guard var session = sessions[key] else { return .signInRequired(recent: request.need.isRecent) }
        if now() >= session.expiresAt.addingTimeInterval(-Self.expiryMargin) {
            switch await refresh(account: account) {
            case .session(let refreshed): session = refreshed
            case .refused: return .signInRequired(recent: request.need.isRecent)
            case .unavailable: return .signInRequired(recent: request.need.isRecent, accountUnreachable: true)
            }
        }
        if case .some(let maxAge) = recentNeed, !isRecent(session, maxAge: maxAge, account: account) {
            return .signInRequired(recent: true)
        }
        return .token(GatewayBearerToken(value: session.idToken, expiresAt: session.expiresAt, authTime: session.authTime))
    }

    private func isRecent(_ session: Session, maxAge: Int?, account: AccountRequirements) -> Bool {
        guard let authTime = session.authTime else { return false }
        let window = TimeInterval(maxAge ?? account.recentSignInSeconds) - Self.recentMargin
        return now().timeIntervalSince(authTime) <= window
    }

    private func refresh(account: AccountRequirements) async -> Refreshed {
        let key = GatewayAccountKey(account)
        if let running = refreshing[key] {
            let refreshed = await running.value
            return sessions[key] == nil ? .refused : refreshed
        }
        guard let session = sessions[key], let refreshToken = session.refreshToken else {
            expire(key)
            return .refused
        }
        if let pause = pauses[key] {
            let left = pause.until.timeIntervalSince(now())
            // A longer wait means that the Mac's clock was set back.
            if left > 0, left <= Pause.limit(answered: true) { return .unavailable(answered: false) }
        }
        // Everyone who waits for this gets what became of it, not the bare answer.
        let task = Task {
            let answer = await requestRefresh(account: account, session: session, refreshToken: refreshToken)
            return take(answer, for: key, from: session)
        }
        refreshing[key] = task
        let refreshed = await task.value
        if refreshing[key] == task { refreshing[key] = nil }
        return refreshed
    }

    private func take(_ refreshed: Refreshed, for key: GatewayAccountKey, from session: Session) -> Refreshed {
        // A sign-out while the refresh ran wins, and so does a new sign-in.
        guard let current = sessions[key] else { return .refused }
        guard current.idToken == session.idToken else { return .session(current) }
        switch refreshed {
        case .session(let new):
            sessions[key] = new
            pauses[key] = nil
            logger.info("refreshed the token for \(key.issuerHost, privacy: .public)")
        case .refused:
            expire(key)
        case .unavailable(let answered):
            let failures = (pauses[key]?.failures ?? 0) + 1
            let delay = min(5 * pow(2, Double(min(failures, 10) - 1)), Pause.limit(answered: answered))
            pauses[key] = Pause(failures: failures, until: now().addingTimeInterval(delay))
        }
        return refreshed
    }

    private func requestRefresh(account: AccountRequirements, session: Session, refreshToken: String) async -> Refreshed {
        let host = GatewayAccountKey(account).issuerHost
        let tokens: OIDCTokenResponse
        do {
            let metadata = try await discovery.metadata(issuer: account.issuer)
            var request = OIDCAuthorization.refreshRequest(metadata: metadata, refreshToken: refreshToken, clientID: account.audience)
            request.timeoutInterval = Self.refreshTimeout
            let (data, response) = try await fetcher.data(for: request)
            tokens = try OIDCAuthorization.tokenResponse(data: data, response: response)
        } catch {
            let reason = (error as? OIDCError).map { "\($0)" } ?? "\(type(of: error))"
            let isRefusal = (error as? OIDCError)?.refusesRefreshToken == true
            logger.notice("refresh for \(host, privacy: .public) \(isRefusal ? "refused" : "failed for now", privacy: .public): \(reason, privacy: .public)")
            return isRefusal ? .refused : .unavailable(answered: error is OIDCError)
        }
        do {
            return .session(try makeSession(tokens, account: account, nonce: nil, previous: session))
        } catch {
            // The service took the refresh token, and what it gave can't be used: only a new sign-in helps.
            logger.notice("refresh for \(host, privacy: .public) gave no usable token: \("\(error)", privacy: .public)")
            return .refused
        }
    }

    private func expire(_ key: GatewayAccountKey) {
        sessions[key] = nil
        pauses[key] = nil
        setState(.signedOut, for: key)
    }

    /// A refresh keeps the earlier sign-in's time, whatever the new token claims.
    private func makeSession(_ tokens: OIDCTokenResponse, account: AccountRequirements, nonce: String?, previous: Session?) throws(OIDCError) -> Session {
        guard let idToken = tokens.idToken else { throw .malformedResponse }
        let claims = try IDTokenClaims(compact: idToken)
        try claims.validate(account: account, nonce: nonce)
        let expiresAt = claims.expiresAt ?? tokens.expiresIn.map { now().addingTimeInterval(TimeInterval($0)) } ?? now()
        return Session(idToken: idToken, refreshToken: tokens.refreshToken ?? previous?.refreshToken, expiresAt: expiresAt,
                       authTime: previous?.authTime ?? claims.authTime, displayName: claims.displayName ?? previous?.displayName)
    }

    private func setState(_ state: SignInState, for key: GatewayAccountKey) {
        if states[key] != state { states[key] = state }
    }
}
