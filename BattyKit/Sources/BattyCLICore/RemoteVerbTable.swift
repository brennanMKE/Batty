// RemoteVerbTable.swift

import BattyXPCCore
import Foundation

/// Why a verb is refused in a remote terminal and what to do instead. The
/// texts may hold `{app}`, `{cli}`, `{host}` and `{terminal}`.
public nonisolated struct RemoteRefusal: Equatable, Sendable {
    public struct Text: Equatable, Sendable {
        /// No final period.
        public var because: String
        public var instead: String?

        public init(because: String, instead: String?) {
            self.because = because
            self.instead = instead
        }
    }

    public var text: Text
    /// Used with `--from-session`, which the message then names.
    public var fromSession: Text?

    public init(_ because: String, instead: String?, fromSession: Text? = nil) {
        text = Text(because: because, instead: instead)
        self.fromSession = fromSession
    }
}

/// What a verb does in a remote terminal (``BelfryTerminalContext``).
public nonisolated enum RemoteVerbRule: Equatable, Sendable {
    /// Belongs to the Batty showing the terminal.
    case client(ClientRoute)
    /// Acts on the server's Batty, with a warning.
    case host
    /// Needs no app.
    case local
    case refused(RemoteRefusal)

    public enum ClientRoute: Equatable, Sendable {
        /// That Batty can't do it yet, so the verb is refused.
        case notBuilt(RemoteRefusal)
        /// Sent to that Batty. The refusal is for when there is no channel;
        /// `without` ends the message when Belfry or that Batty is too old for one.
        case channel(RemoteRefusal, without: String)
        /// A Pane or Tab beside the terminal, which shows another terminal of the server. The refusal is
        /// for when there is no channel; without one the verb is then as `host`.
        case pane(RemoteRefusal?)
        /// Sent to that Batty when there is a channel, otherwise through the terminal's output.
        case terminalOutput
        /// The command itself asks whether that Batty answers, and also says so when nothing can be
        /// asked, so it is never refused.
        case hello
    }
}

/// What a verb needs of the Batty showing the terminal.
public nonisolated enum RemoteClientNeed: Equatable, Sendable {
    case nothing
    /// That it takes this verb of the channel, named as typed after `batty`.
    case verb(String)
}

