// ListCommand.swift

import ArgumentParser
import BattyXPCCore
import Foundation

/// `batty list` — the Tier 3 topology read verb (#0274): windows, their
/// sessions, and each session's pane/tab tree, over the same hardened XPC
/// channel `batty status` (#0271) uses. Closes #0257's `pane show <id>`
/// discovery gap once that verb exists — hidden panes appear here with
/// `isHidden: true`.
struct ListCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List windows, sessions, panes, and tabs from a running Batty."
    )

    enum Scope: String, ExpressibleByArgument, CaseIterable {
        case sessions
        case panes
        case tabs
    }

    @Argument(help: "Return only sessions, panes or tabs, each with its parent ids (positional on the CLI: `batty list panes`). Omitted: the whole Window/Session/Pane/Tab tree in the JSON reply; the CLI's text summary lists only sessions.")
    var scope: Scope?

    static let sessionHelp = "Only this Session (an id from `list` or `new`)."
    static let selfHelp = "Only the Session this command runs in (BATTY_SESSION_ID)."
    static let bothMessage = "pass --session <id> or --self, not both"

    @Option(name: .long, help: ArgumentHelp(stringLiteral: ListCommand.sessionHelp))
    var session: String?

    @Flag(name: .customLong("self"), help: ArgumentHelp(stringLiteral: ListCommand.selfHelp))
    var `self` = false

    @Flag(name: .long, help: "Emit JSON instead of a plain-text summary.")
    var json = false

    @Flag(name: .long, help: "Include `frame` and `visibleRect` dimensions in pane objects. Not included by default.")
    var includeDimensions = false

    nonisolated func validate() throws {
        if session != nil && self.`self` { throw ValidationError(Self.bothMessage) }
    }

    nonisolated func run() throws {
        try run(environment: ProcessInfo.processInfo.environment)
    }

    nonisolated func run(environment: [String: String], report: (String) -> Void = { fputs($0 + "\n", stderr) }) throws {
        try AppConnectDance.refuseInRemoteTerminal(.list, environment: environment, report: report)
        let sessionID: UUID? = (session == nil && !self.`self`)
            ? nil
            : try resolveCloseTarget(flag: session, isSelf: self.`self`, flagName: "session", environmentKey: .sessionID)
        switch AppConnectDance.resolveEndpoint() {
        case .failure(.brokerUnreachable):
            fputs("batty: broker unreachable\n", stderr)
            throw ExitCode(XPCExitCode.brokerUnreachable)
        case .failure(.appUnavailable):
            fputs("batty: app unavailable\n", stderr)
            throw ExitCode(XPCExitCode.appUnavailable)
        case .failure(.appRunningUnregistered):
            fputs("batty: Batty is running but isn't responding to the broker — try relaunching it\n", stderr)
            throw ExitCode(XPCExitCode.appRunningUnregistered)
        case .failure(.appBundleUnresolved(let message)):
            fputs("batty: \(message)\n", stderr)
            throw ExitCode(XPCExitCode.appBundleUnresolved)
        case .success(let endpoint):
            switch AppServiceClient.list(endpoint: endpoint, includeDimensions: includeDimensions, timeout: 3.0) {
            case .success(let fullPayload):
                var payload = fullPayload
                if let sessionID {
                    guard let filtered = Self.filtered(fullPayload, sessionID: sessionID) else {
                        fputs("batty: no session \(sessionID.uuidString)\n", stderr)
                        throw ExitCode(XPCExitCode.requestFailed)
                    }
                    payload = filtered
                }
                if json {
                    try Self.printJSON(payload, scope: scope)
                } else {
                    for line in Self.plainTextLines(payload, scope: scope ?? .sessions, includeDimensions: includeDimensions) {
                        print(line)
                    }
                }
            case .unreachable:
                fputs("batty: app unavailable\n", stderr)
                throw ExitCode(XPCExitCode.appUnavailable)
            case .requestFailed(let message):
                fputs("batty: request failed — \(message)\n", stderr)
                throw ExitCode(XPCExitCode.requestFailed)
            case .appTerminated:
                fputs("batty: app terminated\n", stderr)
                throw ExitCode(XPCExitCode.sessionTerminated)
            }
        }
    }

    private static func printJSON(_ payload: TopologyPayload, scope: Scope?) throws {
        guard let data = try? jsonData(payload, scope: scope), let text = String(data: data, encoding: .utf8) else {
            fputs("batty: failed to encode topology as JSON\n", stderr)
            throw ExitCode.failure
        }
        print(text)
    }

    /// Only the window holding `sessionID`, with only that Session; nil when no window has it.
    nonisolated static func filtered(_ payload: TopologyPayload, sessionID: UUID) -> TopologyPayload? {
        for window in payload.windows {
            if let session = window.sessions.first(where: { $0.id == sessionID }) {
                let selected = window.selectedSessionID == sessionID ? sessionID : nil
                return TopologyPayload(pid: payload.pid, windows: [
                    TopologyWindowPayload(id: window.id, selectedSessionID: selected, sessions: [session]),
                ])
            }
        }
        return nil
    }

    nonisolated static func jsonData(_ payload: TopologyPayload, scope: Scope?) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let scope else { return try encoder.encode(payload) }
        switch scope {
        case .sessions:
            let entries = payload.windows.flatMap { window in
                window.sessions.map { ListSessionEntry(session: $0, windowID: window.id) }
            }
            return try encoder.encode(ListSessionsReply(sessions: entries))
        case .panes:
            let entries = payload.windows.flatMap { window in
                window.sessions.flatMap { session in
                    session.allPanes.map { ListPaneEntry(pane: $0, sessionID: session.id, windowID: window.id) }
                }
            }
            return try encoder.encode(ListPanesReply(panes: entries))
        case .tabs:
            let entries = payload.windows.flatMap { window in
                window.sessions.flatMap { session in
                    session.allPanes.flatMap { pane in
                        pane.tabs.map { ListTabEntry(tab: $0, paneID: pane.id, sessionID: session.id, windowID: window.id) }
                    }
                }
            }
            return try encoder.encode(ListTabsReply(tabs: entries))
        }
    }

    nonisolated static func plainTextLines(_ payload: TopologyPayload, scope: Scope, includeDimensions: Bool) -> [String] {
        var lines: [String] = []
        for window in payload.windows {
            switch scope {
            case .sessions:
                for session in window.sessions {
                    lines.append(sessionLine(session))
                }
            case .panes:
                for session in window.sessions {
                    for pane in session.allPanes {
                        lines.append(paneLine(pane, session: session, includeDimensions: includeDimensions))
                    }
                }
            case .tabs:
                for session in window.sessions {
                    for pane in session.allPanes {
                        for tab in pane.tabs {
                            lines.append(tabLine(tab, pane: pane, session: session))
                        }
                    }
                }
            }
        }
        return lines
    }

    nonisolated private static func sessionLine(_ session: TopologySessionPayload) -> String {
        let flags = (session.isActive ? " active" : "") + (session.muted == true ? " muted" : "")
        let path = session.path.map { " path=\($0)" } ?? ""
        let paneCount = session.allPanes.count
        let reminder = session.reminder?.dueAt.map { " reminder=\($0)" } ?? ""
        return "session \(session.id) \"\(session.name)\"\(flags) panes=\(paneCount)\(path)\(reminder)\(backgroundText(session))"
    }

    /// Only a Session's own value; a following Session prints nothing.
    nonisolated static func backgroundText(_ session: TopologySessionPayload) -> String {
        guard let background = session.background, background.hasOwnValue else { return "" }
        guard background.ownImagePath != nil else { return " background=none" }
        return " background=\"\(background.ownImageName ?? "")\""
    }

    nonisolated private static func paneLine(_ pane: TopologyPanePayload, session: TopologySessionPayload, includeDimensions: Bool) -> String {
        var flags: [String] = []
        if pane.isHidden { flags.append("hidden") }
        if pane.isFocused { flags.append("focused") }
        var dims = ""
        if includeDimensions {
            if let frame = pane.frame {
                dims += " frame=\(frame.x),\(frame.y),\(frame.width)x\(frame.height)"
            }
            if let visibleRect = pane.visibleRect {
                dims += " visible=\(visibleRect.x),\(visibleRect.y),\(visibleRect.width)x\(visibleRect.height)"
            }
        }
        let flagText = flags.isEmpty ? "" : " " + flags.joined(separator: " ")
        return "pane \(pane.id) session=\(session.id) kind=\(pane.kind?.rawValue ?? "unknown")\(flagText) tabs=\(pane.tabs.count)\(dims)"
    }

    nonisolated private static func tabLine(_ tab: TopologyTabPayload, pane: TopologyPanePayload, session: TopologySessionPayload) -> String {
        let flags = tab.isActive ? " active" : ""
        let cwd = tab.workingDirectory.map { " cwd=\($0)" } ?? ""
        return "tab \(tab.id) pane=\(pane.id) session=\(session.id) \"\(tab.title)\"\(flags)\(cwd)"
    }
}

