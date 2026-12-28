// PendingCloseRequest.swift

import Foundation

/// What Close Other Tabs, Close on a Session or Detach Project closes: the Tabs
/// that were there when the user chose it.
struct CloseList: Equatable {
    var kind: PendingCloseRequest.Kind
    var tabIDs: [UUID]
}

/// Captured at the moment the user requests a close that needs
/// confirmation. The view layer presents the dialog; the store
/// commits the close when the user confirms.
public struct PendingCloseRequest: Identifiable, Equatable {
    public let id = UUID()
    public let kind: Kind
    public let message: String
    /// The Tab's or the Session's title.
    let subject: String?
    /// For `.remoteTab`.
    let remote: Remote?
    /// For `.otherTabs`, `.session` and `.detach`.
    let group: Group?

    init(kind: Kind, message: String, subject: String? = nil, remote: Remote? = nil, group: Group? = nil) {
        self.kind = kind
        self.message = message
        self.subject = subject
        self.remote = remote
        self.group = group
    }

    /// The Tabs that the user chose to close. One that comes later is never closed.
    struct Group: Equatable {
        var tabIDs: [UUID]
        /// Those whose terminal an answer may end, or that is gone. The others on
        /// servers disconnect.
        var ending: [UUID: Ending] = [:]
        var signIns: [RemoteServerRef] = []
        /// The question said that a program runs or may run.
        var namesActivity = true
        var canKeepRunning = false

        struct Ending: Equatable {
            var terminalID: String
            var bridge: ObjectIdentifier
            var row: CloseGroupDecision.Row
        }
    }

    /// What the question about a remote terminal was asked about. An answer
    /// for anything else ends nothing.
    struct Remote: Equatable {
        var terminalID: String
        var bridge: ObjectIdentifier
        var needsSignIn: Bool
        /// The question said that a program runs or may run.
        var namesActivity: Bool
    }

    public enum Kind: Equatable {
        /// Close a single tab.
        case singleTab(tabID: UUID)
        /// End the terminal of a remote Tab that is the user's alone, or keep it.
        case remoteTab(tabID: UUID)
        /// Close every tab in `paneID` except `keepingTabID`.
        case otherTabs(paneID: UUID, keepingTabID: UUID)
        /// Close every Tab across every Pane in `sessionID` and remove the
        /// Session itself (#0396) — the Sidebar's "Close" control routed
        /// through the same confirmation gate `singleTab`/`otherTabs` use.
        case session(sessionID: UUID)
        /// The same for a Session of a running Project, which goes on running
        /// on its server.
        case detach(sessionID: UUID)

        var sessionID: UUID? {
            switch self {
            case .session(let id), .detach(let id): id
            case .singleTab, .remoteTab, .otherTabs: nil
            }
        }
    }

    public var title: String {
        switch kind {
        case .singleTab, .remoteTab:
            guard let subject else { return String(localized: "Close Tab?") }
            return String(localized: "Close “\(subject)”?", comment: "Question before a Tab closes; the Tab's title")
        case .otherTabs:
            guard let count = group?.tabIDs.count else { return String(localized: "Close Other Tabs?") }
            return count == 1 ? String(localized: "Close 1 Tab?") : String(localized: "Close \(count) Tabs?")
        case .session:
            guard let subject else { return String(localized: "Close Session?") }
            return String(localized: "Close “\(subject)”?", comment: "Question before a Tab closes; the Tab's title")
        case .detach: return String(localized: "Detach Project?")
        }
    }

    var confirmTitle: String {
        switch kind {
        case .singleTab: String(localized: "End Terminal")
        case .remoteTab: remote?.needsSignIn == true ? String(localized: "Sign In and End\u{2026}") : String(localized: "End Terminal")
        case .otherTabs, .session:
            group?.signIns.isEmpty == false ? String(localized: "Sign In and End All\u{2026}") : String(localized: "End All")
        case .detach: String(localized: "Detach", comment: "Button that closes the Session of a running Project")
        }
    }

    /// Asks about one Tab on this Mac. Nil when nothing runs in it.
    static func closing(tabID: UUID, title: String, activity: ForegroundActivity) -> PendingCloseRequest? {
        let message: String
        switch activity {
        case .idle: return nil
        case .running(let program?): message = String(localized: "“\(program)” is still running. Closing the Tab ends it.")
        case .running(nil): message = String(localized: "A process is still running. Closing the Tab ends it.")
        case .unknown: message = String(localized: "Batty couldn't tell whether something is running. Closing the Tab ends it.")
        }
        return PendingCloseRequest(kind: .singleTab(tabID: tabID), message: message, subject: title)
    }

    /// Whether **Keep Running** is offered: it closes, and ends nothing that runs.
    var canKeepRunning: Bool { if case .remoteTab = kind { true } else { group?.canKeepRunning == true } }

    /// Asks about several Tabs. `more`: sentences on what else happens.
    static func closingSeveral(_ kind: Kind, title: String?, tabIDs: [UUID], decision: CloseGroupDecision,
                               ending: [UUID: Group.Ending] = [:], more: [String]) -> PendingCloseRequest {
        let count = decision.runningCount
        let running: String? = switch (count, decision.isCertain) {
        case (0, _): nil
        case (1, true): String(localized: "1 terminal is still running a program.")
        case (1, false): String(localized: "1 terminal may still be running a program.")
        case (_, true): String(localized: "\(count) terminals are still running programs.")
        case (_, false): String(localized: "\(count) terminals may still be running programs.")
        }
        // Not beside Keep Running, which closes the Tabs too.
        let ends: String? = decision.canKeepRunning || count == 0 ? nil
            : count == 1 ? String(localized: "Closing ends it.") : String(localized: "Closing ends them.")
        let servers = decision.signIns.map(\.name)
        let signIn = servers.isEmpty ? nil : String(localized: "Ending needs a sign-in to \(servers.formatted(.list(type: .and))).")
        return PendingCloseRequest(
            kind: kind, message: ([running, ends, signIn].compactMap(\.self) + more).joined(separator: " "), subject: title,
            group: Group(tabIDs: tabIDs, ending: ending, signIns: decision.signIns, namesActivity: count > 0, canKeepRunning: decision.canKeepRunning))
    }

    /// Asks about one remote Tab. Nil when nothing runs in it and no sign-in is needed.
    static func closingRemote(tabID: UUID, title: String, server: String, activity: ForegroundActivity, needsSignIn: Bool,
                              terminalID: String, bridge: ObjectIdentifier) -> PendingCloseRequest? {
        let running: String? = switch activity {
        case .idle: nil
        case .running(let program?): String(localized: "“\(program)” is still running on \(server).")
        case .running(nil): String(localized: "A process is still running on \(server).")
        case .unknown: String(localized: "Batty couldn't check what is running on \(server).")
        }
        let signIn = needsSignIn ? String(localized: "Ending it needs a sign-in to \(server).") : nil
        let sentences = [running, signIn].compactMap(\.self)
        guard !sentences.isEmpty else { return nil }
        return PendingCloseRequest(
            kind: .remoteTab(tabID: tabID), message: sentences.joined(separator: " "), subject: title,
            remote: Remote(terminalID: terminalID, bridge: bridge, needsSignIn: needsSignIn, namesActivity: running != nil))
    }
}
