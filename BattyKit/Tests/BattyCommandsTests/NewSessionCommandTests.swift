// NewSessionCommandTests.swift

import ArgumentParser
import BattyXPCCore
import Foundation
import Testing
@testable import batty

/// `batty new` over injected steps, and `pollForNewSession`, which finds the
/// new Session of a Batty from before `sessionNew`. No live XPC connection.
struct NewSessionCommandTests {

    private static let samplePath = "/tmp/NewSessionCommandTests"

    private static func emptySnapshot() -> TopologyPayload {
        TopologyPayload(pid: 0, windows: [])
    }

    /// A real (never-connected) endpoint value — `fetchTopology` intercepts
    /// before anything would try to use it, so nothing ever dials out.
    private static func fakeEndpoint() -> NSXPCListenerEndpoint {
        NSXPCListener.anonymous().endpoint
    }

    private static func leafSession(id: UUID, path: String?, paneID: UUID = UUID()) -> TopologySessionPayload {
        let tab = TopologyTabPayload(id: UUID(), title: "Tab", workingDirectory: path, isActive: true)
        let pane = TopologyPanePayload(id: paneID, isHidden: false, isFocused: true, activeTabID: tab.id, tabs: [tab], kind: .terminal)
        return TopologySessionPayload(id: id, name: "Session", path: path, isActive: false, focusedPaneID: paneID, root: .leaf(pane: pane))
    }

    private static func payload(sessions: [TopologySessionPayload]) -> TopologyPayload {
        let window = TopologyWindowPayload(id: UUID(), selectedSessionID: sessions.first?.id, sessions: sessions)
        return TopologyPayload(pid: 1, windows: [window])
    }

    // MARK: - matches.count dispatch (round 4 review, B2)

    @Test func noMatchKeepsPollingUntilTheBoundExpires() {
        let after = Self.payload(sessions: [Self.leafSession(id: UUID(), path: "/tmp/unrelated")])

        let outcome = NewSessionCommand.pollForNewSession(
            path: Self.samplePath,
            snapshot: Self.emptySnapshot(),
            maxAttempts: 3,
            interval: 0,
            fetchTopology: { .success(after) }
        )

        guard case .timedOut(let sawAmbiguousMatch) = outcome else {
            Issue.record("expected .timedOut, got \(outcome)")
            return
        }
        #expect(sawAmbiguousMatch == false)
    }

    /// `matches.count == 1` on the very first attempt: returns `.found`
    /// with that Session's id and focused Pane id.
    @Test func singleMatchReturnsFoundImmediately() {
        let sessionID = UUID()
        let paneID = UUID()
        let after = Self.payload(sessions: [Self.leafSession(id: sessionID, path: Self.samplePath, paneID: paneID)])

        let outcome = NewSessionCommand.pollForNewSession(
            path: Self.samplePath,
            snapshot: Self.emptySnapshot(),
            maxAttempts: 3,
            interval: 0,
            fetchTopology: { .success(after) }
        )

        guard case .found(let match) = outcome else {
            Issue.record("expected .found, got \(outcome)")
            return
        }
        #expect(match.sessionID == sessionID)
        #expect(match.paneID == paneID)
    }

    /// `matches.count > 1` every attempt — two agents opened one
    /// folder — persists to the bound: exits the
    /// loop `.timedOut` with `sawAmbiguousMatch: true`, not `.found` with
    /// either candidate's id.
    @Test func staysAmbiguousUntilTheBoundExpires() {
        let defaultSessionID = UUID()
        let requestedSessionID = UUID()
        let after = Self.payload(sessions: [
            Self.leafSession(id: defaultSessionID, path: Self.samplePath),
            Self.leafSession(id: requestedSessionID, path: Self.samplePath),
        ])

        let outcome = NewSessionCommand.pollForNewSession(
            path: Self.samplePath,
            snapshot: Self.emptySnapshot(),
            maxAttempts: 3,
            interval: 0,
            fetchTopology: { .success(after) }
        )

        guard case .timedOut(let sawAmbiguousMatch) = outcome else {
            Issue.record("expected .timedOut, got \(outcome)")
            return
        }
        #expect(sawAmbiguousMatch == true)
    }

