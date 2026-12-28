// CloseGroupDecision.swift

import Foundation

/// Whether closing several Tabs asks, and what each answer does to each Tab.
/// There is at most one question for all of them.
nonisolated struct CloseGroupDecision: Equatable, Sendable {
    enum Row: Equatable, Sendable {
        case local(ForegroundActivity)
        /// The terminal is the user's alone, or that couldn't be asked.
        case alone(ForegroundActivity, server: RemoteServerRef, needsSignIn: Bool)
        /// Somebody else uses it, so it keeps running.
        case disconnects
        /// It shows no running terminal.
        case onlyCloses
        /// Its server has no such terminal any more.
        case gone

        /// What a close would end.
        var activity: ForegroundActivity {
            switch self {
            case .local(let activity), .alone(let activity, _, _): activity
            case .disconnects, .onlyCloses, .gone: .idle
            }
        }
    }

    enum Answer: Equatable, Sendable { case notAsked, endAll, keepRunning }

    enum Effect: Equatable, Sendable {
        /// The Tab closes, and a terminal on this Mac ends with it.
        case closes
        /// The same, and Reconnect Last Remote Terminal doesn't offer it.
        case closesUnrecorded
        case disconnects
        case ends
        /// Ends only when a new look finds it idle; else it disconnects.
        case endsIfStillIdle

        var ends: Bool { self == .ends || self == .endsIfStillIdle }
    }

    let rows: [Row]

    /// The terminals in which a program runs or may run.
    var runningCount: Int { rows.count { $0.activity != .idle } }

    /// A program surely runs in one of them.
    var isCertain: Bool { rows.contains { if case .running = $0.activity { true } else { false } } }

    /// Each server once, in the order of the Tabs.
    var signIns: [RemoteServerRef] {
        rows.reduce(into: []) { found, row in
            guard case .alone(_, let server, true) = row, !found.contains(where: { $0.pin == server.pin }) else { return }
            found.append(server)
        }
    }

    var asks: Bool { runningCount > 0 || !signIns.isEmpty }

    /// Nothing can keep a program on this Mac running once its Tab closes.
    var canKeepRunning: Bool {
        asks && !rows.contains { if case .local(let activity) = $0 { activity != .idle } else { false } }
    }

    var disconnectCount: Int { rows.count { $0 == .disconnects } }

    static func effect(of row: Row, after answer: Answer) -> Effect {
        switch row {
        case .local, .onlyCloses: .closes
        case .disconnects: .disconnects
        case .gone: .closesUnrecorded
        case .alone(let activity, _, let needsSignIn):
            switch answer {
            case .notAsked, .endAll: .ends
            case .keepRunning: activity == .idle && !needsSignIn ? .endsIfStillIdle : .disconnects
            }
        }
    }
}
