// AccountSignInTestSupport.swift

@testable import BattyKit
import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol

/// An issuer's HTTP side for `AccountSignInStore`: discovery, the code exchange and the refresh
/// grant. Tokens are unsigned; nothing on the app side checks a signature.
nonisolated final class FakeOIDCServer: HTTPFetching, @unchecked Sendable {
    static let issuer = "https://id.example.test/tenant"
    static let audience = "belfry-test"
    static let account = AccountRequirements(issuer: issuer, audience: audience, recentSignInSeconds: 600)

    private let lock = NSLock()
    private var requests: [URLRequest] = []
    private var issuedNonce: String?
    var offersOfflineAccess = true
    var authTime: Date
    var issuedAt: Date
    var lifetime: TimeInterval = 300
    var refreshFails = false
    /// What a refresh gets instead of a token, if anything.
    var refreshAnswer: RefreshAnswer?

    let heldRefreshes = AsyncMailbox<Bool>()
    let releaseRefresh = AsyncMailbox<Bool>()

    enum RefreshAnswer: Sendable {
        /// Waits for `releaseRefresh`, then goes on as without an answer.
        case held
        case failure(URLError.Code)
        case http(Int, String)
    }
    var name: String? = "Owner Name"

    init(now: Date) {
        authTime = now
        issuedAt = now
    }

    var recorded: [URLRequest] { lock.withLock { requests } }
    var refreshCount: Int { tokenRequests.count { String(decoding: $0.httpBody ?? Data(), as: UTF8.self).contains("grant_type=refresh_token") } }
    var tokenRequests: [URLRequest] { recorded.filter { $0.url?.path().hasSuffix("/token") == true } }
    var discoveryCount: Int { recorded.filter { $0.url?.path().hasSuffix("openid-configuration") == true }.count }

    func setNonce(_ nonce: String?) { lock.withLock { issuedNonce = nonce } }

    static func idToken(issuer: String = issuer, audience: Any = audience, exp: Date, authTime: Date?, nonce: String?, name: String? = nil) -> String {
        var claims: [String: Any] = ["iss": issuer, "aud": audience, "sub": "owner", "exp": exp.timeIntervalSince1970]
        if let authTime { claims["auth_time"] = authTime.timeIntervalSince1970 }
        if let nonce { claims["nonce"] = nonce }
        if let name { claims["name"] = name }
        let header = OIDCAuthorization.base64URL(Data(#"{"alg":"ES256"}"#.utf8))
        let payload = OIDCAuthorization.base64URL(try! JSONSerialization.data(withJSONObject: claims))
        return "\(header).\(payload).c2ln"
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        lock.withLock { requests.append(request) }
        let url = request.url!
        func reply(_ status: Int, _ object: [String: Any]) -> (Data, URLResponse) {
            (try! JSONSerialization.data(withJSONObject: object), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        if url.path().hasSuffix("/.well-known/openid-configuration") {
            var scopes = ["openid", "email"]
            if offersOfflineAccess { scopes.append("offline_access") }
            return reply(200, ["issuer": Self.issuer, "authorization_endpoint": "https://id.example.test/tenant/authorize",
                               "token_endpoint": "https://id.example.test/tenant/token", "scopes_supported": scopes,
                               "code_challenge_methods_supported": ["S256"]])
        }
        let form = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
        if form.contains("grant_type=refresh_token") {
            switch refreshAnswer {
            case .held:
                heldRefreshes.put(true)
                _ = await releaseRefresh.next()
            case .failure(let code): throw URLError(code)
            case .http(let status, let body):
                return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
            case nil: break
            }
            if refreshFails { return reply(400, ["error": "invalid_grant"]) }
            let token = Self.idToken(exp: issuedAt.addingTimeInterval(lifetime), authTime: authTime, nonce: nil, name: name)
            return reply(200, ["id_token": token, "expires_in": Int(lifetime)])
        }
        let nonce = lock.withLock { issuedNonce }
        let token = Self.idToken(exp: issuedAt.addingTimeInterval(lifetime), authTime: authTime, nonce: nonce, name: name)
        var body: [String: Any] = ["id_token": token, "access_token": "unused", "token_type": "Bearer", "expires_in": Int(lifetime)]
        if offersOfflineAccess { body["refresh_token"] = "refresh-1" }
        return reply(200, body)
    }
}

/// Plays the browser sheet: answers each authorization URL with a redirect carrying its
/// `state` and a code, or cancels.
@MainActor
final class FakeWebAuthPresenter: WebAuthenticationPresenting {
    var urls: [URL] = []
    var schemes: [String] = []
    var cancels = false
    /// Holds the page open until it is resumed.
    var holds = false
    let shown = AsyncMailbox<URL>()
    let release = AsyncMailbox<Bool>()
    let server: FakeOIDCServer

    init(server: FakeOIDCServer) {
        self.server = server
    }

    func authenticate(url: URL, callbackScheme: String) async throws -> URL {
        urls.append(url)
        schemes.append(callbackScheme)
        shown.put(url)
        if holds { _ = await release.next() }
        if cancels { throw OIDCError.cancelled }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let state = items.first { $0.name == "state" }?.value ?? ""
        server.setNonce(items.first { $0.name == "nonce" }?.value)
        return URL(string: "\(callbackScheme):/oauth2/callback?code=the-code&state=\(state)")!
    }

    func query(_ name: String, at index: Int = 0) -> String? {
        // A page that never showed fails its test, not the whole process.
        guard urls.indices.contains(index) else { return nil }
        return URLComponents(url: urls[index], resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
    }
}

@MainActor
final class SignInClock {
    var now: Date
    init(_ now: Date) { self.now = now }
    func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
}

@MainActor
final class GatewayCallRecorder {
    var calls: [GatewayCall] = []
}

@MainActor
struct SignInKit {
    static let start = Date(timeIntervalSince1970: 1_900_000_000)
    let clock: SignInClock
    let server: FakeOIDCServer
    let presenter: FakeWebAuthPresenter
    let gateway: GatewayCallRecorder
    let store: AccountSignInStore

    init(variant: ServiceNames.Variant = .beta) {
        let clock = SignInClock(Self.start)
        let server = FakeOIDCServer(now: Self.start)
        let gateway = GatewayCallRecorder()
        let presenter = FakeWebAuthPresenter(server: server)
        self.clock = clock
        self.server = server
        self.gateway = gateway
        self.presenter = presenter
        store = AccountSignInStore(presenter: presenter, fetcher: server, variant: variant, now: { clock.now },
                                   sendToGateway: { gateway.calls.append($0) })
    }

    func request(_ need: GatewayTokenNeed) -> GatewayTokenRequest {
        GatewayTokenRequest(id: 1, account: FakeOIDCServer.account, serverName: "mini", need: need)
    }
}

// The fakes record what the store sent them; leave them out of a dump of the store, so a
// redaction test sees only what the store itself holds.
extension FakeOIDCServer: CustomReflectable {
    var customMirror: Mirror { Mirror(self, children: []) }
}

extension FakeWebAuthPresenter: CustomReflectable {
    nonisolated var customMirror: Mirror { Mirror(self, children: []) }
}
