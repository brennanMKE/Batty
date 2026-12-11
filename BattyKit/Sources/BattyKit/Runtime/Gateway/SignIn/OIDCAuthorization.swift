// OIDCAuthorization.swift

import CryptoKit
import Foundation
import Security

/// A PKCE verifier and its S256 challenge (RFC 7636). Never printed.
nonisolated struct PKCE: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let verifier: String
    let challenge: String

    init(verifier: String) {
        self.verifier = verifier
        challenge = OIDCAuthorization.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    /// 48 random bytes, so the verifier is 64 base64url characters.
    static func generate() -> PKCE {
        PKCE(verifier: OIDCAuthorization.randomToken(bytes: 48))
    }

    var description: String { "<pkce>" }
    var debugDescription: String { "<pkce>" }
    var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// The authorization request's one-time values. Never printed.
nonisolated struct OIDCRequestSecrets: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let pkce: PKCE
    let state: String
    let nonce: String

    static func generate() -> OIDCRequestSecrets {
        OIDCRequestSecrets(pkce: .generate(), state: OIDCAuthorization.randomToken(bytes: 24), nonce: OIDCAuthorization.randomToken(bytes: 24))
    }

    var description: String { "<oidc request>" }
    var debugDescription: String { "<oidc request>" }
    var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// The token endpoint's answer. Never printed.
nonisolated struct OIDCTokenResponse: Decodable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var idToken: String?
    var refreshToken: String?
    var expiresIn: Int?

    private enum CodingKeys: String, CodingKey {
        case idToken = "id_token"
        case refreshToken = "refresh_token"
        case expiresIn = "expires_in"
    }

    var description: String { "<token response>" }
    var debugDescription: String { "<token response>" }
    var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// Builds the authorization code + PKCE requests of a public client (RFC 6749, 7636, 8252).
nonisolated enum OIDCAuthorization {
    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func randomToken(bytes count: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: count)
        if SecRandomCopyBytes(kSecRandomDefault, count, &bytes) != errSecSuccess {
            var generator = SystemRandomNumberGenerator()
            for index in bytes.indices { bytes[index] = UInt8.random(in: .min ... .max, using: &generator) }
        }
        return base64URL(Data(bytes))
    }

    /// `maxAge` asks the issuer for a sign-in at most that many seconds old.
    static func authorizationURL(metadata: OIDCProviderMetadata, clientID: String, redirectURI: URL, secrets: OIDCRequestSecrets,
                                 maxAge: Int?) -> URL? {
        var scopes = ["openid"]
        if metadata.scopesSupported?.contains("offline_access") == true { scopes.append("offline_access") }
        var items = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI.absoluteString),
            URLQueryItem(name: "scope", value: scopes.joined(separator: " ")),
            URLQueryItem(name: "code_challenge", value: secrets.pkce.challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: secrets.state),
            URLQueryItem(name: "nonce", value: secrets.nonce),
        ]
        if let maxAge { items.append(URLQueryItem(name: "max_age", value: String(max(maxAge, 0)))) }
        guard var components = URLComponents(url: metadata.authorizationEndpoint, resolvingAgainstBaseURL: false) else { return nil }
        components.queryItems = (components.queryItems ?? []) + items
        // `+` is a space in a form-encoded query; encode it so a value is read back as sent.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.url
    }

    /// The authorization code from the redirect, after checking `state`.
    static func code(fromCallback url: URL, expectedState: String) throws(OIDCError) -> String {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        guard value("state") == expectedState else { throw .stateMismatch }
        if let error = value("error") { throw .authorizationError(error) }
        guard let code = value("code"), !code.isEmpty else { throw .missingCode }
        return code
    }

    static func codeExchangeRequest(metadata: OIDCProviderMetadata, code: String, redirectURI: URL, verifier: String, clientID: String) -> URLRequest {
        formRequest(metadata.tokenEndpoint, [
            ("grant_type", "authorization_code"),
            ("code", code),
            ("redirect_uri", redirectURI.absoluteString),
            ("client_id", clientID),
            ("code_verifier", verifier),
        ])
    }

    static func refreshRequest(metadata: OIDCProviderMetadata, refreshToken: String, clientID: String) -> URLRequest {
        formRequest(metadata.tokenEndpoint, [
            ("grant_type", "refresh_token"),
            ("refresh_token", refreshToken),
            ("client_id", clientID),
        ])
    }

    /// Decodes the token endpoint's answer, mapping an OAuth error body to its code only.
    static func tokenResponse(data: Data, response: URLResponse) throws(OIDCError) -> OIDCTokenResponse {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let error = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            throw .tokenRequestFailed(status: status, error: error)
        }
        guard let decoded = try? JSONDecoder().decode(OIDCTokenResponse.self, from: data) else { throw .malformedResponse }
        return decoded
    }

    /// `application/x-www-form-urlencoded`: only unreserved characters stay as they are.
    static func formEncoded(_ pairs: [(String, String)]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let body = pairs.map { name, value in
            "\(name.addingPercentEncoding(withAllowedCharacters: allowed) ?? name)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value)"
        }.joined(separator: "&")
        return Data(body.utf8)
    }

    private static func formRequest(_ url: URL, _ pairs: [(String, String)]) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = formEncoded(pairs)
        return request
    }
}
