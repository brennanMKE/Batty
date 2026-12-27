// GatewayTokenBrokerTests.swift

@testable import BattyGatewayCore
import BelfryClient
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// Plays the app for a `GatewayTokenBroker`: counts asks and answers each with `answer`,
/// optionally after a gate opens.
nonisolated final class FakeTokenAsker: @unchecked Sendable {
    private let lock = NSLock()
    private var asked: [(GatewayAccountKey, GatewayTokenNeed)] = []
    private var gate: AsyncMailbox<Bool>?
    var answer: @Sendable (AccountRequirements, GatewayTokenNeed) throws -> GatewayTokenResponse.Result
    let entered = AsyncMailbox<Int>()

    init(answer: @escaping @Sendable (AccountRequirements, GatewayTokenNeed) throws -> GatewayTokenResponse.Result) {
        self.answer = answer
    }

    var count: Int { lock.withLock { asked.count } }
    var needs: [GatewayTokenNeed] { lock.withLock { asked.map(\.1) } }

    func holdAsks() {
        lock.withLock { gate = AsyncMailbox<Bool>() }
    }

    func releaseAsks() {
        lock.withLock { gate }?.put(true)
    }

    var ask: GatewayTokenBroker.Ask {
        { [self] account, _, need in
            let (n, gate) = lock.withLock { () -> (Int, AsyncMailbox<Bool>?) in
                asked.append((GatewayAccountKey(account), need))
                return (asked.count, gate)
            }
            entered.put(n)
            if let gate { _ = await gate.next() }
            return try answer(account, need)
        }
    }
}

nonisolated final class TokenTestNow: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date
    init(_ value: Date) { self.value = value }
    var now: Date { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value = value.addingTimeInterval(seconds) } }
}

