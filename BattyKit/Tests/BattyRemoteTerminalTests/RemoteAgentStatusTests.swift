// RemoteAgentStatusTests.swift

@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import Testing

/// What an agent's hooks post about it, and when it is believed (#1311).
@MainActor
struct RemoteAgentStatusTests {
    private typealias A = RemoteNamedAgentFixtures
    private static let now = RemoteTerminalListModelFixtures.now

    static func body(_ state: String, _ at: TimeInterval) -> String {
        #"{"state":"\#(state)","at":"\#(now.addingTimeInterval(at).formatted(.iso8601))"}"#
    }

    /// Started an hour ago; the times are relative to `now`.
    private func read(_ body: String, schema: String = "batty.agent/1", lastOutput: TimeInterval? = -5, clock: TimeInterval = 0) -> RemoteAgentStatus? {
        var info = A.agent(lastOutput: lastOutput)
        info.status = TerminalStatus(schema: schema, body: body)
        return RemoteAgentStatus.of(info, now: Self.now.addingTimeInterval(clock))
    }

    @Test func busyAndIdleAreRead() {
        #expect(read(Self.body("busy", -60)) == .busy)
        #expect(read(Self.body("idle", -60)) == .idle(finishedAt: Self.now.addingTimeInterval(-60)))
        #expect(read(#"{"state":"idle"}"#) == .idle(finishedAt: nil))
        // As the hooks write it, right after the prompt was typed.
        #expect(read(Self.body("busy", 0) + "\n") == .busy)
    }

    @Test func withoutOneNothingIsClaimed() {
        #expect(RemoteAgentStatus.of(A.agent(lastOutput: -5), now: Self.now) == nil)
    }

    @Test(arguments: ["batty.agent/2", "batty.agent", "Batty.Agent/1", "batty.agent/1 ", "agora.agent/1"])
    func anotherSchemaIsIgnored(schema: String) {
        #expect(read(Self.body("busy", -60), schema: schema) == nil)
    }

    @Test(arguments: ["", "busy", "{", "[]", "null", #""busy""#, #"{"at":"2027-01-15T08:00:00Z"}"#, #"{"state":null}"#, #"{"state":["idle"]}"#,
                      #"{"state":"idle","at":12}"#, #"{"state":"idle"} x"#, #"{"state":"idle","x":"# + String(repeating: "[", count: 1000), "\u{0}\u{FFFD}\u{1F4A9}", String(repeating: "[", count: 1024)])
    func brokenBodiesAreIgnored(body: String) {
        #expect(read(body) == nil)
    }

    @Test func aLongBodyIsIgnored() {
        func padded(to bytes: Int) -> String {
            let start = #"{"state":"idle","x":""#
            return start + String(repeating: "a", count: bytes - start.utf8.count - 2) + #""}"#
        }
        #expect(read(padded(to: 1024)) == .idle(finishedAt: nil))
        #expect(read(padded(to: 1025)) == nil)
    }

    @Test(arguments: ["Busy", "waiting", "", "idle ", "Busy \u{B7} You control"])
    func anUnknownStateIsNone(state: String) {
        #expect(read(Self.body(state, -60)) == nil)
    }

    @Test func unknownKeysAreIgnored() {
        #expect(read(#"{"state":"idle","task":"You control","n":{"a":[1]}}"#) == .idle(finishedAt: nil))
    }

    @Test(arguments: ["yesterday", "", "2027-01-15", "2027-01-15T07:59:00", "2027-01-15T07:59:00+00:00", "2027-01-15T07:59:00.5Z", "2027-01-15T07:59:00Z now", "1799999940",
                      "0000-00-00T00:00:00Z", "0001-01-01T00:00:00Z", "9999-12-31T23:59:59Z", "999999999999999999-01-01T00:00:00Z", "-99999999-01-01T00:00:00Z",
                      "2027-13-45T99:99:99Z", "\u{662}\u{660}\u{662}\u{667}-01-15T07:59:00Z", "\u{202E}2027-01-15T07:59:00Z", "2027-01-15T07:59:00Z\u{200B}"])
    func anotherFormOfTimeIsIgnored(at: String) {
        #expect(read(#"{"state":"idle","at":"\#(at)"}"#) == nil)
        #expect(read(#"{"state":"idle","at":"2027-01-15T07:59:00Z"}"#) != nil)
    }

    /// Not before its terminal started, nor well after the terminal last printed.
    @Test func aTimeThatCantBeIsIgnored() {
        #expect(read(Self.body("idle", -3600)) != nil)
        #expect(read(Self.body("idle", -3700)) == nil)
        #expect(read(Self.body("idle", 500)) != nil)
        #expect(read(Self.body("idle", 700)) == nil)
        #expect(read(Self.body("busy", 700)) == nil)
    }

    /// It crashed and nothing prints: ten minutes later nobody says busy.
    @Test func busyEndsWithoutOutput() {
        #expect(read(Self.body("busy", -599), lastOutput: -599) == .busy)
        #expect(read(Self.body("busy", -600), lastOutput: -600) == nil)
        #expect(read(Self.body("busy", -5), lastOutput: nil) == nil)
        #expect(read(Self.body("idle", -3000), lastOutput: -3000) != nil)
    }

    /// It crashed and left a shell that goes on printing: an hour after its last word.
    @Test func busyEndsWithoutAWord() {
        var info = A.agent(created: -90_000, lastOutput: -5)
        info.status = TerminalStatus(schema: RemoteAgentStatus.schema, body: Self.body("busy", -3605))
        #expect(RemoteAgentStatus.of(info, now: Self.now) == .busy)
        info.status?.body = Self.body("busy", -3606)
        #expect(RemoteAgentStatus.of(info, now: Self.now) == nil)
    }

    @Test func busyWithoutATimeIsntClaimed() {
        #expect(read(#"{"state":"busy"}"#) == nil)
    }

    /// This Mac's clock is ahead or behind. An agent that crashed at `lastOutput`
    /// is busy for at most twenty minutes of this Mac's time.
    @Test func clocksMayDiffer() {
        for clock: TimeInterval in [-590, -60, 60, 590] {
            #expect(read(Self.body("busy", -5), clock: clock) == .busy)
        }
        for clock: TimeInterval in [-7200, -620, 600, 7200, 2_592_000] {
            #expect(read(Self.body("busy", -5), clock: clock) == nil)
            #expect(read(Self.body("idle", -5), clock: clock) == .idle(finishedAt: Self.now.addingTimeInterval(-5)))
        }
    }

    @Test func anEndedAgentsStatusIsIgnored() {
        for state in [TerminalState.exited(code: 0), .unknown("paused")] {
            var info = A.agent(state: state, lastOutput: -5)
            info.status = TerminalStatus(schema: RemoteAgentStatus.schema, body: Self.body("idle", -60))
            #expect(RemoteAgentStatus.of(info, now: Self.now) == nil)
        }
    }

    /// Needing the user is Belfry's attention alone.
    @Test(arguments: [AttentionLevel.question, .approval, .review, .unknown("urgent")])
    func attentionWins(level: AttentionLevel) {
        var info = A.agent(lastOutput: -5, attention: TerminalAttention(level: level))
        info.status = TerminalStatus(schema: RemoteAgentStatus.schema, body: Self.body("busy", -60))
        #expect(RemoteAgentStatus.of(info, now: Self.now) == nil)
    }
}