/// The one place that says what each `batty` verb does in a remote terminal,
/// keyed by verb path as in `batty capabilities`. A verb without an entry is refused.
public nonisolated enum RemoteVerbTable {
    public static let rules: [String: RemoteVerbRule] = [
        "notify": .client(.terminalOutput),

        "id": .client(.channel(RemoteRefusal(
            "this terminal ({terminal}) isn't a Batty Pane, so it has no Batty ids",
            instead: "`belfry info` describes it."), without: describesTerminal)),
        "list": .client(.channel(sessionsOnHost, without: describesTerminal)),
        "session info": .client(.channel(sessionsOnHost, without: describesTerminal)),
        "session rename": change(sessionChange("Rename")),
        "session set": change(sessionChange("Set Color…, Set Session Theme… or Set Symbol… (Edit Project… if it came from a saved Project; neither is there once that Project is deleted)")),
        "session mute": change(sessionChange("Mute Notifications")),
        "session unmute": change(sessionChange("Unmute Notifications")),
        "session remind": change(reminders("Ask the user to select this terminal's Session in Batty on their Mac and choose Session > Remind Me… (Edit Reminder… or Cancel Reminder if one is already pending).")),
        "reminder list": change(reminders("Ask the user to choose Window > Show Reminders in Batty on their Mac.")),
        "reminder cancel": change(reminders("Ask the user to choose Window > Show Reminders in Batty on their Mac, right-click the Reminder and choose Cancel Reminder (Done if it is due).")),
        "tab rename": change(RemoteRefusal(
            "it would rename a Tab of {app} on {host}, not the one the user is looking at",
            instead: "Ask the user to right-click this Tab in Batty on their Mac and choose Rename….")),
        "session focus": change(actsOnHost, without: "Ask the user to select it in Batty on their Mac."),
        "pane focus": change(actsOnHost, without: "Ask the user to select it in Batty on their Mac."),
        "tab focus": change(actsOnHost, without: "Ask the user to select it in Batty on their Mac."),
        "pane hide": change(actsOnHost, without: "Ask the user to click the eye beside the Pane in the Sidebar of Batty on their Mac."),
        "pane show": change(actsOnHost, without: "Ask the user to click the eye beside the Pane in the Sidebar of Batty on their Mac."),
        "session close": change(actsOnHost, without: "Ask the user to close it in Batty on their Mac."),
        "bell list": change(bellFeed, without: "Ask the user to look at the Bell Feed in Batty on their Mac."),
        "bell clear": change(bellFeed, without: "Ask the user to mark them read in the Bell Feed of Batty on their Mac."),
        "bell jump": change(bellFeed, without: "Ask the user to click the row in the Bell Feed of Batty on their Mac."),
        "new": .client(.pane(newTerminal("it would open in {app} on {host}, where the user isn't looking"))),
        "tab new": .client(.pane(newTerminal("it would open in {app} on {host}, where the user isn't looking"))),
        "pane split": .client(.pane(newTerminal("it would open in {app} on {host}, where the user isn't looking"))),
        "pane close": .client(.pane(actsOnHost)),
        "tab close": .client(.pane(actsOnHost)),
        "pane wait": .client(.pane(paneRead)),
        "pane state": .client(.pane(paneRead)),
        "pane output": .client(.pane(paneRead)),
        "background list": change(backgrounds("Ask the user to select this terminal in Batty on their Mac and choose Pane > Background Images…, which lists them.")),
        "background apply": change(backgrounds("Ask the user to set it there: right-click this terminal's Session in the Sidebar (View > Toggle Sidebar if it is hidden) and choose Set Session Background…, right-click its Tab and choose Background…, or select it and choose Pane > Background Images… for its Pane.")),
        "project create": change(RemoteRefusal(
            "the Project would belong to {app} on {host}, not to the Batty the user is looking at",
            instead: saveSessionAsProject,
            fromSession: .init(
                because: "it would save a Session of {app} on {host}, not the one the user is looking at",
                instead: saveSessionAsProject)), without: saveSessionAsProject),
        "project edit": change(RemoteRefusal(
            "it would change a Project of {app} on {host}, not one in the Batty the user is looking at",
            instead: "Ask the user to choose File > Open Project > Projects… in Batty on their Mac, select the Project, make the change and click Save.",
            fromSession: .init(
                because: "it would replace the layout of a Project on {host} with a Session of {app} there, not the one the user is looking at",
                instead: "Ask the user to select this terminal's Session in Batty on their Mac, then choose Projects > Update \"Project name\"… and click Save. If that item isn't there, they can choose File > Open Project > Projects…, select the Project, click Copy from current Session and click Save."))),

        "project list": change(savedProjects),
        "project open": change(savedProjects),

        "terminal show": change(RemoteRefusal(
            "this terminal has no way to reach the Batty the user is looking at",
            instead: "Ask the user to choose Window > Show Remote Terminals in Batty on their Mac.")),

        "status": .client(.hello),
        "ping": .client(.hello),
        "server start": .client(.pane(nil)),
        "server share": .host,
        "server serve": .client(.pane(nil)),
        "server list": .client(.pane(nil)),
        "server stop": .client(.pane(nil)),
        "server restart": .host,
        "server unshare": .host,
        "server tailnet": .host,
        "server wait": .client(.pane(nil)),

        "capabilities": .local,
        "mcp": .local,
        "agent install": .local,
        "agent context": .local,

        "remote servers": .refused(pairedServers("`belfry hosts` lists the servers `belfry` on this computer is paired with, and `belfry list` the terminals on this server.")),
        "remote list": .refused(pairedServers("For the terminals on this server, use `belfry list`.")),
        "remote output": .refused(pairedServers("To read a terminal on this server, use `belfry output <id>`.")),
        "remote usage": .refused(pairedServers("For the terminal limits of this server, use `belfry limits`.")),
        "remote open": .refused(pairedServers("To start a terminal on this server, use `belfry create -- <command>`. For one in a Tab: \(askForNewTerminal)")),
        "remote attach": .refused(pairedServers("To read a terminal on this server, use `belfry output <id>`. To open one in a Tab, use `{cli} terminal show <id>`; if that is refused, they can choose Window > Show Remote Terminals in Batty on their Mac.")),
        "remote set": .refused(pairedServers("To change a terminal on this server, use `belfry tag <id> --add <name>` or `belfry describe <id> --set <text>`.")),
        "remote terminate": .refused(pairedServers("To end a terminal on this server, use `belfry close <id>`; without an id it ends this one.")),
    ]

    /// The verbs that do nothing outside a remote terminal, where they are refused.
    public static let onlyInRemoteTerminal: Set<String> = ["terminal show"]

    /// Whether this build has a way to reach the Batty showing the terminal. A terminal can still
    /// lack one (`BelfryTerminalContext.hasChannel`).
    public static let channelIsBuilt = true

    /// What the `pane` verbs need, which isn't always their own name. Those that need nothing read
    /// Belfry on the server. Closing ends what runs there, and an older Batty only keeps the Pane.
    static let paneNeeds: [String: RemoteClientNeed] = [
        "pane split": .verb("terminal show"),
        "tab new": .verb("tab new"),
        "new": .verb("session new"),
        "pane close": .nothing,
        "tab close": .nothing,
        "pane wait": .nothing,
        "pane state": .nothing,
        "pane output": .nothing,
        "server start": .verb("terminal show"),
        "server serve": .verb("terminal show"),
        "server list": .nothing,
        "server wait": .nothing,
        "server stop": .nothing,
    ]

    /// Nil when the verb isn't one for the Batty showing the terminal, or nobody said what it needs.
    /// `notify` has a way without that Batty, and `status` and `ping` say whether it answers.
    public static func clientNeed(of path: String) -> RemoteClientNeed? {
        switch rules[path] {
        case .client(.channel): .verb(path)
        case .client(.pane): paneNeeds[path]
        case .client(.terminalOutput), .client(.hello): .nothing
        case .client(.notBuilt), .host, .local, .refused, nil: nil
        }
    }

    private static let describesTerminal = "`belfry info` describes this terminal."
    private static let sessionsOnHost = RemoteRefusal(
        "it would show {app}'s Sessions on {host}, not the ones the user is looking at in Batty on another Mac",
        instead: "`belfry context` says what you can do in this terminal.")
    private static let saveSessionAsProject = "Ask the user to select this terminal's Session in Batty on their Mac, choose Projects > Save Session as Project… (Save Session as New Project… if it came from a saved Project), check that Folder is this Session's folder, and click Save."
    private static let askForNewTerminal = "Ask the user to select this terminal in Batty on their Mac and choose File > New Remote Terminal (then this server, if it lists several)."
    private static let useNotify = "To get the user's attention, use `{cli} notify --title <text>`."
    private static let actsOnHost = RemoteRefusal(
        "it would act on {app} on {host}, not on what the user is looking at", instead: useNotify)
    private static let paneRead = RemoteRefusal(
        "it would read a Pane of {app} on {host}",
        instead: "For a terminal Belfry runs here, use `belfry wait <id> --exit`, `belfry info <id>` or `belfry output <id>`.")
    private static let savedProjects = RemoteRefusal(
        "it would use {app}'s Projects on {host}, not the user's",
        instead: "Ask the user to choose File > Open Project in Batty on their Mac.")
    private static let bellFeed = RemoteRefusal(
        "it would use {app}'s Bell Feed on {host}, not the user's", instead: useNotify)
    private static let noRule = RemoteRefusal("it has no rule for remote terminals", instead: nil)

    /// Sent once there is a channel. The user can always do it by hand, so the refusal's own way out
    /// is also what to do without one. `without` is printed as it is, so one with a placeholder needs its own.
    private static func change(_ refusal: RemoteRefusal, without: String? = nil) -> RemoteVerbRule {
        .client(.channel(refusal, without: without ?? refusal.text.instead ?? ""))
    }

    private static func sessionChange(_ items: String) -> RemoteRefusal {
        RemoteRefusal(
            "it would change a Session of {app} on {host}, not the one the user is looking at",
            instead: "Ask the user to right-click this terminal's Session in the Sidebar of Batty on their Mac (View > Toggle Sidebar if it is hidden) and choose \(items).")
    }

    private static func reminders(_ instead: String) -> RemoteRefusal {
        RemoteRefusal("Reminders here would belong to {app} on {host}, where nobody would see them", instead: instead)
    }

    private static func backgrounds(_ instead: String) -> RemoteRefusal {
        RemoteRefusal("backgrounds belong to the Batty the user is looking at on another Mac", instead: instead)
    }

    private static func newTerminal(_ because: String) -> RemoteRefusal {
        RemoteRefusal(because, instead: askForNewTerminal)
    }

    /// Not the Belfry verb of the same name: `belfry attach` starts a terminal on another machine.
    private static func pairedServers(_ instead: String) -> RemoteRefusal {
        RemoteRefusal("it would use the servers paired with {app} on {host}, not the user's", instead: instead)
    }

    /// The rule's refusal, also for a channel verb; nil when it has none.
    private static func refusal(for path: String) -> RemoteRefusal? {
        switch rules[path] {
        case .host, .local, .client(.terminalOutput), .client(.hello): nil
        case let .client(.pane(refusal)): refusal
        case let .refused(refusal), let .client(.notBuilt(refusal)), let .client(.channel(refusal, _)): refusal
        case nil: noRule
        }
    }

    /// Whether the verb does something in a remote terminal instead of being refused.
    public static func works(_ path: String, channelIsBuilt: Bool = channelIsBuilt) -> Bool {
        place(for: path, channelIsBuilt: channelIsBuilt) != .refused
    }

    /// What the verb does today, so a `client` verb that isn't built is `refused`.
    public static func place(for path: String, channelIsBuilt: Bool = channelIsBuilt) -> RemoteTerminalPlace {
        switch rules[path] {
        case .client(.pane(nil)): channelIsBuilt ? .client : .host
        case .client(.channel), .client(.pane): channelIsBuilt ? .client : .refused
        case .client(.terminalOutput), .client(.hello): .client
        case .host: .host
        case .local: .local
        case .refused, .client(.notBuilt), nil: .refused
        }
    }

    /// The line to print, or nil when the verb is never refused in a remote
    /// terminal. A channel verb has one, for when there is no channel.
    public static func refusalMessage(path: String, fromSession: Bool = false, context: BelfryTerminalContext, own: ServiceNames.Variant = ServiceNames.current) -> String? {
        guard let refusal = refusal(for: path) else { return nil }
        var text = refusal.text
        var verb = path
        if fromSession, let variant = refusal.fromSession {
            text = variant
            verb += " --from-session"
        }
        // Host and terminal come from the environment, so they go in last.
        func filled(_ template: String) -> String {
            template
                .replacingOccurrences(of: "{app}", with: own.appProductName)
                .replacingOccurrences(of: "{cli}", with: own.cliCommandName)
                .replacingOccurrences(of: "{terminal}", with: context.terminalID)
                .replacingOccurrences(of: "{host}", with: context.hostLabel)
        }
        let sentence = "batty: `{cli} \(verb)` is refused in a remote terminal on {host}: \(text.because)."
        return filled(text.instead.map { "\(sentence) \($0)" } ?? sentence)
    }
}
