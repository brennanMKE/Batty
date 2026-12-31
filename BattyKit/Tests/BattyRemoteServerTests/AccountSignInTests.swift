// AccountSignInTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

nonisolated struct OIDCAuthorizationTests {
    static let metadata = OIDCProviderMetadata(
        issuer: FakeOIDCServer.issuer, authorizationEndpoint: URL(string: "https://id.example.test/tenant/authorize?prompt=login")!,
        tokenEndpoint: URL(string: "https://id.example.test/tenant/token")!, scopesSupported: ["openid"], codeChallengeMethodsSupported: ["S256"])
    static let redirect = URL(string: "co.sstools.batty.beta:/oauth2/callback")!

    private func query(_ url: URL?) -> [String: String] {
        Dictionary((URLComponents(url: url!, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") },
                   uniquingKeysWith: { first, _ in first })
    }

    private func form(_ request: URLRequest) -> [String: String] {
        Dictionary(String(decoding: request.httpBody ?? Data(), as: UTF8.self).split(separator: "&").map { pair in
            let parts = pair.split(separator: "=", maxSplits: 1).map { String($0).removingPercentEncoding ?? String($0) }
            return (parts[0], parts.count > 1 ? parts[1] : "")
        }, uniquingKeysWith: { first, _ in first })
    }

    @Test func pkceChallengeMatchesRFC7636Vector() {
        let pkce = PKCE(verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
        #expect(pkce.challenge == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    @Test func verifierUsesUnreservedCharsetAndLength() {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let first = PKCE.generate()
        #expect(first.verifier.count == 64)
        #expect((43...128).contains(first.verifier.count))
        #expect(first.verifier.unicodeScalars.allSatisfy { allowed.contains($0) })
        #expect(PKCE.generate().verifier != first.verifier)
        #expect("\(first)" == "<pkce>")
        #expect(!String(reflecting: first).contains(first.verifier))
        let secrets = OIDCRequestSecrets.generate()
        var dumped = ""
        dump(secrets, to: &dumped)
        for text in ["\(secrets)", dumped] {
            #expect(!text.contains(secrets.state))
            #expect(!text.contains(secrets.nonce))
            #expect(!text.contains(secrets.pkce.verifier))
        }
    }

    @Test func authorizationURLCarriesClientIDRedirectStateNonceChallenge() {
        let secrets = OIDCRequestSecrets(pkce: PKCE(verifier: "v".padding(toLength: 64, withPad: "v", startingAt: 0)), state: "st+ate", nonce: "no/nce")
        let url = OIDCAuthorization.authorizationURL(metadata: Self.metadata, clientID: "belfry-test", redirectURI: Self.redirect, secrets: secrets, maxAge: nil)
        let items = query(url)
        #expect(url?.host() == "id.example.test")
        #expect(url?.path() == "/tenant/authorize")
        #expect(items["prompt"] == "login")
        #expect(items["response_type"] == "code")
        #expect(items["client_id"] == "belfry-test")
        #expect(items["redirect_uri"] == Self.redirect.absoluteString)
        #expect(items["scope"] == "openid")
        #expect(items["code_challenge"] == secrets.pkce.challenge)
        #expect(items["code_challenge_method"] == "S256")
        #expect(items["state"] == "st+ate")
        #expect(items["nonce"] == "no/nce")
        #expect(items["max_age"] == nil)
        #expect(items["client_secret"] == nil)
    }

    @Test func recentSignInAddsMaxAge() {
        let url = OIDCAuthorization.authorizationURL(metadata: Self.metadata, clientID: "c", redirectURI: Self.redirect, secrets: .generate(), maxAge: 300)
        #expect(query(url)["max_age"] == "300")
    }

    @Test func offlineAccessOnlyWhenAdvertised() {
        var metadata = Self.metadata
        metadata.scopesSupported = ["openid", "offline_access"]
        #expect(query(OIDCAuthorization.authorizationURL(metadata: metadata, clientID: "c", redirectURI: Self.redirect, secrets: .generate(), maxAge: nil))["scope"] == "openid offline_access")
        metadata.scopesSupported = nil
        #expect(query(OIDCAuthorization.authorizationURL(metadata: metadata, clientID: "c", redirectURI: Self.redirect, secrets: .generate(), maxAge: nil))["scope"] == "openid")
    }

    @Test func callbackRejectsWrongState() throws {
        #expect(throws: OIDCError.stateMismatch) {
            try OIDCAuthorization.code(fromCallback: URL(string: "co.sstools.batty:/oauth2/callback?code=c&state=other")!, expectedState: "mine")
        }
        #expect(throws: OIDCError.stateMismatch) {
            try OIDCAuthorization.code(fromCallback: URL(string: "co.sstools.batty:/oauth2/callback?code=c")!, expectedState: "mine")
        }
        #expect(try OIDCAuthorization.code(fromCallback: URL(string: "co.sstools.batty:/oauth2/callback?code=c&state=mine")!, expectedState: "mine") == "c")
    }

    @Test func callbackSurfacesErrorParameter() {
        #expect(throws: OIDCError.authorizationError("access_denied")) {
            try OIDCAuthorization.code(fromCallback: URL(string: "co.sstools.batty:/oauth2/callback?error=access_denied&state=s")!, expectedState: "s")
        }
        #expect(throws: OIDCError.missingCode) {
            try OIDCAuthorization.code(fromCallback: URL(string: "co.sstools.batty:/oauth2/callback?state=s")!, expectedState: "s")
        }
    }

    @Test func codeExchangeFormHasVerifier() {
        let request = OIDCAuthorization.codeExchangeRequest(metadata: Self.metadata, code: "a/b+c", redirectURI: Self.redirect, verifier: "the-verifier", clientID: "belfry-test")
        #expect(request.httpMethod == "POST")
        #expect(request.url == Self.metadata.tokenEndpoint)
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded")
        let fields = form(request)
        #expect(fields == ["grant_type": "authorization_code", "code": "a/b+c", "redirect_uri": Self.redirect.absoluteString,
                           "client_id": "belfry-test", "code_verifier": "the-verifier"])
        #expect(!String(decoding: request.httpBody!, as: UTF8.self).contains("a/b+c"))
    }

    @Test func refreshFormHasNoVerifier() {
        let fields = form(OIDCAuthorization.refreshRequest(metadata: Self.metadata, refreshToken: "r", clientID: "belfry-test"))
        #expect(fields == ["grant_type": "refresh_token", "refresh_token": "r", "client_id": "belfry-test"])
    }

    @Test func tokenErrorsCarryOnlyTheErrorCode() {
        let response = HTTPURLResponse(url: Self.metadata.tokenEndpoint, statusCode: 400, httpVersion: nil, headerFields: nil)!
        let body = Data(#"{"error":"invalid_grant","error_description":"code abc123 expired"}"#.utf8)
        #expect(throws: OIDCError.tokenRequestFailed(status: 400, error: "invalid_grant")) {
            try OIDCAuthorization.tokenResponse(data: body, response: response)
        }
        let tokens = OIDCTokenResponse(idToken: "secret.id.token", refreshToken: "secret-refresh", expiresIn: 60)
        var dumped = ""
        dump(tokens, to: &dumped)
        for text in ["\(tokens)", String(reflecting: tokens), dumped] {
            #expect(!text.contains("secret"))
        }
    }
}

