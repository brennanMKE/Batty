// GatewayBelfryAccountEndToEndFixtures.swift

@testable import BattyKit
import BattyGatewayCore
import BelfryIdentity
import BelfryProtocol
import BelfryServer
import CryptoKit
import Foundation
import GatewayProtocol

/// An OpenID Connect issuer in memory: one P-256 key, its JWKS, and compact ES256 JWTs, after
/// Belfry's own `FakeIssuer`.
nonisolated final class TestOIDCIssuer: Sendable {
    static let issuer = "https://id.example.test"
    static let audience = "belfry-test"
    static let owner = "owner-123"
    static let account = AccountRequirements(issuer: issuer, audience: audience, recentSignInSeconds: 600)

    private let key = P256.Signing.PrivateKey()

    var fetch: JWKSCache.Fetch {
        { @Sendable [self] in try jwks() }
    }

    func jwks() throws -> Data {
        let raw = key.publicKey.rawRepresentation
        let jwk: [String: Any] = ["kty": "EC", "crv": "P-256", "kid": "ec-1", "use": "sig", "alg": "ES256",
                                  "x": Self.base64URL(raw.prefix(32)), "y": Self.base64URL(raw.suffix(32))]
        return try JSONSerialization.data(withJSONObject: ["keys": [jwk]])
    }

    /// The owner's token, signed in `authAgo` seconds before `now`, valid five minutes.
    func token(now: Date = Date(), authAgo: TimeInterval = 0) -> String {
        let issued = now.timeIntervalSince1970
        let claims: [String: Any] = ["iss": Self.issuer, "aud": Self.audience, "sub": Self.owner,
                                     "iat": issued, "exp": issued + 300, "auth_time": issued - authAgo]
        let header: [String: Any] = ["alg": "ES256", "kid": "ec-1", "typ": "JWT"]
        let input = Self.base64URL(try! JSONSerialization.data(withJSONObject: header)) + "."
            + Self.base64URL(try! JSONSerialization.data(withJSONObject: claims))
        let signature = try! key.signature(for: Data(input.utf8)).rawRepresentation
        return input + "." + Self.base64URL(signature)
    }

    func binding(store: any AccountStore = InMemoryAccountStore()) -> AccountBinding {
        AccountBinding(configuration: OIDCConfiguration(issuer: Self.issuer, audience: Self.audience, recentSignIn: 600),
                       store: store, fetch: fetch, now: { Date() })
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
