// AgentContextNote.swift

import BattyXPCCore
import Foundation

/// The note telling an AI agent it is in a Batty Pane, built from `BATTY_*`
/// alone, and the rule lines it shares with ``ProjectAgentSnippet``.
public nonisolated enum AgentContextNote {
    public static func ruleLines(cliName: String) -> [String] {
        [
            "- Show status in Batty Panes (`\(cliName) pane split --view git-status --unique`) rather than printing it.",
            "- Start dev servers with `\(cliName) server start --port N -- <command>` (or `\(cliName) server share --port N` if one is already running) when `\(cliName) capabilities` lists it. Don't open a browser yourself; pass `--split` only when the user asked for a placement.",
            "- Preview static pages with `\(cliName) server serve <dir> --open`, never `python3 -m http.server`.",
            "- Use `\(cliName) notify` to get the user's attention.",
            "- Run a command that needs the user's input (y/N, sudo, a password, a login) with `\(cliName) pane split --command <cmd>` (not `--wait`): tell the user which Pane and what to answer, then `\(cliName) pane wait --pane <id>`; never answer it for them.",
            "- Close the Panes and Sessions you open when done, by the id `\(cliName) pane split` or `\(cliName) new` printed (`\(cliName) pane close --pane <id>`).",
        ]
    }

    public static func identityLines(context: BattyIdentityContext) -> [String] {
        [
            "You are running in a terminal Pane of Batty, a macOS terminal multiplexer.",
            "Session: \(context.sessionID.uuidString)",
            "Tab: \(context.tabID.uuidString)",
            "Pane: \(context.paneID.uuidString)",
        ]
    }

    public static func header(context: BattyIdentityContext, cliName: String) -> String {
        identityLines(context: context).joined(separator: "\n") + "\n" + """
        Drive Batty with the `\(cliName)` MCP tools when they are available, otherwise the `\(cliName)` CLI (run `\(cliName) capabilities` first). Tools and commands given no Session, Tab or Pane act on this Pane, except close, which needs an id or `--self`.
        """
    }

    public static func text(context: BattyIdentityContext, cliName: String) -> String {
        header(context: context, cliName: cliName) + "\n\n" + ruleLines(cliName: cliName).joined(separator: "\n")
    }

    public enum Resolution: Equatable, Sendable {
        case inBatty(BattyIdentityContext)
        case otherApp(bundleID: String)
        case notInBatty
        case remoteTerminal(BelfryTerminalContext)
        case incomplete(String)

        public var isRemoteTerminal: Bool {
            if case .remoteTerminal = self { return true }
            return false
        }
    }

    /// No default environment, so a test can never read the runner's own.
    public static func resolve(environment: [String: String], own: ServiceNames.Variant = ServiceNames.current) -> Resolution {
        if case let .other(bundleID) = BattyContextEnvironment.ownership(in: environment, own: own) {
            return .otherApp(bundleID: bundleID)
        }
        switch BattyIdentityContext.resolve(from: environment, own: own) {
        case let .success(context):
            return .inBatty(context)
        case let .failure(error):
            if case let .missing(keys) = error, Set(keys) == Set(BattyContextEnvironmentKey.allCases) {
                if let remote = BelfryTerminalContext.detect(in: environment) {
                    return .remoteTerminal(remote)
                }
                return .notInBatty
            }
            return .incomplete(error.description)
        }
    }

    /// The note for a Pane that another Batty app spawned: name the app that
    /// owns it and its CLI, never its ids.
    public static func otherAppLines(bundleID: String, own: ServiceNames.Variant = ServiceNames.current) -> [String] {
        let ownApp = own.appProductName
        let ownCLI = own.cliCommandName
        guard let other = ServiceNames.Variant(bundleIdentifier: bundleID) else {
            return [
                "You are running in a terminal Pane of another Batty app (`\(bundleID)`), not \(ownApp).",
                "`\(ownCLI)` controls \(ownApp) only: its commands and tools act on \(ownApp)'s focused Session, Tab or Pane unless you pass ids, so use them only when the user asks for \(ownApp).",
            ]
        }
        return [
            "You are running in a terminal Pane of \(other.appProductName), not \(ownApp). Drive this Pane with `\(other.cliCommandName)` (its MCP tools or CLI).",
            "`\(ownCLI)` controls \(ownApp) only: its commands and tools act on \(ownApp)'s focused Session, Tab or Pane unless you pass ids, so use them only when the user asks for \(ownApp).",
        ]
    }

    /// The note for a remote terminal Belfry spawned: this CLI drives the
    /// server's app, not the Batty the user is looking at.
    public static func remoteTerminalLines(context: BelfryTerminalContext, cliName: String, own: ServiceNames.Variant = ServiceNames.current) -> [String] {
        let host = context.hostLabel
        let app = own.appProductName
        return [
            "You are running in a remote terminal on \(host) (Belfry terminal \(context.terminalID)), not in a Batty Pane. The user sees it in Batty on another Mac.",
            "`\(cliName)` and its tools control \(app) on \(host), not the user's Batty: nothing they open or show appears where the user is looking. Use them only when the user asks for \(app) on \(host); they don't start it there.",
            "To save this Session as a Project, ask the user to choose Projects > Save Session as Project… in Batty on their Mac, with Remote and Open on set to \(host).",
            "But `\(cliName) notify` reaches the user's Mac.",
            "`belfry context` (`belfry-beta context` for Belfry Beta) says what you can do in this terminal, if that CLI is installed.",
        ]
    }

    /// Shared by the global instructions note and the project snippet; names both CLIs because neither text knows the variant.
    public static let remoteTerminalGuidance = "In a remote terminal (`BELFRY_TERMINAL_ID` set, no `BATTY_PANE_ID`) the user is looking at it in Batty on another Mac: `batty` and `batty-beta` there drive that Mac's own Batty, not the user's, so skip these rules and use them only when the user asks for that Mac's Batty. `belfry context` (`belfry-beta context` for Belfry Beta) says what you can do in that terminal."

    public static let remoteCommandWarningPrefix = "batty: remote terminal on "

    public static func remoteCommandWarning(context: BelfryTerminalContext, own: ServiceNames.Variant = ServiceNames.current) -> String {
        "\(remoteCommandWarningPrefix)\(context.hostLabel): this acts on \(own.appProductName) on \(context.hostLabel), not on the Mac you are looking at"
    }

    public static func remoteNotRunningMessage(context: BelfryTerminalContext, own: ServiceNames.Variant = ServiceNames.current) -> String {
        "batty: \(own.appProductName) isn't running on \(context.hostLabel), and a remote terminal doesn't start it; open it on \(context.hostLabel) if you meant that Mac"
    }

    public enum RemoteRefusedCommand: Sendable {
        case list
        case background
        case projectCreate(fromSession: Bool)
        case projectEdit(fromSession: Bool)
    }

    public static func remoteRefusalMessage(_ command: RemoteRefusedCommand, context: BelfryTerminalContext, own: ServiceNames.Variant = ServiceNames.current) -> String {
        let cli = own.cliCommandName
        let host = context.hostLabel
        switch command {
        case .list:
            return "batty: `\(cli) list` is refused in a remote terminal on \(host): it would list \(own.appProductName)'s Sessions on \(host), not the ones the user is looking at in Batty on another Mac"
        case .background:
            return "batty: `\(cli) background` is refused in a remote terminal on \(host): backgrounds belong to the Batty the user is looking at on another Mac; set them there (Set Session Background…, a Pane's gear in the sidebar, or a Tab's Background…)"
        case let .projectCreate(fromSession):
            let verb = fromSession ? "project create --from-session" : "project create"
            let reason = fromSession
                ? "it would save a Session of \(own.appProductName) on \(host), not the one the user is looking at"
                : "the Project would belong to \(own.appProductName) on \(host), not to the Batty the user is looking at"
            return "batty: `\(cli) \(verb)` is refused in a remote terminal on \(host): \(reason). Ask the user to select this terminal's Session in Batty on their Mac, choose Projects > Save Session as Project… (Save Session as New Project… if it came from a Project), check that Remote and Open on are \(host) and Remote folder is this Session's folder there, and click Save."
        case .projectEdit(fromSession: true):
            return "batty: `\(cli) project edit --from-session` is refused in a remote terminal on \(host): it would replace the layout of a Project on \(host) with a Session of \(own.appProductName) there, not the one the user is looking at. Ask the user to select this terminal's Session in Batty on their Mac, then choose Projects > Update \"Project name\"… and click Save. If that item isn't there, they can choose File > Open Project > Projects…, select the Project, click Copy from current Session and click Save."
        case .projectEdit(fromSession: false):
            return "batty: `\(cli) project edit` is refused in a remote terminal on \(host): it would change a Project of \(own.appProductName) on \(host), not one in the Batty the user is looking at. Ask the user to choose File > Open Project > Projects… in Batty on their Mac, select the Project, make the change and click Save."
        }
    }

    /// No default environment, so a test can never read the runner's own.
    public static func remoteRefusal(_ command: RemoteRefusedCommand, environment: [String: String], own: ServiceNames.Variant = ServiceNames.current) -> String? {
        guard case let .remoteTerminal(context) = resolve(environment: environment, own: own) else { return nil }
        return remoteRefusalMessage(command, context: context, own: own)
    }

    /// `batty ping`'s line; outside a remote terminal it is the historical text.
    public static func pingLine(reachable: Bool, message: String?, environment: [String: String], own: ServiceNames.Variant = ServiceNames.current) -> String {
        guard case let .remoteTerminal(context) = resolve(environment: environment, own: own) else {
            guard reachable else { return "batty: broker unreachable" }
            return message.map { "batty: broker reachable — \($0)" } ?? "batty: broker reachable"
        }
        let head = "batty: \(own.appProductName)'s broker on \(context.hostLabel)"
        guard reachable else { return "\(head) is unreachable (remote terminal)" }
        let line = "\(head) is reachable (remote terminal: not the Batty the user is looking at on another Mac)"
        return message.map { "\(line) — \($0)" } ?? line
    }

    public static func remoteIDMessage(context: BelfryTerminalContext) -> String {
        "batty: this is a remote terminal on \(context.hostLabel) (BELFRY_TERMINAL_ID \(context.terminalID)), not a Batty Pane, so it has no Batty ids"
    }

    public struct Payload: Codable, Equatable, Sendable {
        public var inBatty: Bool
        public var otherApp: String?
        public var otherCLI: String?
        public var sessionID: UUID?
        public var tabID: UUID?
        public var paneID: UUID?
        public var cli: String?
        public var note: String?
        public var remoteTerminal: Bool?
        public var belfryHost: String?
        public var belfryTerminalID: String?
    }

    public struct Output: Equatable, Sendable {
        public var stdout: String?
        public var stderr: String?

        public init(stdout: String?, stderr: String?) {
            self.stdout = stdout
            self.stderr = stderr
        }
    }

    /// The whole `agent context` command as a pure function. Never an error
    /// exit: a session-start hook must not fail the agent's startup.
    public static func render(environment: [String: String], cliName: String, json: Bool, own: ServiceNames.Variant = ServiceNames.current) -> Output {
        let payload: Payload
        var stderr: String?
        switch resolve(environment: environment, own: own) {
        case let .otherApp(bundleID):
            let note = otherAppLines(bundleID: bundleID, own: own).joined(separator: "\n")
            if !json { return Output(stdout: note, stderr: nil) }
            payload = Payload(inBatty: false, otherApp: bundleID, otherCLI: ServiceNames.Variant(bundleIdentifier: bundleID)?.cliCommandName, cli: cliName, note: note)
        case let .inBatty(context):
            if !json { return Output(stdout: text(context: context, cliName: cliName), stderr: nil) }
            payload = Payload(inBatty: true, sessionID: context.sessionID, tabID: context.tabID, paneID: context.paneID, cli: cliName, note: text(context: context, cliName: cliName))
        case let .remoteTerminal(context):
            let note = remoteTerminalLines(context: context, cliName: cliName, own: own).joined(separator: "\n")
            if !json { return Output(stdout: note, stderr: nil) }
            payload = Payload(inBatty: false, cli: cliName, note: note, remoteTerminal: true, belfryHost: context.host, belfryTerminalID: context.terminalID)
        case .notInBatty:
            if !json { return Output(stdout: nil, stderr: nil) }
            payload = Payload(inBatty: false)
        case let .incomplete(description):
            stderr = "batty: no Batty context: \(description)"
            if !json { return Output(stdout: nil, stderr: stderr) }
            payload = Payload(inBatty: false)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = (try? encoder.encode(payload)) ?? Data(#"{"inBatty" : false}"#.utf8)
        return Output(stdout: String(decoding: data, as: UTF8.self), stderr: stderr)
    }
}