nonisolated struct GatewayTokenBrokerTests {
    static let start = Date(timeIntervalSince1970: 1_900_000_000)
    static let account = AccountRequirements(issuer: "https://id.example.test", audience: "belfry-test", recentSignInSeconds: 600)

    private func token(_ value: String = "tok", expiresIn: TimeInterval = 3600, authAgo: TimeInterval? = 0, at now: Date = start) -> GatewayBearerToken {
        GatewayBearerToken(value: value, expiresAt: now.addingTimeInterval(expiresIn), authTime: authAgo.map { now.addingTimeInterval(-$0) })
    }

    @Test func signedInHitAsksAppOnce() async throws {
        let clock = TokenTestNow(Self.start)
        let issued = token()
        let asker = FakeTokenAsker { _, _ in .token(issued) }
        let broker = GatewayTokenBroker(now: { clock.now }, ask: asker.ask)
        for _ in 0..<5 {
            #expect(try await broker.token(account: Self.account, serverName: "mini", need: .signedIn) == "tok")
        }
        #expect(asker.count == 1)
    }

    @Test func expiryAsksAgain() async throws {
        let clock = TokenTestNow(Self.start)
        let issued = token(expiresIn: 300)
        let asker = FakeTokenAsker { _, _ in .token(issued) }
        let broker = GatewayTokenBroker(now: { clock.now }, ask: asker.ask)
        _ = try await broker.token(account: Self.account, serverName: nil, need: .signedIn)
        clock.advance(300 - GatewayTokenBroker.expiryMargin - 1)
        _ = try await broker.token(account: Self.account, serverName: nil, need: .signedIn)
        #expect(asker.count == 1)
        clock.advance(2)
        _ = try await broker.token(account: Self.account, serverName: nil, need: .signedIn)
        #expect(asker.count == 2)
    }

    @Test func recentNeedWithRecentAuthTimeHits() async throws {
        let clock = TokenTestNow(Self.start)
        let issued = token(authAgo: 60)
        let asker = FakeTokenAsker { _, _ in .token(issued) }
        let broker = GatewayTokenBroker(now: { clock.now }, ask: asker.ask)
        _ = try await broker.token(account: Self.account, serverName: nil, need: .signedIn)
        _ = try await broker.token(account: Self.account, serverName: nil, need: .recentSignIn(maxAge: nil))
        #expect(asker.count == 1)
    }

    @Test func recentNeedWithOldAuthTimeAsksApp() async throws {
        let clock = TokenTestNow(Self.start)
        let asker = FakeTokenAsker { _, need in
            need.isRecent ? .signInRequired(recent: true) : .token(GatewayBearerToken(value: "old", expiresAt: Self.start.addingTimeInterval(3600), authTime: Self.start.addingTimeInterval(-900)))
        }
        let broker = GatewayTokenBroker(now: { clock.now }, ask: asker.ask)
        _ = try await broker.token(account: Self.account, serverName: nil, need: .signedIn)
        await #expect(throws: GatewaySignInError.signInRequired(GatewaySignInNeeded(account: Self.account, serverName: nil, recent: true, appUnavailable: false))) {
            try await broker.token(account: Self.account, serverName: nil, need: .recentSignIn(maxAge: nil))
        }
        #expect(asker.needs == [.signedIn, .recentSignIn(maxAge: nil)])
    }

    @Test func explicitMaxAgeOverridesServerWindow() async throws {
        let clock = TokenTestNow(Self.start)
        let issued = token(authAgo: 200)
        let asker = FakeTokenAsker { _, _ in .token(issued) }
        let broker = GatewayTokenBroker(now: { clock.now }, ask: asker.ask)
        _ = try await broker.token(account: Self.account, serverName: nil, need: .signedIn)
        // 200 s is within the server's 600 s, so the cache serves it.
        _ = try await broker.token(account: Self.account, serverName: nil, need: .recentSignIn(maxAge: nil))
        #expect(asker.count == 1)
        // A challenge's 120 s window is tighter: ask again.
        _ = try await broker.token(account: Self.account, serverName: nil, need: .recentSignIn(maxAge: 120))
        #expect(asker.count == 2)
        #expect(asker.needs.last == .recentSignIn(maxAge: 120))
    }

    @Test func anAskAnsweredAfterTheLastAppLeftIsNotKept() async throws {
        let issued = token()
        let asker = FakeTokenAsker { _, _ in .token(issued) }
        asker.holdAsks()
        let broker = GatewayTokenBroker(now: { Self.start }, ask: asker.ask)
        let asked = Task { try await broker.token(account: Self.account, serverName: nil, need: .signedIn) }
        #expect(await asker.entered.next() == 1)
        broker.evictAll()
        asker.releaseAsks()
        #expect(try await asked.value == "tok")
        #expect(!broker.hasCached(GatewayAccountKey(Self.account)))
    }

    @Test func concurrentAsksCoalesce() async throws {
        let clock = TokenTestNow(Self.start)
        let issued = token()
        let asker = FakeTokenAsker { _, _ in .token(issued) }
        asker.holdAsks()
        let broker = GatewayTokenBroker(now: { clock.now }, ask: asker.ask)
        let joined = AsyncMailbox<Bool>()
        broker.onJoinedFlight = { joined.put(true) }
        let first = Task { try await broker.token(account: Self.account, serverName: nil, need: .signedIn) }
        #expect(await asker.entered.next() == 1)
        let second = Task { try await broker.token(account: Self.account, serverName: nil, need: .signedIn) }
        #expect(await joined.next() == true)
        asker.releaseAsks()
        #expect(try await first.value == "tok")
        #expect(try await second.value == "tok")
        #expect(asker.count == 1)
    }

    @Test func cacheIsPerIssuerAndAudience() async throws {
        let clock = TokenTestNow(Self.start)
        let asker = FakeTokenAsker { account, _ in
            .token(GatewayBearerToken(value: account.audience, expiresAt: Self.start.addingTimeInterval(3600), authTime: Self.start))
        }
        let broker = GatewayTokenBroker(now: { clock.now }, ask: asker.ask)
        let other = AccountRequirements(issuer: Self.account.issuer, audience: "other", recentSignInSeconds: 600)
        let elsewhere = AccountRequirements(issuer: "https://id.other.test", audience: Self.account.audience, recentSignInSeconds: 600)
        #expect(try await broker.token(account: Self.account, serverName: nil, need: .signedIn) == "belfry-test")
        #expect(try await broker.token(account: other, serverName: nil, need: .signedIn) == "other")
        _ = try await broker.token(account: elsewhere, serverName: nil, need: .signedIn)
        _ = try await broker.token(account: Self.account, serverName: nil, need: .signedIn)
        #expect(asker.count == 3)
    }

    @Test func appSignInRequiredThrowsSignInRequired() async {
        let asker = FakeTokenAsker { _, _ in .signInRequired(recent: false) }
        let broker = GatewayTokenBroker(now: { Self.start }, ask: asker.ask)
        await #expect(throws: GatewaySignInError.signInRequired(GatewaySignInNeeded(account: Self.account, serverName: "mini", recent: false, appUnavailable: false))) {
            try await broker.token(account: Self.account, serverName: "mini", need: .signedIn)
        }
        // A refusal isn't cached: the next request asks again.
        _ = try? await broker.token(account: Self.account, serverName: "mini", need: .signedIn)
        #expect(asker.count == 2)
    }

    @Test func noProvidingClientThrowsAppUnavailable() async {
        let broker = GatewayTokenBroker(now: { Self.start })
        await #expect(throws: GatewaySignInError.signInRequired(GatewaySignInNeeded(account: Self.account, serverName: nil, recent: true, appUnavailable: true))) {
            try await broker.token(account: Self.account, serverName: nil, need: .recentSignIn(maxAge: nil))
        }
        let failing = FakeTokenAsker { _, _ in throw CancellationError() }
        let asking = GatewayTokenBroker(now: { Self.start }, ask: failing.ask)
        await #expect(throws: GatewaySignInError.signInRequired(GatewaySignInNeeded(account: Self.account, serverName: nil, recent: false, appUnavailable: true))) {
            try await asking.token(account: Self.account, serverName: nil, need: .signedIn)
        }
    }

    @Test func evictDropsCachedToken() async throws {
        let issued = token()
        let asker = FakeTokenAsker { _, _ in .token(issued) }
        let broker = GatewayTokenBroker(now: { Self.start }, ask: asker.ask)
        _ = try await broker.token(account: Self.account, serverName: nil, need: .signedIn)
        #expect(broker.hasCached(GatewayAccountKey(Self.account)))
        broker.evict(GatewayAccountKey(Self.account))
        #expect(!broker.hasCached(GatewayAccountKey(Self.account)))
        _ = try await broker.token(account: Self.account, serverName: nil, need: .signedIn)
        #expect(asker.count == 2)
    }

    @Test func providerMapsBelfryNeeds() async throws {
        let issued = token()
        let asker = FakeTokenAsker { _, _ in .token(issued) }
        let broker = GatewayTokenBroker(now: { Self.start }, ask: asker.ask)
        let provider = broker.provider(account: Self.account, serverName: nil)
        #expect(try await provider(.recentSignIn(maxAge: 42)) == "tok")
        #expect(asker.needs == [.recentSignIn(maxAge: 42)])
    }
}