    /// Ambiguity that later resolves: the first attempt sees both the
    /// default Session and the requested Session matching (e.g. both
    /// happened to report their OSC 7 cwd before the first poll), a later
    /// attempt sees only the requested Session still qualifying (the
    /// default Session's path having since changed, or — more realistically
    /// — this models any transient double-match that clears without ever
    /// implying the *default* Session was the answer). `pollForNewSession`
    /// must keep polling through the ambiguous attempt and return `.found`
    /// with the **requested** Session once it resolves, not get stuck
    /// `.timedOut` and not latch onto the wrong id from the ambiguous
    /// attempt.
    @Test func matchesCorrectSessionOnceAmbiguityResolves() {
        let defaultSessionID = UUID()
        let requestedSessionID = UUID()
        let requestedPaneID = UUID()
        let ambiguous = Self.payload(sessions: [
            Self.leafSession(id: defaultSessionID, path: Self.samplePath),
            Self.leafSession(id: requestedSessionID, path: Self.samplePath, paneID: requestedPaneID),
        ])
        let resolved = Self.payload(sessions: [
            Self.leafSession(id: requestedSessionID, path: Self.samplePath, paneID: requestedPaneID),
        ])

        var attempt = 0
        let outcome = NewSessionCommand.pollForNewSession(
            path: Self.samplePath,
            snapshot: Self.emptySnapshot(),
            maxAttempts: 5,
            interval: 0,
            fetchTopology: {
                attempt += 1
                return .success(attempt == 1 ? ambiguous : resolved)
            }
        )

        guard case .found(let match) = outcome else {
            Issue.record("expected .found, got \(outcome)")
            return
        }
        #expect(match.sessionID == requestedSessionID)
        #expect(match.paneID == requestedPaneID)
    }

    // MARK: - Replies that don't come

    /// Runs the poll over `replies`, then over `.success` without a match.
    private static func poll(_ replies: [AppServiceClient.Outcome<TopologyPayload>], calls: inout Int) -> NewSessionCommand.PollOutcome {
        var asked = 0
        defer { calls = asked }
        return NewSessionCommand.pollForNewSession(
            path: samplePath,
            snapshot: emptySnapshot(),
            maxAttempts: 6,
            interval: 0,
            fetchTopology: {
                defer { asked += 1 }
                return replies.indices.contains(asked) ? replies[asked] : .success(emptySnapshot())
            }
        )
    }

    @Test func thePollAsksWithoutWaitingForTitles() {
        #expect(NewSessionCommand.pollListRequest.skipsTitleWait == true)
        #expect(!NewSessionCommand.pollListRequest.includeDimensions)
    }

    @Test func oneLateReplyDoesNotEndThePoll() {
        let id = UUID()
        let found = Self.payload(sessions: [Self.leafSession(id: id, path: Self.samplePath)])
        var calls = 0
        let outcome = Self.poll([.unreachable, .unreachable, .success(Self.emptySnapshot()), .unreachable, .unreachable, .success(found)], calls: &calls)
        guard case .found(let match) = outcome else {
            Issue.record("expected .found, got \(outcome)")
            return
        }
        #expect(match.sessionID == id)
        #expect(calls == 6)
    }

    @Test func threeUnreachableRepliesInARowEndIt() {
        var calls = 0
        let outcome = Self.poll([.unreachable, .unreachable, .unreachable], calls: &calls)
        guard case .failure(let code, _) = outcome else {
            Issue.record("expected .failure, got \(outcome)")
            return
        }
        #expect(code == XPCExitCode.appUnavailable)
        #expect(code == 3)
        #expect(calls == 3)
    }

    @Test func aPollWithoutAnswersSaysThatTheSessionMayBeThere() {
        var calls = 0
        let silent = AppServiceClient.Outcome<TopologyPayload>.noAnswer(verb: XPCVerb.list)
        let outcome = Self.poll([silent, silent, silent], calls: &calls)
        guard case .failure(let code, let message) = outcome else {
            Issue.record("expected .failure, got \(outcome)")
            return
        }
        #expect(code == XPCExitCode.sessionTerminated)
        #expect(message.contains("may have been done"))
    }

    @Test func aTerminatedAppEndsItAtOnce() {
        var calls = 0
        let outcome = Self.poll([.appTerminated], calls: &calls)
        guard case .failure(let code, _) = outcome else {
            Issue.record("expected .failure, got \(outcome)")
            return
        }
        #expect(code == XPCExitCode.sessionTerminated)
        #expect(calls == 1)
    }

    // MARK: - --no-wait

    @Test func noWaitFlagParsesIndependentlyOfJSON() throws {
        let command = try NewSessionCommand.parse(["--no-wait"])
        #expect(command.noWait == true)
        #expect(command.json == false)
    }