@MainActor
struct OIDCDiscoveryTests {
    @Test func wellKnownURLKeepsIssuerPath() throws {
        #expect(try OIDCDiscovery.wellKnownURL(issuer: "https://id.example.test/tenant").absoluteString == "https://id.example.test/tenant/.well-known/openid-configuration")
        #expect(try OIDCDiscovery.wellKnownURL(issuer: "https://id.example.test/").absoluteString == "https://id.example.test/.well-known/openid-configuration")
        #expect(try OIDCDiscovery.wellKnownURL(issuer: "https://id.example.test").absoluteString == "https://id.example.test/.well-known/openid-configuration")
        #expect(throws: OIDCError.invalidIssuer) { try OIDCDiscovery.wellKnownURL(issuer: "http://id.example.test") }
        #expect(throws: OIDCError.invalidIssuer) { try OIDCDiscovery.wellKnownURL(issuer: "not a url") }
    }

    @Test func rejectsIssuerMismatch() async {
        let server = FakeOIDCServer(now: Date())
        let discovery = OIDCDiscovery(fetcher: server)
        await #expect(throws: OIDCError.issuerMismatch) {
            try await discovery.metadata(issuer: "https://id.example.test/other")
        }
    }

    @Test func rejectsNonHTTPSEndpoints() async {
        let discovery = OIDCDiscovery(fetcher: StaticFetcher(json: #"{"issuer":"https://a.test","authorization_endpoint":"http://a.test/auth","token_endpoint":"https://a.test/token"}"#))
        await #expect(throws: OIDCError.insecureEndpoint) {
            try await discovery.metadata(issuer: "https://a.test")
        }
    }

    @Test func metadataCachedPerIssuer() async throws {
        let server = FakeOIDCServer(now: Date())
        let discovery = OIDCDiscovery(fetcher: server)
        let first = try await discovery.metadata(issuer: FakeOIDCServer.issuer)
        let second = try await discovery.metadata(issuer: FakeOIDCServer.issuer)
        #expect(first == second)
        #expect(server.discoveryCount == 1)
    }
}