/// Tokens never reach a string: not through interpolation, `describing`, `dump`, a mirror, or
/// an error's text.
nonisolated struct GatewayTokenRedactionTests {
    static let secret = "eyJhbGciOiJFUzI1NiJ9.secret-payload.signature"
    static let token = GatewayBearerToken(value: secret, expiresAt: Date(timeIntervalSince1970: 1_900_000_000), authTime: nil)

    @Test func bearerTokenDescriptionIsRedacted() {
        var dumped = ""
        dump(Self.token, to: &dumped)
        let texts = [String(describing: Self.token), "\(Self.token)", String(reflecting: Self.token), dumped,
                     Mirror(reflecting: Self.token).children.map { "\($0.value)" }.joined()]
        for text in texts {
            #expect(!text.contains(Self.secret), "\(text)")
            #expect(!text.contains("secret-payload"))
        }
    }

    @Test func tokenResponseDescriptionHasNoToken() {
        let response = GatewayTokenResponse(id: 7, result: .token(Self.token))
        let message = GatewayMessage.tokenResponse(response)
        var dumped = ""
        dump(message, to: &dumped)
        for text in [String(describing: response), String(reflecting: response), "\(message)", dumped] {
            #expect(!text.contains("secret-payload"), "\(text)")
        }
    }

    @Test func signInErrorMapsWithoutToken() async {
        let account = GatewayTokenBrokerTests.account
        let asker = FakeTokenAsker { _, _ in .signInRequired(recent: true) }
        let broker = GatewayTokenBroker(now: { Date() }, ask: asker.ask)
        do {
            _ = try await broker.token(account: account, serverName: "mini", need: .recentSignIn(maxAge: nil))
            Issue.record("expected a sign-in error")
        } catch {
            let mapped = GatewayCallError(error)
            #expect(mapped == .signInRequired(GatewaySignInNeeded(account: account, serverName: "mini", recent: true, appUnavailable: false)))
            let summary = GatewayRelay.summary(mapped)
            #expect(summary == "sign-in required (recent: true, app unavailable: false)")
            #expect(!summary.contains(account.issuer))
            #expect(!String(describing: error).contains(account.issuer))
        }
    }
}
