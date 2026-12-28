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
    private let f = Fixture(asksTheUser: true)

    init() {
        f.serve([Fixture.terminal(), Fixture.terminal("another")])
    }

    @Test func aDeclineCostsAMinute() async throws {
        try await f.ask()
        try f.decline()
        #expect(f.statuses == [.declined])
        let lookups = f.lookups
        await f.lookedUp()
        f.expectNothingOpened()
        await f.clock.advance(by: .seconds(59))
        try f.send(["ids": .array([.string("another")])])
        #expect(f.statuses == [.declined, .declined])
        // Not even whether there is such a terminal.
        try f.send(["ids": .array([.string("nowhere")])])
        #expect(f.statuses == [.declined, .declined, .declined])
        #expect(f.lookups == lookups)
        await f.clock.advance(by: .seconds(1))
        try await f.ask(["ids": .array([.string("another")])])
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

    /// Also a Don't Allow that nobody hears of any more.
    @Test func aLateDeclineCostsTheSame() async throws {
        let request = try f.send()
        await f.lookedUp()
        f.store.cancelProgramRequest(id: request, from: f.tab.id, reason: .timedOut)
        try f.decline()
        try f.send(["ids": .array([.string("another")])])
        #expect(f.statuses == [.declined])
    }

    @Test func thePauseSurvivesAReconnect() async throws {
        try await f.ask()
        try f.decline()
        f.tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "asking", connection: .reconnecting(attempt: 1)))
        f.tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "asking", connection: .live(.controller)))
        try f.send(["ids": .array([.string("another")])])
        #expect(f.statuses == [.declined, .declined])
    }

    /// Only this verb pauses.
    @Test func otherRequestsAreStillAsked() async throws {
        try await f.ask()
        try f.decline()
        f.store.programChangePreparer = ProgramChangeFixture.renaming(f.store)
        let request = try ChannelRequest.validate(try ChannelRequest(verb: "project.create", args: ProgramChangeFixture.asking()).encoded())
        f.store.receiveProgramRequest(.success(request), from: f.tab.id, policy: .allow, requester: nil) { _ in }
        #expect(f.question?.title == "A program on cameron wants to change this Session")
        try f.decline()
        await f.clock.advance(by: .seconds(60))
        try await f.ask(["ids": .array([.string("another")])])
        #expect(f.question != nil)
    }
}
