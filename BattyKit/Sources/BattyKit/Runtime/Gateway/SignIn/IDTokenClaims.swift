// IDTokenClaims.swift

import BelfryProtocol
import Foundation

/// The claims Batty reads from an ID token. The signature isn't checked here: the server
/// verifies every token against the issuer's keys. Never printed whole.
nonisolated struct IDTokenClaims: Equatable, Sendable {
    var issuer: String?
    var audience: [String]
    var expiresAt: Date?
    var authTime: Date?
    var nonce: String?
    var subject: String?
    /// For display only.
    var email: String?
    var preferredUsername: String?
    var name: String?

    init(compact token: String) throws(OIDCError) {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, let payload = Self.decodeBase64URL(String(parts[1])),
              let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
            throw .malformedIDToken
        }
        issuer = object["iss"] as? String
        if let single = object["aud"] as? String {
            audience = [single]
        } else {
            audience = (object["aud"] as? [Any])?.compactMap { $0 as? String } ?? []
        }
        expiresAt = (object["exp"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
        authTime = (object["auth_time"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
        nonce = object["nonce"] as? String
        subject = object["sub"] as? String
        email = object["email"] as? String
        preferredUsername = object["preferred_username"] as? String
        name = object["name"] as? String
    }

    /// Checks issuer and audience, and the nonce on a code exchange (a refreshed ID token may
    /// leave it out).
    func validate(account: AccountRequirements, nonce expected: String?) throws(OIDCError) {
        guard issuer == account.issuer else { throw .wrongIssuer }
        guard audience.contains(account.audience) else { throw .wrongAudience }
        if let expected, nonce != expected { throw .nonceMismatch }
        guard expiresAt != nil else { throw .malformedIDToken }
    }

    var displayName: String? {
        [name, preferredUsername, email].compactMap { $0 }.first { !$0.isEmpty }
    }

    static func decodeBase64URL(_ text: String) -> Data? {
        var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64.append("=") }
        return Data(base64Encoded: base64)
    }
}