nonisolated struct StaticFetcher: HTTPFetching {
    let json: String

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}

nonisolated struct IDTokenClaimsTests {
    static let account = FakeOIDCServer.account
    static let exp = Date(timeIntervalSince1970: 1_900_000_300)

    @Test func parsesStringAndArrayAudience() throws {
        #expect(try IDTokenClaims(compact: FakeOIDCServer.idToken(exp: Self.exp, authTime: nil, nonce: nil)).audience == ["belfry-test"])
        let array = try IDTokenClaims(compact: FakeOIDCServer.idToken(audience: ["other", "belfry-test"], exp: Self.exp, authTime: nil, nonce: nil))
        #expect(array.audience == ["other", "belfry-test"])
        try array.validate(account: Self.account, nonce: nil)
        #expect(throws: OIDCError.malformedIDToken) { try IDTokenClaims(compact: "not-a-jwt") }
    }

    @Test func parsesExpAndAuthTime() throws {
        let auth = Date(timeIntervalSince1970: 1_899_999_000)
        let claims = try IDTokenClaims(compact: FakeOIDCServer.idToken(exp: Self.exp, authTime: auth, nonce: "n", name: "Owner"))
        #expect(claims.expiresAt == Self.exp)
        #expect(claims.authTime == auth)
        #expect(claims.nonce == "n")
        #expect(claims.displayName == "Owner")
    }

    @Test func rejectsWrongIssuer() throws {
        let claims = try IDTokenClaims(compact: FakeOIDCServer.idToken(issuer: "https://evil.test", exp: Self.exp, authTime: nil, nonce: nil))
        #expect(throws: OIDCError.wrongIssuer) { try claims.validate(account: Self.account, nonce: nil) }
    }

    @Test func rejectsMissingAudience() throws {
        let claims = try IDTokenClaims(compact: FakeOIDCServer.idToken(audience: "someone-else", exp: Self.exp, authTime: nil, nonce: nil))
        #expect(throws: OIDCError.wrongAudience) { try claims.validate(account: Self.account, nonce: nil) }
    }

    @Test func rejectsNonceMismatch() throws {
        let claims = try IDTokenClaims(compact: FakeOIDCServer.idToken(exp: Self.exp, authTime: nil, nonce: "theirs"))
        #expect(throws: OIDCError.nonceMismatch) { try claims.validate(account: Self.account, nonce: "mine") }
        try claims.validate(account: Self.account, nonce: "theirs")
        // A refreshed token may leave the nonce out.
        try claims.validate(account: Self.account, nonce: nil)
    }
}

@MainActor
struct AccountSignInStoreTests {
    static let account = FakeOIDCServer.account

    private func token(_ result: GatewayTokenResponse.Result) -> GatewayBearerToken? {
        if case .token(let token) = result { return token }
        return nil
    }

    @Test func signInStoresTokenAndDisplayName() async {
        let kit = SignInKit()
        #expect(kit.store.state(for: Self.account) == .signedOut)
        #expect(await kit.store.signIn(account: Self.account, serverName: "mini", recent: false))
        #expect(kit.store.state(for: Self.account) == .signedIn(displayName: "Owner Name", authTime: SignInKit.start))
        #expect(kit.presenter.query("client_id") == "belfry-test")
        #expect(kit.presenter.query("max_age") == nil)
        #expect(kit.presenter.query("scope") == "openid offline_access")
        let exchange = String(decoding: kit.server.tokenRequests.first?.httpBody ?? Data(), as: UTF8.self)
        #expect(exchange.contains("code=the-code"))
        #expect(exchange.contains("code_verifier="))
        let answered = token(await kit.store.answer(kit.request(.signedIn)))
        #expect(answered?.expiresAt == SignInKit.start.addingTimeInterval(300))
        #expect(answered?.authTime == SignInKit.start)
        #expect(answered.map { (try? IDTokenClaims(compact: $0.value))?.audience } == ["belfry-test"])
        // The gateway is told to drop whatever older token it holds.
        #expect(kit.gateway.calls == [.signOut(issuer: Self.account.issuer, audience: Self.account.audience)])
    }