nonisolated struct ListSessionEntry: Encodable {
    let session: TopologySessionPayload
    let windowID: UUID

    private enum CodingKeys: String, CodingKey {
        case id, name, path, isActive, focusedPaneID, paneCount, windowID, reminder, muted, background
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(session.id, forKey: .id)
        try container.encode(session.name, forKey: .name)
        try container.encodeIfPresent(session.path, forKey: .path)
        try container.encode(session.isActive, forKey: .isActive)
        try container.encode(session.focusedPaneID, forKey: .focusedPaneID)
        try container.encode(session.allPanes.count, forKey: .paneCount)
        try container.encode(windowID, forKey: .windowID)
        try container.encodeIfPresent(session.reminder, forKey: .reminder)
        try container.encodeIfPresent(session.muted, forKey: .muted)
        try container.encodeIfPresent(session.background, forKey: .background)
    }
}

/// Encodes the Pane's own fields through its own `encode(to:)`, so names can't drift from the tree, then adds the parent ids.
nonisolated struct ListPaneEntry: Encodable {
    let pane: TopologyPanePayload
    let sessionID: UUID
    let windowID: UUID

    private enum CodingKeys: String, CodingKey {
        case sessionID, windowID
    }

    func encode(to encoder: Encoder) throws {
        try pane.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(sessionID, forKey: .sessionID)
        try container.encode(windowID, forKey: .windowID)
    }
}

