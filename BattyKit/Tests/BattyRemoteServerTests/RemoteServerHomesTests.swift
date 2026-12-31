// RemoteServerHomesTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import Testing

/// Asking a server for its home folder (#1055).
@MainActor
struct RemoteServerHomesTests {
    private static let server = RemoteDataFixtures.server
    private let data = FakeRemoteData()
    private let clock = TestClock()
    private let homes: RemoteServerHomes

    init() {
        homes = RemoteServerHomes(data: data, clock: clock)
        data.onSubscribe = { $0.holdsRequests = true }
    }

    /// Asks, and answers with `result`.
    private func ask(_ result: Result<JSONValue, RemoteTerminalError>) async throws {
        homes.prepare(server: Self.server)
        let subscription = try #require(data.subscriptions.last)
        subscription.send(.opened(DataOpened(service: "files", version: 1)))
        let answer = homes.answerForTesting(pin: Self.server.pin)
        try #require(await subscription.waitForHeldRequests(1))
        subscription.answerHeld(at: 0, with: result)
        await awaitTaskBounded(answer)
    }

    @Test func onlyHomeIsAskedAndNeverWithTouch() async throws {
        try await ask(.success(RemoteServerHomesFixtures.answer(home: "/home/other")))
        #expect(homes.home(pin: Self.server.pin) == "/home/other")
        #expect(data.subscribes.map(\.open) == [RemoteGitStatusSource.filesOpen])
        let subscription = data.subscriptions[0]
        #expect(subscription.requests == [DataRequest(name: "stat", params: .object(["path": .string("~")]))])
        #expect(subscription.cancelCount == 1)
        #expect(clock.pendingCount == 0)
    }

    @Test func twoDragsAskOnce() async throws {
        homes.prepare(server: Self.server)
        try await ask(.success(RemoteServerHomesFixtures.answer(home: "/Users/other")))
        homes.prepare(server: Self.server)
        #expect(data.subscribes.count == 1)
        #expect(data.subscriptions[0].requests.count == 1)
    }

    @Test func aReconnectDoesNotAskTwice() async throws {
        homes.prepare(server: Self.server)
        data.subscriptions[0].send(.opened(DataOpened(service: "files", version: 1)))
        try await ask(.success(RemoteServerHomesFixtures.answer(home: "/Users/other")))
        #expect(data.subscriptions[0].requests.count == 1)
    }

    @Test func aFailureIsAskedAgain() async throws {
        try await ask(.failure(RemoteDataFixtures.error(.timedOut)))
        #expect(homes.home(pin: Self.server.pin) == nil)
        try await ask(.success(RemoteServerHomesFixtures.answer(home: "/Users/other")))
        #expect(homes.home(pin: Self.server.pin) == "/Users/other")
        #expect(data.subscribes.count == 2)
    }

    @Test func aServerThatDoesNotOpenIsLetGo() {
        let error = RemoteDataFixtures.error(.serverBusy)
        for (index, event) in [RemoteDataEvent.interrupted(error, attempt: 1, retrying: true), .notPermitted(error), .needsUser(error), .ended(error)].enumerated() {
            homes.prepare(server: Self.server)
            #expect(data.subscribes.count == index + 1)
            data.subscriptions[index].send(event)
            #expect(data.subscriptions[index].cancelCount == 1)
        }
        data.gateOpen = false
        homes.prepare(server: Self.server)
        #expect(clock.pendingCount == 0)
    }

    @Test func aServerThatSaysNothingIsLetGo() async throws {
        homes.prepare(server: Self.server)
        let subscription = data.subscriptions[0]
        try #require(await clock.waitForSleepers(1))
        let timer = homes.timerForTesting(pin: Self.server.pin)
        await clock.advance(by: RemoteServerHomes.limit)
        await awaitTaskBounded(timer)
        #expect(subscription.cancelCount == 1)
        homes.prepare(server: Self.server)
        #expect(data.subscribes.count == 2)
    }

    @Test func aRelativeAnswerIsIgnored() async throws {
        try await ask(.success(RemoteServerHomesFixtures.answer(home: "Users/other")))
        #expect(homes.home(pin: Self.server.pin) == nil)
        try await ask(.success(.null))
        #expect(homes.home(pin: Self.server.pin) == nil)
        #expect(data.subscribes.count == 2)
    }

    @Test func unpairingForgets() async throws {
        try await ask(.success(RemoteServerHomesFixtures.answer(home: "/Users/other")))
        homes.keep(pins: [Self.server.pin])
        #expect(homes.home(pin: Self.server.pin) == "/Users/other")
        homes.keep(pins: ["another"])
        #expect(homes.home(pin: Self.server.pin) == nil)
    }

    @Test func anAnswerAfterUnpairingIsDropped() async throws {
        homes.prepare(server: Self.server)
        let subscription = data.subscriptions[0]
        subscription.send(.opened(DataOpened(service: "files", version: 1)))
        let answer = homes.answerForTesting(pin: Self.server.pin)
        try #require(await subscription.waitForHeldRequests(1))
        homes.keep(pins: [])
        subscription.answerHeld(at: 0, with: .success(try RemoteServerHomesFixtures.answer(home: "/Users/other")))
        await awaitTaskBounded(answer)
        #expect(homes.home(pin: Self.server.pin) == nil)
    }
}