    @Test func answerHitDoesNoNetwork() async {
        let kit = SignInKit()
        await kit.store.signIn(account: Self.account, serverName: "mini", recent: false)
        let before = kit.server.recorded.count
        for _ in 0..<3 {
            #expect(token(await kit.store.answer(kit.request(.signedIn))) != nil)
        }
        #expect(token(await kit.store.answer(kit.request(.recentSignIn(maxAge: nil)))) != nil)
        #expect(kit.server.recorded.count == before)
        #expect(kit.presenter.urls.count == 1)
    }

    @Test func expiredTokenRefreshes() async {
        let kit = SignInKit()
        await kit.store.signIn(account: Self.account, serverName: "mini", recent: false)
        kit.clock.advance(300 - AccountSignInStore.expiryMargin)
        kit.server.issuedAt = kit.clock.now
        kit.server.authTime = kit.clock.now
        let refreshed = token(await kit.store.answer(kit.request(.signedIn)))
        #expect(refreshed?.expiresAt == kit.clock.now.addingTimeInterval(300))
        // A refresh keeps the original sign-in time, whatever the new token claims.
        #expect(refreshed?.authTime == SignInKit.start)
        let last = String(decoding: kit.server.tokenRequests.last?.httpBody ?? Data(), as: UTF8.self)
        #expect(last.contains("grant_type=refresh_token"))
        #expect(!last.contains("code_verifier"))
        #expect(kit.presenter.urls.count == 1)
    }

    @Test func expiredWithoutRefreshAnswersSignInRequired() async {
        let kit = SignInKit()
        kit.server.offersOfflineAccess = false
        await kit.store.signIn(account: Self.account, serverName: "mini", recent: false)
        kit.clock.advance(300)
        #expect(await kit.store.answer(kit.request(.signedIn)) == .signInRequired(recent: false))
        #expect(kit.store.state(for: Self.account) == .signedOut)
        #expect(kit.presenter.urls.count == 1)
        let failing = SignInKit()
        await failing.store.signIn(account: Self.account, serverName: "mini", recent: false)
        failing.server.refreshFails = true
        failing.clock.advance(300)
        #expect(await failing.store.answer(failing.request(.recentSignIn(maxAge: nil))) == .signInRequired(recent: true))
    }

    private static let unavailable = GatewayTokenResponse.Result.signInRequired(recent: false, accountUnreachable: true)

    /// Signed in, with a token that has run out and a renewal that gets `answer`.
    private func expired(_ answer: FakeOIDCServer.RefreshAnswer) async -> SignInKit {
        let kit = SignInKit()
        await kit.store.signIn(account: Self.account, serverName: "mini", recent: false)
        kit.clock.advance(300)
        kit.server.issuedAt = kit.clock.now
        kit.server.refreshAnswer = answer
        return kit
    }

