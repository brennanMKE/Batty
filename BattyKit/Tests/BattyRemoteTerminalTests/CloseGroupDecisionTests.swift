// CloseGroupDecisionTests.swift

@testable import BattyKit
import Foundation
import Testing

/// The one question about several Tabs (#1331), as a table.
struct CloseGroupDecisionTests {
    private typealias Row = CloseGroupDecision.Row
    private static let gordon = RemoteServerRef(pin: "aa11", name: "gordon")
    private static let joe = RemoteServerRef(pin: "bb22", name: "joe")
    private static let vim = ForegroundActivity.running(program: "vim")
    private static let activities: [ForegroundActivity] = [.idle, vim, .unknown]
    private static let kinds: [Row] = activities.map(Row.local)
        + activities.map { .alone($0, server: gordon, needsSignIn: false) } + activities.map { .alone($0, server: joe, needsSignIn: true) }
        + [.disconnects, .onlyCloses, .gone]

    /// Every mix of up to three Tabs.
    private static var mixes: [[Row]] {
        kinds.map { [$0] } + kinds.flatMap { a in kinds.map { [a, $0] } } + kinds.flatMap { a in kinds.flatMap { b in kinds.map { [a, b, $0] } } }
    }

    @MainActor private static func question(_ rows: [Row], session: String? = nil, more: [String] = []) -> PendingCloseRequest {
        let kind: PendingCloseRequest.Kind = session == nil ? .otherTabs(paneID: UUID(), keepingTabID: UUID()) : .session(sessionID: UUID())
        return .closingSeveral(kind, title: session, tabIDs: rows.map { _ in UUID() }, decision: CloseGroupDecision(rows: rows), more: more)
    }

    @Test func everyMixAsksAtMostOnce() {
        for rows in Self.mixes {
            let decision = CloseGroupDecision(rows: rows)
            let running = rows.filter { $0.activity != .idle }
            let needsSignIn = rows.contains { if case .alone(_, _, true) = $0 { true } else { false } }
            #expect(decision.runningCount == running.count, "\(rows)")
            #expect(decision.asks == (!running.isEmpty || needsSignIn), "\(rows)")
            guard !decision.asks else { continue }
            for row in rows { #expect(row.activity == .idle, "what ends without a question is idle: \(rows)") }
        }
    }

    @Test func keepRunningNeedsEveryRunningOneRemote() {
        for rows in Self.mixes {
            let localRuns = rows.contains { if case .local(let activity) = $0 { activity != .idle } else { false } }
            let decision = CloseGroupDecision(rows: rows)
            #expect(decision.canKeepRunning == (decision.asks && !localRuns), "\(rows)")
        }
    }

    @Test func keepRunningNeverEndsWhatRuns() {
        for row in Self.kinds {
            let effect = CloseGroupDecision.effect(of: row, after: .keepRunning)
            #expect(effect != .ends)
            guard case .alone(let activity, _, let needsSignIn) = row else { #expect(!effect.ends); continue }
            #expect(effect == (activity == .idle && !needsSignIn ? .endsIfStillIdle : .disconnects), "\(row)")
        }
        for answer in [CloseGroupDecision.Answer.notAsked, .endAll, .keepRunning] {
            #expect(CloseGroupDecision.effect(of: .disconnects, after: answer) == .disconnects)
            #expect(CloseGroupDecision.effect(of: .gone, after: answer) == .closesUnrecorded)
            #expect(CloseGroupDecision.effect(of: .local(.idle), after: answer) == .closes)
        }
    }

    @Test func cantTellCountsAsRunning() {
        let decision = CloseGroupDecision(rows: [.local(.unknown), .alone(.unknown, server: Self.gordon, needsSignIn: false)])
        #expect(decision.asks && decision.runningCount == 2 && !decision.isCertain)
        #expect(CloseGroupDecision(rows: [.local(.unknown), .local(Self.vim)]).isCertain)
    }

    @Test func whatDisconnectsIsNeverCounted() {
        let decision = CloseGroupDecision(rows: [.disconnects, .disconnects, .onlyCloses, .gone, .local(.idle)])
        #expect(!decision.asks && decision.runningCount == 0 && decision.disconnectCount == 2)
    }

    @Test func aNeededSignInAsksAlsoWhenIdle() {
        let decision = CloseGroupDecision(rows: [
            .alone(.idle, server: Self.gordon, needsSignIn: true), .alone(.idle, server: Self.gordon, needsSignIn: true), .alone(.idle, server: Self.joe, needsSignIn: false),
        ])
        #expect(decision.asks && decision.canKeepRunning && decision.signIns == [Self.gordon])
    }

    @MainActor @Test func theTextsOfEachMix() {
        let make = Row.alone(.running(program: "make"), server: Self.gordon, needsSignIn: false)
        let one = Self.question([.local(Self.vim)])
        #expect(one.title == "Close 1 Tab?" && one.message == "1 terminal is still running a program. Closing ends it.")
        #expect(one.confirmTitle == "End All" && !one.canKeepRunning)
        let mixed = Self.question([.local(Self.vim), make, .disconnects], more: ["The remote terminal keeps running."])
        #expect(mixed.title == "Close 3 Tabs?")
        #expect(mixed.message == "2 terminals are still running programs. Closing ends them. The remote terminal keeps running.")
        let remote = Self.question([make, .local(.idle)], session: "batty")
        #expect(remote.title == "Close “batty”?" && remote.message == "1 terminal is still running a program." && remote.canKeepRunning)
        #expect(Self.question([.local(.unknown)]).message == "1 terminal may still be running a program. Closing ends it.")
        #expect(Self.question([.local(.unknown), .local(.unknown)]).message == "2 terminals may still be running programs. Closing ends them.")
        let signIn = Self.question([.alone(.idle, server: Self.gordon, needsSignIn: true), .alone(.idle, server: Self.joe, needsSignIn: true)])
        #expect(signIn.message == "Ending needs a sign-in to gordon and joe." && signIn.confirmTitle == "Sign In and End All…" && signIn.canKeepRunning)
    }
}