    /// #0380 round 3 review (N7): `--json` has no effect with `--no-wait`,
    /// since `run()`'s `noWait` branch returns before `json` is ever
    /// consulted — rejected up front by `validate()` rather than silently
    /// printing nothing. `ParsableArguments.parse(_:)` calls `validate()`
    /// internally, so parsing both flags together is enough to observe this
    /// without calling `run()`.
    @Test func jsonAndNoWaitTogetherFailValidation() {
        #expect(throws: (any Error).self) {
            _ = try NewSessionCommand.parse(["--json", "--no-wait"])
        }
    }

    // MARK: - run

    /// What `run` does, in order.
    final class Trace {
        var events: [String] = []
        var output: [String] = []
        var reports: [String] = []
        var lists: [AppServiceClient.Outcome<TopologyPayload>] = []
    }

    private func steps(_ trace: Trace, connect: Swift.Result<NSXPCListenerEndpoint, AppConnectDance.Failure>, reply: AppServiceClient.Outcome<SessionNewReply> = .unreachable) -> NewSessionCommand.Steps {
        NewSessionCommand.Steps(
            connect: { trace.events.append("connect"); return connect },
            sessionNew: { _, path in trace.events.append("sessionNew \(path)"); return reply },
            list: { _, _, _ in
                trace.events.append("list")
                return trace.lists.count > 1 ? trace.lists.removeFirst() : trace.lists.first ?? .unreachable
            },
            open: { trace.events.append("open \($0.scheme ?? "")") },
            output: { trace.output.append($0) },
            report: { trace.reports.append($0) }
        )
    }

    private func run(_ trace: Trace, _ arguments: [String] = [], connect: Swift.Result<NSXPCListenerEndpoint, AppConnectDance.Failure> = .success(fakeEndpoint()), reply: AppServiceClient.Outcome<SessionNewReply> = .unreachable) throws {
        try NewSessionCommand.parse(["/tmp"] + arguments).run(environment: [:], steps: steps(trace, connect: connect, reply: reply))
    }

    @Test func noWaitOnlySendsTheURLAndPrintsNothing() throws {
        let trace = Trace()
        try run(trace, ["--no-wait"], reply: .success(SessionNewReply(sessionID: UUID(), paneID: UUID())))
        #expect(trace.events == ["open batty"])
        #expect(trace.output.isEmpty)
        #expect(trace.reports.isEmpty)
    }

    /// The connect step starts Batty; nothing is sent before it is there,
    /// and the URL, which would open a second Session, isn't sent at all.
    @Test func aColdLaunchConnectsBeforeItAsks() throws {
        let trace = Trace()
        let reply = SessionNewReply(sessionID: UUID(), paneID: UUID())
        try run(trace, reply: .success(reply))
        #expect(trace.events == ["connect", "sessionNew /tmp"])
        #expect(trace.output == [reply.sessionID.uuidString, reply.paneID.uuidString])
    }

    @Test func theReplyIsPrintedAsIs() throws {
        let trace = Trace()
        let reply = SessionNewReply(sessionID: UUID(), paneID: UUID())
        try run(trace, ["--json"], reply: .success(reply))
        let match = try JSONDecoder().decode(NewSessionMatch.self, from: Data(try #require(trace.output.first).utf8))
        #expect(match == NewSessionMatch(sessionID: reply.sessionID, paneID: reply.paneID))
        #expect(trace.output.count == 1)
    }

    @Test func anOlderAppIsAskedThroughTheURLWithARealBeforeList() throws {
        let trace = Trace()
        let restored = Self.leafSession(id: UUID(), path: "/tmp")
        let new = Self.leafSession(id: UUID(), path: "/tmp")
        trace.lists = [.success(Self.payload(sessions: [restored])), .success(Self.payload(sessions: [restored, new]))]
        try run(trace, reply: .requestFailed("unknown verb: sessionNew"))
        #expect(trace.events == ["connect", "sessionNew /tmp", "list", "open batty", "list"])
        #expect(trace.output.first == new.id.uuidString)
    }

    @Test(arguments: [AppConnectDance.Failure.brokerUnreachable, .appRunningUnregistered, .appBundleUnresolved("moved")])
    func withoutAConnectionTheURLIsStillOpened(_ failure: AppConnectDance.Failure) throws {
        let trace = Trace()
        try run(trace, connect: .failure(failure))
        #expect(trace.events == ["connect", "open batty"])
        #expect(trace.output.isEmpty)
        #expect(trace.reports == ["batty: asked Batty to open a Session, but its id isn't known (no connection to Batty)"])
    }

    @Test func aBattyThatCannotStartIsExitThree() {
        let trace = Trace()
        #expect(throws: ExitCode(XPCExitCode.appUnavailable)) { try run(trace, connect: .failure(.appUnavailable)) }
        #expect(trace.events == ["connect"])
    }

    /// The URL after a request that may have been done would open two.
    @Test func aRequestThatFailedNeverSendsTheURL() {
        for (reply, code): (AppServiceClient.Outcome<SessionNewReply>, Int32) in [
            (.noAnswer(verb: XPCVerb.sessionNew), XPCExitCode.sessionTerminated),
            (.notStarted, XPCExitCode.notStarted),
            (.requestFailed("not a directory: /tmp"), XPCExitCode.requestFailed),
        ] {
            let trace = Trace()
            #expect(throws: ExitCode(code)) { try run(trace, reply: reply) }
            #expect(trace.events == ["connect", "sessionNew /tmp"])
            #expect(trace.output.isEmpty)
        }
    }
}
