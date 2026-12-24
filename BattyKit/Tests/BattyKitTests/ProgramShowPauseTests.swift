// ProgramShowPauseTests.swift

@testable import BattyChannelCore
@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// What Don't Allow costs a program that asks to show terminals (#1234).
@MainActor
struct ProgramShowPauseTests {
    typealias Fixture = ProgramShowFixture
    private let f = Fixture()

    init() {
        f.serve([Fixture.terminal(), Fixture.terminal("another")])
    }

    @Test func aDeclineCostsAMinute() async throws {
        try await f.ask()
        try f.decline()
        #expect(f.statuses == [.declined])
        let lookups = f.lookups
        await f.clock.advance(by: .seconds(59))
        try f.send(["id": .string("another")])
        #expect(f.statuses == [.declined, .declined])
        // Not even whether there is such a terminal.
        try f.send(["id": .string("nowhere")])
        #expect(f.statuses == [.declined, .declined, .declined])
        #expect(f.lookups == lookups)
        await f.clock.advance(by: .seconds(1))
        try await f.ask(["id": .string("another")])
        #expect(f.question != nil)
    }

    @Test func theSameTerminalWaitsTenMinutes() async throws {
        try await f.ask()
        try f.decline()
        await f.clock.advance(by: .seconds(599))
        try f.send()
        #expect(f.statuses == [.declined, .declined])
        await f.clock.advance(by: .seconds(1))
        try await f.ask()
        #expect(f.question != nil)
    }

    /// Also a Don't Allow after the program was told `waiting`, which has no answer any more.
    @Test func aLateDeclineCostsTheSame() async throws {
        try await f.ask()
        let timer = f.offers.answerTask
        await f.clock.advance(by: RemoteRequestOffers.answerLimit)
        await timer?.value
        try f.decline()
        try f.send(["id": .string("another")])
        #expect(f.statuses == [.waiting, .declined])
    }

    @Test func thePauseSurvivesAReconnect() async throws {
        try await f.ask()
        try f.decline()
        f.tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "asking", connection: .reconnecting(attempt: 1)))
        f.tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "asking", connection: .live(.controller)))
        try f.send(["id": .string("another")])
        #expect(f.statuses == [.declined, .declined])
    }

    /// Only this verb pauses.
    @Test func otherRequestsAreStillAsked() async throws {
        try await f.ask()
        try f.decline()
        let request = try ChannelRequest.validate(try ChannelRequest(verb: "session.rename", args: ["name": .string("Help Desk")]).encoded())
        f.store.receiveProgramRequest(.success(request), from: f.tab.id, policy: .ask, requester: nil) { _ in }
        #expect(f.question?.title == "A program on cameron wants to change this Session")
        try f.decline()
        await f.clock.advance(by: .seconds(60))
        try await f.ask(["id": .string("another")])
        #expect(f.question != nil)
    }
}
