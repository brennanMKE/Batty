// GatewayToken.swift

import BelfryProtocol
import Foundation

/// The Codable mirror of Belfry's `BelfryTokenNeed`.
public nonisolated enum GatewayTokenNeed: Codable, Sendable, Equatable {
    case signedIn
    /// `maxAge` in seconds; nil means the server's `recentSignInSeconds`.
    case recentSignIn(maxAge: Int?)

    public var isRecent: Bool {
        if case .recentSignIn = self { return true }
        return false
    }

    /// For logs.
    public var kind: String {
        switch self {
        case .signedIn: "signedIn"
        case .recentSignIn: "recentSignIn"
        }
    }
}

/// One account a bound server names: the issuer and the audience (client id) of its tokens.
public nonisolated struct GatewayAccountKey: Codable, Sendable, Hashable {
    public var issuer: String
    public var audience: String

    public init(issuer: String, audience: String) {
        self.issuer = issuer
        self.audience = audience
    }

    public init(_ account: AccountRequirements) {
        self.init(issuer: account.issuer, audience: account.audience)
    }

    /// The issuer's host, the most a log may carry about the account.
    public var issuerHost: String {
        URL(string: issuer)?.host ?? "?"
    }
}

/// A bearer token the app hands the gateway. Every textual form is redacted, so neither
/// interpolation, `String(describing:)`, `dump` nor a `Mirror` can print the token.
public nonisolated struct GatewayBearerToken: Codable, Sendable, Equatable, CustomStringConvertible,
    CustomDebugStringConvertible, CustomReflectable {
    public var value: String
    public var expiresAt: Date
    /// The sign-in behind the token (`auth_time`); nil when the issuer didn't say.
    public var authTime: Date?

    public init(value: String, expiresAt: Date, authTime: Date?) {
        self.value = value
        self.expiresAt = expiresAt
        self.authTime = authTime
    }

    public var description: String { "<token>" }
    public var debugDescription: String { "<token>" }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// Gateway to app: a token for `account`, fresh enough for `need`. The app answers at once
/// and never shows UI for it.
public nonisolated struct GatewayTokenRequest: Codable, Sendable, Equatable {
    public var id: UInt64
    public var account: AccountRequirements
    public var serverName: String?
    public var need: GatewayTokenNeed

    public init(id: UInt64, account: AccountRequirements, serverName: String?, need: GatewayTokenNeed) {
        self.id = id
        self.account = account
        self.serverName = serverName
        self.need = need
    }
}

/// App to gateway: the answer to one `GatewayTokenRequest`.
public nonisolated struct GatewayTokenResponse: Codable, Sendable, Equatable {
    public enum Result: Codable, Sendable, Equatable {
        case token(GatewayBearerToken)
        /// The app has no token fresh enough; the user has to sign in (again, when `recent`).
        /// With `accountUnreachable` the user is still signed in, but a new token couldn't be
        /// had for now: asking again later may work. An older gateway doesn't read it, and an
        /// older app doesn't send it.
        case signInRequired(recent: Bool, accountUnreachable: Bool? = nil)
    }

    public var id: UInt64
    public var result: Result

    public init(id: UInt64, result: Result) {
        self.id = id
        self.result = result
    }
}

/// Why a call to a bound server couldn't get a token.
public nonisolated struct GatewaySignInNeeded: Codable, Sendable, Equatable {
    public var account: AccountRequirements
    public var serverName: String?
    /// The call needed a recent sign-in.
    public var recent: Bool
    /// No app channel that provides tokens was open.
    public var appUnavailable: Bool
    /// True when no sign-in is missing: the account's service, or the app, didn't answer in
    /// time, so the call may be tried again. Nil from an older gateway.
    public var accountUnreachable: Bool?

    public var isTemporary: Bool { accountUnreachable == true }

    public init(account: AccountRequirements, serverName: String?, recent: Bool, appUnavailable: Bool, accountUnreachable: Bool? = nil) {
        self.account = account
        self.serverName = serverName
        self.recent = recent
        self.appUnavailable = appUnavailable
        self.accountUnreachable = accountUnreachable
    }
}