    @Test(arguments: [
        FakeOIDCServer.RefreshAnswer.failure(.notConnectedToInternet), .failure(.cannotFindHost), .failure(.timedOut),
        .http(500, ""), .http(503, #"{"error":"temporarily_unavailable"}"#), .http(429, #"{"error":"slow_down"}"#),
        .http(400, #"{"error":"temporarily_unavailable"}"#), .http(403, "<html>"), .http(302, ""), .http(200, "<html>"),
    ])
    func aRefreshThatFailsForNowKeepsTheSignIn(answer: FakeOIDCServer.RefreshAnswer) async {
        let kit = await expired(answer)
        #expect(await kit.store.answer(kit.request(.signedIn)) == Self.unavailable)
        #expect(kit.store.state(for: Self.account) == .signedIn(displayName: "Owner Name", authTime: SignInKit.start))
        kit.server.refreshAnswer = nil
        kit.clock.advance(5)
        #expect(token(await kit.store.answer(kit.request(.signedIn)))?.expiresAt == SignInKit.start.addingTimeInterval(600))
        #expect(kit.presenter.urls.count == 1)
    }

    @Test(arguments: [
        FakeOIDCServer.RefreshAnswer.http(400, #"{"error":"invalid_grant"}"#), .http(400, ""), .http(401, ""),
        .http(401, #"{"error":"invalid_client"}"#), .http(403, #"{"error":"access_denied"}"#),
        // Accepted, but without an ID token.
        .http(200, #"{"access_token":"unused"}"#),
    ])
    func aRefusedRefreshSignsOut(answer: FakeOIDCServer.RefreshAnswer) async {
        let kit = await expired(answer)
        #expect(await kit.store.answer(kit.request(.signedIn)) == .signInRequired(recent: false))
        #expect(kit.store.state(for: Self.account) == .signedOut)
        #expect(await kit.store.answer(kit.request(.signedIn)) == .signInRequired(recent: false))
        #expect(kit.server.refreshCount == 1)
        #expect(kit.presenter.urls.count == 1)
    }

    /// The gateway asks as often as its servers need a token; the account's service hears less.
    @Test(arguments: [(FakeOIDCServer.RefreshAnswer.failure(.notConnectedToInternet), 30), (.http(500, ""), 300)])
    func anAccountServiceIsNotAskedOverAndOver(answer: FakeOIDCServer.RefreshAnswer, longest: TimeInterval) async {
        let kit = await expired(answer)
        var asked = 0
        for delay in [5, 10, 20, 40, 80, 160, 320, 640].map({ min($0, longest) }) {
            #expect(await kit.store.answer(kit.request(.signedIn)) == Self.unavailable)
            asked += 1
            kit.clock.advance(delay - 1)
            #expect(await kit.store.answer(kit.request(.signedIn)) == Self.unavailable)
            #expect(kit.server.refreshCount == asked)
            kit.clock.advance(1)
        }
    }

    @Test func aNewSignInEndsThePauseBetweenRefreshes() async {
        let kit = await expired(.failure(.notConnectedToInternet))
        #expect(await kit.store.answer(kit.request(.signedIn)) == Self.unavailable)
        kit.server.refreshAnswer = nil
        await kit.store.signIn(account: Self.account, serverName: "mini", recent: false)
        #expect(token(await kit.store.answer(kit.request(.signedIn))) != nil)
        kit.clock.advance(300)
        kit.server.issuedAt = kit.clock.now
        #expect(token(await kit.store.answer(kit.request(.signedIn))) != nil)
        #expect(kit.server.refreshCount == 2)
    }

    @Test func aSignOutDuringARefreshWins() async {
        let kit = await expired(.held)
        let asks = [Task { await kit.store.answer(kit.request(.signedIn)) }, Task { await kit.store.answer(kit.request(.signedIn)) }]
        #expect(await kit.server.heldRefreshes.next() != nil)
        await kit.store.signOut(account: Self.account)
        kit.server.releaseRefresh.put(true)
        for ask in asks { #expect(await ask.value == .signInRequired(recent: false)) }
        #expect(kit.store.state(for: Self.account) == .signedOut)
    }

    @Test func aRefusalOfTheOldTokenLeavesANewSignInAlone() async {
        let kit = await expired(.held)
        let asks = [Task { await kit.store.answer(kit.request(.signedIn)) }, Task { await kit.store.answer(kit.request(.signedIn)) }]
        #expect(await kit.server.heldRefreshes.next() != nil)
        await kit.store.signIn(account: Self.account, serverName: "mini", recent: false)
        kit.server.refreshFails = true
        kit.server.releaseRefresh.put(true)
        for ask in asks { #expect(token(await ask.value) != nil) }
        #expect(kit.server.refreshCount == 1)
        #expect(token(await kit.store.answer(kit.request(.signedIn))) != nil)
    }

    @Test func aSignInIsToldOnceTheGatewayDroppedItsToken() async {
        let kit = SignInKit()
        var told: [GatewayAccountKey] = []
        kit.store.onSignedIn = { key in
            #expect(kit.gateway.calls.count == 1)
            told.append(key)
        }
        await kit.store.signIn(account: Self.account, serverName: "mini", recent: false)
        #expect(told == [GatewayAccountKey(Self.account)])
        kit.presenter.cancels = true
        await kit.store.signIn(account: Self.account, serverName: "mini", recent: true)
        #expect(told.count == 1)
    }

    @Test func recentNeedWithOldAuthTimeAnswersSignInRequiredWithoutPresenting() async {
        let kit = SignInKit()
        kit.server.authTime = SignInKit.start.addingTimeInterval(-900)
        await kit.store.signIn(account: Self.account, serverName: "mini", recent: false)
        #expect(token(await kit.store.answer(kit.request(.signedIn))) != nil)
        #expect(await kit.store.answer(kit.request(.recentSignIn(maxAge: nil))) == .signInRequired(recent: true))
        #expect(!kit.store.hasRecentSignIn(Self.account))
        #expect(kit.presenter.urls.count == 1)
        // An explicit window from a challenge is honoured too.
        let fresh = SignInKit()
        fresh.server.authTime = SignInKit.start.addingTimeInterval(-200)
        await fresh.store.signIn(account: Self.account, serverName: "mini", recent: false)
        #expect(token(await fresh.store.answer(fresh.request(.recentSignIn(maxAge: nil)))) != nil)
        #expect(await fresh.store.answer(fresh.request(.recentSignIn(maxAge: 120))) == .signInRequired(recent: true))
    }

    @Test func recentSignInAsksForMaxAge() async {
        let kit = SignInKit()
        await kit.store.signIn(account: Self.account, serverName: "mini", recent: true)
        #expect(kit.presenter.query("max_age") == "300")
    }

    @Test func cancelledSignInLeavesSignedOutSilently() async {
        let kit = SignInKit()
        kit.presenter.cancels = true
        #expect(await kit.store.signIn(account: Self.account, serverName: "mini", recent: false) == false)
        #expect(kit.store.state(for: Self.account) == .signedOut)
        #expect(kit.server.tokenRequests.isEmpty)
        #expect(kit.gateway.calls.isEmpty)
        #expect(await kit.store.answer(kit.request(.signedIn)) == .signInRequired(recent: false))
    }

    @Test func signOutClearsAndSendsGatewaySignOut() async {
        let kit = SignInKit()
        await kit.store.signIn(account: Self.account, serverName: "mini", recent: false)
        kit.gateway.calls.removeAll()
        await kit.store.signOut(account: Self.account)
        #expect(kit.store.state(for: Self.account) == .signedOut)
        #expect(kit.gateway.calls == [.signOut(issuer: Self.account.issuer, audience: Self.account.audience)])
        #expect(await kit.store.answer(kit.request(.signedIn)) == .signInRequired(recent: false))
    }

    @Test func redirectSchemeDiffersByVariant() async {
        #expect(AccountSignInStore.redirectURI(for: .beta).absoluteString == "co.sstools.batty.beta:/oauth2/callback")
        #expect(AccountSignInStore.redirectURI(for: .prod).absoluteString == "co.sstools.batty:/oauth2/callback")
        let kit = SignInKit(variant: .prod)
        await kit.store.signIn(account: Self.account, serverName: "mini", recent: false)
        #expect(kit.presenter.schemes == ["co.sstools.batty"])
        #expect(kit.presenter.query("redirect_uri") == "co.sstools.batty:/oauth2/callback")
    }

    @Test func storeNeverShowsTokensOrRequestSecrets() async throws {
        let kit = SignInKit()
        await kit.store.signIn(account: Self.account, serverName: "mini", recent: false)
        let answered = try #require(token(await kit.store.answer(kit.request(.signedIn))))
        let state = try #require(kit.presenter.query("state"))
        let nonce = try #require(kit.presenter.query("nonce"))
        let exchange = String(decoding: kit.server.tokenRequests.first?.httpBody ?? Data(), as: UTF8.self)
        let verifier = try #require(exchange.split(separator: "&").first { $0.hasPrefix("code_verifier=") }?.dropFirst("code_verifier=".count))
        var dumped = ""
        dump(kit.store, to: &dumped)
        dump(answered, to: &dumped)
        let texts = [dumped, "\(answered)", String(reflecting: answered), "\(kit.store.state(for: Self.account))"]
        let secrets = [answered.value, "refresh-1", "the-code", state, nonce, String(verifier)]
        for (textIndex, text) in texts.enumerated() {
            for (secretIndex, secret) in secrets.enumerated() {
                #expect(!text.contains(secret), "text \(textIndex) shows secret \(secretIndex)")
            }
        }
    }

    @Test func oneSignInPerIssuerAndAudience() async {
        let kit = SignInKit()
        await kit.store.signIn(account: Self.account, serverName: "mini", recent: false)
        // Another server naming the same account (a different recent window) shares it.
        let sameAccount = AccountRequirements(issuer: Self.account.issuer, audience: Self.account.audience, recentSignInSeconds: 300)
        #expect(kit.store.state(for: sameAccount) == .signedIn(displayName: "Owner Name", authTime: SignInKit.start))
        let other = AccountRequirements(issuer: Self.account.issuer, audience: "other", recentSignInSeconds: 600)
        #expect(kit.store.state(for: other) == .signedOut)
    }
}
