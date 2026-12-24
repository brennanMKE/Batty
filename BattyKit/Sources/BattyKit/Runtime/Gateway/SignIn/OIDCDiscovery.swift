// OIDCDiscovery.swift

import Foundation

/// Sends one HTTP request. `URLSession` in production; a fake in tests.
nonisolated protocol HTTPFetching: Sendable {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
}

nonisolated struct URLSessionFetcher: HTTPFetching {
    let session: URLSession

    init(session: URLSession = URLSession(configuration: .ephemeral)) {
        self.session = session
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await session.data(for: request)
    }
}

/// Why signing in failed. No case carries a token, a code, a PKCE value, `state` or `nonce`.
nonisolated enum OIDCError: Error, Equatable, Sendable, CustomStringConvertible {
    case invalidIssuer
    case discoveryFailed(status: Int)
    case issuerMismatch
    case insecureEndpoint
    case stateMismatch
    /// The issuer's `error` parameter on the redirect, verbatim (`access_denied`, say).
    case authorizationError(String)
    case missingCode
    case tokenRequestFailed(status: Int, error: String?)
    case malformedResponse
    case malformedIDToken
    case wrongIssuer
    case wrongAudience
    case nonceMismatch
    case cancelled

    /// The account's service itself said that a refresh token is no longer good (RFC 6749 §5.2).
    /// A server error, a rate limit and "try later" say nothing about the token.
    var refusesRefreshToken: Bool {
        guard case .tokenRequestFailed(let status, let error) = self, (400..<500).contains(status), status != 408, status != 429,
              !["temporarily_unavailable", "server_error", "slow_down"].contains(error) else { return false }
        return error != nil || status == 400 || status == 401
    }

    var description: String {
        switch self {
        case .invalidIssuer: String(localized: "The server names a sign-in provider Batty can't use.")
        case .discoveryFailed(let status): String(localized: "The sign-in provider didn't describe itself (HTTP \(status)).")
        case .issuerMismatch: String(localized: "The sign-in provider described a different issuer.")
        case .insecureEndpoint: String(localized: "The sign-in provider doesn't use HTTPS.")
        case .stateMismatch: String(localized: "The sign-in answer didn't match the request.")
        case .authorizationError(let error): String(localized: "The sign-in provider refused: \(error).")
        case .missingCode: String(localized: "The sign-in provider didn't finish the sign-in.")
        case .tokenRequestFailed(let status, let error):
            if let error {
                String(localized: "The sign-in provider refused the sign-in: \(error).")
            } else {
                String(localized: "The sign-in provider refused the sign-in (HTTP \(status)).")
            }
        case .malformedResponse: String(localized: "The sign-in provider sent an answer Batty couldn't read.")
        case .malformedIDToken: String(localized: "The sign-in provider sent a token Batty couldn't read.")
        case .wrongIssuer: String(localized: "The token came from another sign-in provider.")
        case .wrongAudience: String(localized: "The token isn't for this server.")
        case .nonceMismatch: String(localized: "The token didn't match the sign-in request.")
        case .cancelled: String(localized: "Sign-in was cancelled.")
        }
    }
}

/// The parts of an issuer's `/.well-known/openid-configuration` Batty uses.
nonisolated struct OIDCProviderMetadata: Decodable, Equatable, Sendable {
    var issuer: String
    var authorizationEndpoint: URL
    var tokenEndpoint: URL
    var scopesSupported: [String]?
    var codeChallengeMethodsSupported: [String]?

    private enum CodingKeys: String, CodingKey {
        case issuer
        case authorizationEndpoint = "authorization_endpoint"
        case tokenEndpoint = "token_endpoint"
        case scopesSupported = "scopes_supported"
        case codeChallengeMethodsSupported = "code_challenge_methods_supported"
    }
}

/// OpenID Connect Discovery for the issuer a bound server names. Metadata is cached per issuer
/// for the launch.
final class OIDCDiscovery {
    private let fetcher: any HTTPFetching
    private var cache: [String: OIDCProviderMetadata] = [:]

    init(fetcher: any HTTPFetching) {
        self.fetcher = fetcher
    }

    /// `<issuer>/.well-known/openid-configuration`, keeping the issuer's path (OIDC Discovery §4).
    nonisolated static func wellKnownURL(issuer: String) throws(OIDCError) -> URL {
        guard let url = URL(string: issuer), url.scheme?.lowercased() == "https", url.host() != nil, url.query() == nil else {
            throw .invalidIssuer
        }
        let trimmed = issuer.hasSuffix("/") ? String(issuer.dropLast()) : issuer
        guard let wellKnown = URL(string: trimmed + "/.well-known/openid-configuration") else { throw .invalidIssuer }
        return wellKnown
    }

    func metadata(issuer: String) async throws -> OIDCProviderMetadata {
        if let cached = cache[issuer] { return cached }
        var request = URLRequest(url: try Self.wellKnownURL(issuer: issuer))
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await fetcher.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw OIDCError.discoveryFailed(status: status) }
        guard let metadata = try? JSONDecoder().decode(OIDCProviderMetadata.self, from: data) else { throw OIDCError.malformedResponse }
        guard metadata.issuer == issuer else { throw OIDCError.issuerMismatch }
        for endpoint in [metadata.authorizationEndpoint, metadata.tokenEndpoint] where endpoint.scheme?.lowercased() != "https" {
            throw OIDCError.insecureEndpoint
        }
        cache[issuer] = metadata
        return metadata
    }
}