nonisolated struct ListTabEntry: Encodable {
    let tab: TopologyTabPayload
    let paneID: UUID
    let sessionID: UUID
    let windowID: UUID

    private enum CodingKeys: String, CodingKey {
        case paneID, sessionID, windowID
    }

    func encode(to encoder: Encoder) throws {
        try tab.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(paneID, forKey: .paneID)
        try container.encode(sessionID, forKey: .sessionID)
        try container.encode(windowID, forKey: .windowID)
    }
}

nonisolated struct ListSessionsReply: Encodable { let sessions: [ListSessionEntry] }
nonisolated struct ListPanesReply: Encodable { let panes: [ListPaneEntry] }
nonisolated struct ListTabsReply: Encodable { let tabs: [ListTabEntry] }

extension ListCommand: CapabilitiesDescribable {
    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload {
        CapabilitiesInputSchemaPayload(properties: [
            "scope": CapabilitiesPropertyPayload(cliKind: .positional, type: "string", description: "Return only sessions, panes or tabs, each with its parent ids (positional on the CLI: `batty list panes`). Omitted: the whole Window/Session/Pane/Tab tree in the JSON reply; the CLI's text summary lists only sessions.", required: false, enumValues: Scope.allCases.map(\.rawValue)),
            "session": CapabilitiesPropertyPayload(cliKind: .option, names: ["--session"], type: "string", description: Self.sessionHelp, required: false),
            "self": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--self"], type: "boolean", description: Self.selfHelp, required: false, defaultValue: "false"),
            "json": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--json"], type: "boolean", description: "Emit JSON instead of a plain-text summary.", required: false, defaultValue: "false"),
            "include-dimensions": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--include-dimensions"], type: "boolean", description: "Include `frame` and `visibleRect` dimensions in pane objects. Not included by default.", required: false, defaultValue: "false"),
        ], conflicts: [
            .mutuallyExclusive(["session", "self"], description: Self.bothMessage),
        ])
    }
}
