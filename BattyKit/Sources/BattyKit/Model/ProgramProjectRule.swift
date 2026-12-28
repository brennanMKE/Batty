// ProgramProjectRule.swift

import Foundation

/// Which saved Projects a program in a remote terminal may list and open. Pure.
enum ProgramProjectRule {
    enum Problem: Equatable {
        /// It doesn't open on that server, so the server may not learn that it exists.
        case elsewhere
        /// A Pane of it would read this Mac.
        case viewsOfThisMac
    }

    /// Whether `project`, which opens at `target`, may be opened by a program on the server with `pin`.
    /// Only the pin counts, since two servers can have one name. `hasRemoteViews`: views of a Project
    /// that opens on a server read that server.
    static func problem(project: Project, target: ProjectOpenTarget?, hasRemoteViews: Bool, pin: String) -> Problem? {
        guard project.opensRemotely, project.remote?.serverKeyHash == pin,
              case .remote(let server, _, _)? = target, server.pin == pin else { return .elsewhere }
        return readsThisMac(project.layout, hasRemoteViews: hasRemoteViews) ? .viewsOfThisMac : nil
    }

    /// No `default`, so that a new kind of Pane has to be decided here.
    static func readsThisMac(_ layout: ProjectLayout, hasRemoteViews: Bool) -> Bool {
        layout.panes.contains { pane in
            switch pane.kind {
            // Every Tab of a Project that opens on a server is a terminal there.
            case .terminal: false
            case .gitStatus, .processStatus, .systemMetrics, .logs: !hasRemoteViews
            case .storage, .lmStudioDashboard, .unavailable: true
            }
        }
    }

    /// How many Panes and Tabs an open makes: each terminal and each view, hidden ones too.
    static func size(of layout: ProjectLayout) -> Int {
        layout.panes.reduce(0) { $0 + ($1.kind == .terminal ? max($1.tabs.count, 1) : 1) }
    }

    /// Whether an open of `now` starts and shows what an open of `then` would have.
    static func isSameDefinition(_ then: Project, _ now: Project) -> Bool {
        then.opensOn == now.opensOn && then.remote == now.remote && then.runStartupCommandsOnOpen == now.runStartupCommandsOnOpen
            && then.startupCommandsHash == now.startupCommandsHash && then.layout.isSameDefinition(as: now.layout)
    }

    /// Why the server's answer ended an open, for its program. Nil when it says nothing of its own. A
    /// fixed text for each: the user's own can name what the server isn't told.
    static func text(of outcome: ProjectRunOutcome, server: String) -> String? {
        switch outcome {
        case .running, .older, .notRunning, .noRuns, .cancelled: nil
        case .watchOnly: "it already runs on \(server), and Batty can't show its terminals"
        case .ending: "it is still ending on \(server); try again in a moment"
        case .mayNotStart: "\(server) doesn't let the user's Mac start terminals; nothing was opened"
        case .limit: "\(server) can't start that many terminals now; nothing was opened"
        case .refused: "\(server) refused to start it; nothing was opened"
        case .startedAndEnded: "it started on \(server) and has ended already"
        case .interrupted, .unclear: "\(server) gave no clear answer; it may still start on \(server)"
        case .failed(.signInRequired): signIn(server: server)
        case .startOver, .helperTooOld, .unknownState, .failed: "Batty couldn't open it on \(server)"
        }
    }

    static func signIn(server: String) -> String { "the user has to sign in to \(server) first; ask them to open it in Batty" }
}
