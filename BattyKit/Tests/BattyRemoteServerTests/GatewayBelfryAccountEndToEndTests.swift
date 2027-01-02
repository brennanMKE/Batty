// GatewayBelfryAccountEndToEndTests.swift

@testable import BattyGatewayTestSupport
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BattyGatewayCore
import BelfryIdentity
import BelfryProtocol
import BelfryServer
import CryptoKit
import Foundation
import GatewayProtocol
import Testing

/// The gateway against a `BelfryServer` bound to its owner's account, with the app's side of
/// the token channel answering from a test issuer.
nonisolated struct GatewayBelfryAccountEndToEndTests {
    /// A harness whose server is bound to the issuer's owner, and whose app answers token
    /// requests with `answer`.
    private func bound(_ issuer: TestOIDCIssuer, dataHub: DataHub? = nil,
                       answer: @escaping @Sendable (GatewayTokenRequest) -> GatewayTokenResponse.Result) async throws -> EndToEndHarness {
        let harness = try await EndToEndHarness(dataHub: dataHub, account: issuer.binding())
        try await harness.server.bindOwner(token: issuer.token())
        harness.client.answerTokenRequests { answer($0) }
        return harness
    }

    /// What `AccountSignInStore` answers for a sign-in `authAgo` seconds old: the token, unless
    /// the request needs a more recent sign-in. `claimedAuthAgo` lets a test lie about it.
    private static func app(_ issuer: TestOIDCIssuer, authAgo: TimeInterval, claimedAuthAgo: TimeInterval? = nil) -> @Sendable (GatewayTokenRequest) -> GatewayTokenResponse.Result {
        { request in
            let claimed = claimedAuthAgo ?? authAgo
            if case .recentSignIn(let maxAge) = request.need, claimed > TimeInterval(maxAge ?? request.account.recentSignInSeconds) {
                return .signInRequired(recent: true)
            }
            let now = EndToEndHarness.now
            return .token(GatewayBearerToken(value: issuer.token(authAgo: authAgo), expiresAt: now.addingTimeInterval(3600),
                                             authTime: now.addingTimeInterval(-claimed)))
        }
    }

    @Test func boundServerWithoutSignInIsSignInRequired() async throws {
        let issuer = TestOIDCIssuer()
        let harness = try await bound(issuer) { _ in .signInRequired(recent: false) }
        let result = await harness.call(.terminals(harness.target, labels: [:]))
        #expect(result == .failure(.signInRequired(GatewaySignInNeeded(account: TestOIDCIssuer.account, serverName: "cameron", recent: false, appUnavailable: false))))
        // The refusal taught the gateway the account; `info` itself needs no token.
        #expect(try harness.folder.store().servers().first?.details?.account == TestOIDCIssuer.account)
        guard case .success(.info(let info)) = await harness.call(.info(harness.target)) else {
            Issue.record("expected info")
            await harness.shutdown()
            return
        }
        #expect(info.account == TestOIDCIssuer.account)
        if case .failure(let error) = result {
            #expect(RemoteTerminalError(error, operation: .list, serverName: "loopback").remedy == .signIn)
        }
        await harness.shutdown()
    }

    @Test func signedInDeviceAndTerminalsSucceed() async throws {
        let issuer = TestOIDCIssuer()
        let harness = try await bound(issuer, answer: Self.app(issuer, authAgo: 0))
        guard case .success(.device(let device)) = await harness.call(.device(harness.target)) else {
            Issue.record("expected device")
            await harness.shutdown()
            return
        }
        #expect(device.keyHash == harness.gateway.pin.hex)
        #expect(await harness.call(.terminals(harness.target, labels: [:])) == .success(.terminals([])))
        await harness.shutdown()
    }

    @Test func observerStreamOpensWithSignedInToken() async throws {
        let issuer = TestOIDCIssuer()
        // Too old for a controller, fine for an observer.
        let harness = try await bound(issuer, answer: Self.app(issuer, authAgo: 900))
        _ = await harness.call(.info(harness.target))
        harness.provider.add("t1", creator: harness.creator, replay: Data("x".utf8), outputOffset: 1)
        let events = AsyncMailbox<GatewayStreamEvent>()
        let handle = harness.client.openStream(target: harness.target, terminalID: "t1", role: .observer) { events.put($0) }
        #expect(try #require(await harness.provider.attachments.next()).role == .observer)
        #expect(await events.next(where: { if case .frame(.replayEnd) = $0 { true } else { false } }) == .frame(.replayEnd))
        handle.close()
        await harness.shutdown()
    }

    @Test func createWithOldAuthTimeIsRecentSignInRequired() async throws {
        let issuer = TestOIDCIssuer()
        let harness = try await bound(issuer, answer: Self.app(issuer, authAgo: 900))
        _ = await harness.call(.info(harness.target))
        let result = await harness.call(.create(harness.target, CreateTerminalRequest()))
        #expect(result == .failure(.signInRequired(GatewaySignInNeeded(account: TestOIDCIssuer.account, serverName: "cameron", recent: true, appUnavailable: false))))
        #expect(await harness.provider.terminals().isEmpty)
        await harness.shutdown()
    }

    /// Why a Project's Tab finds no terminal and then can't make one (#1233).
    @Test func anOldSignInListsButDoesNotCreate() async throws {
        let issuer = TestOIDCIssuer()
        let harness = try await bound(issuer, answer: Self.app(issuer, authAgo: 900))
        _ = await harness.call(.info(harness.target))
        #expect(await harness.call(.terminals(harness.target, labels: [:])) == .success(.terminals([])))
        guard case .failure(let error) = await harness.call(.create(harness.target, CreateTerminalRequest())) else {
            Issue.record("expected a refusal")
            await harness.shutdown()
            return
        }
        #expect(RemoteCreateFailure.of(error) == .retryable)
        #expect(RemoteStopReason.createFailed(error).remedy(serverName: "gordon") == .signIn)
        #expect(await harness.provider.terminals().isEmpty)
        await harness.shutdown()
    }

    @Test func serverRefusesAnOldSignInEvenWhenTheAppClaimsItIsRecent() async throws {
        let issuer = TestOIDCIssuer()
        let harness = try await bound(issuer, answer: Self.app(issuer, authAgo: 900, claimedAuthAgo: 0))
        _ = await harness.call(.info(harness.target))
        guard case .failure(.belfry(.unauthorized(let challenge))) = await harness.call(.create(harness.target, CreateTerminalRequest())) else {
            Issue.record("expected a step-up refusal")
            await harness.shutdown()
            return
        }
        #expect(challenge.error == "insufficient_user_authentication")
        #expect(await harness.provider.terminals().isEmpty)
        await harness.shutdown()
    }

    @Test func createWithRecentAuthTimeSucceeds() async throws {
        let issuer = TestOIDCIssuer()
        let harness = try await bound(issuer, answer: Self.app(issuer, authAgo: 0))
        _ = await harness.call(.info(harness.target))
        guard case .success(.created(let created, _)) = await harness.call(.create(harness.target, CreateTerminalRequest())) else {
            Issue.record("expected created")
            await harness.shutdown()
            return
        }
        #expect(await harness.call(.terminate(harness.target, id: created.id)) == .success(.done))
        #expect(await harness.call(.forget(harness.target, id: created.id)) == .success(.done))
        await harness.shutdown()
    }

    @Test func controllerStreamWithOldAuthTimeIsRefused() async throws {
        let issuer = TestOIDCIssuer()
        let harness = try await bound(issuer, answer: Self.app(issuer, authAgo: 900))
        _ = await harness.call(.info(harness.target))
        harness.provider.add("t1", creator: harness.creator, replay: Data("x".utf8), outputOffset: 1)
        let events = AsyncMailbox<GatewayStreamEvent>()
        let handle = harness.client.openStream(target: harness.target, terminalID: "t1", role: .controller) { events.put($0) }
        guard case .ended(.failed(let error), _)? = await events.next(where: { if case .ended = $0 { true } else { false } }) else {
            Issue.record("expected the stream to end")
            await harness.shutdown()
            return
        }
        #expect(error == .signInRequired(GatewaySignInNeeded(account: TestOIDCIssuer.account, serverName: "cameron", recent: true, appUnavailable: false)))
        #expect(harness.provider.attachments.buffered.isEmpty)
        handle.close()
        await harness.shutdown()
    }

    @Test func dataLinkOpensWithSignedInToken() async throws {
        let issuer = TestOIDCIssuer()
        let hub = DataHub(services: [CounterDataService()], limits: GatewayDataEndToEndTests.limits, clock: TestDataClock(), epoch: "e1")
        let harness = try await bound(issuer, dataHub: hub, answer: Self.app(issuer, authAgo: 900))
        _ = await harness.call(.info(harness.target))
        let events = AsyncMailbox<GatewayDataEvent>()
        let handle = harness.client.openData(target: harness.target, open: CounterDataService.open(source: "a")) { events.put($0) }
        #expect(await events.next() == .opened(GatewayDataEndToEndTests.opened, epoch: "e1"))
        handle.close()
        await harness.shutdown()
    }

    @Test func dataLinkWithoutSignInEndsSignInRequired() async throws {
        let issuer = TestOIDCIssuer()
        let hub = DataHub(services: [CounterDataService()], limits: GatewayDataEndToEndTests.limits, clock: TestDataClock(), epoch: "e1")
        let harness = try await bound(issuer, dataHub: hub) { _ in .signInRequired(recent: false) }
        _ = await harness.call(.info(harness.target))
        let events = AsyncMailbox<GatewayDataEvent>()
        _ = harness.client.openData(target: harness.target, open: CounterDataService.open(source: "a")) { events.put($0) }
        let needed = GatewaySignInNeeded(account: TestOIDCIssuer.account, serverName: "cameron", recent: false, appUnavailable: false)
        #expect(await events.next(where: { if case .ended = $0 { true } else { false } }) == .ended(.disconnected(.signInRequired(needed))))
        await harness.shutdown()
    }
}
