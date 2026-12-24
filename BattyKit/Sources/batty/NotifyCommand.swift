// NotifyCommand.swift

import ArgumentParser
import BattyChannelCore
import BattyCLICore
import BattyXPCCore
import Foundation

/// `batty notify` — the agent loop's terminal step (#0257's Tier 1 `notify`
/// verb, built by #0284): posts an entry into the Bell Feed so a
/// long-running agent can tell the user "done" or "I need input" without
/// them watching that pane.
///
/// A bare app-level verb, not a noun subcommand, like `open` in #0257's
/// table — it hangs off `BattyCLI.subcommands` directly rather than under a
/// noun, since there is no sub-object (`notify what?`) to disambiguate.
///
/// Goes over XPC request/reply, not the one-way `batty://` scheme, for the
/// same reason `pane split`/`pane close` do: `notify` is the *terminal*
/// step of the agent loop, so "the agent believes the user was told, but
/// nothing happened" is the least recoverable silent failure in the whole
/// chain. `batty://`'s one advantage over XPC — launching a not-yet-running
/// app — is worthless here: posting into the feed of an app that isn't
/// running is meaningless, so `notify` gains nothing from staying one-way.
///
/// Always resolves to a real tab (`--tab` flag → `BATTY_TAB_ID` env → the
/// app's focused tab) rather than accepting a placeholder/synthetic
/// identity: `BellFeedEntry` has no kind field distinguishing a CLI
/// notification from a real bell, and every consumer (`pathLabel(for:)`,
/// `jumpToBellEntry`, tab-close cleanup) assumes a live tab. Attributing to
/// one for real means click-to-jump, cleanup-on-close, and AI summarization
/// all work unmodified.
struct NotifyCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "notify",
        abstract: "Post a notification into the Bell Feed.",
        discussion: """
        Posts an entry into the Bell Feed attributed to the calling/target \
        tab — the same feed Bell events (BEL / OSC 9) land in, including \
        the macOS system notification, per-session mute, and AI \
        summarization pipeline. Requires a resolvable tab: an explicit \
        --tab, BATTY_TAB_ID (injected into every Batty pane at spawn), or \
        the app's currently focused tab. A muted Session, or a tab the \
        user is looking at, gets no row (result: dropped). Closing the tab \
        (pane close, tab close, session close) deletes its Bell Feed rows, \
        so attribute a notification the user must still see to a tab \
        you'll leave open. Prints nothing unless --json.

        In a remote terminal the notification goes to the Mac that controls \
        it, and the command prints whether it was shown there. --tab takes \
        another Tab of that Session on this server. If that Mac's Batty or \
        this server's Belfry can't take it, it goes through the terminal's \
        output instead: without --tab, with sound by each Mac's own setting, \
        and the command prints only that it was sent.
        """
    )

    @Option(name: .long, help: "Notification title.")
    var title: String

    @Option(name: .long, help: "Notification body.")
    var body: String?

    @Flag(name: .long, help: "Request sound, subject to Settings → Notifications → \"Play sound\".")
    var sound = false

    @Option(name: .long, help: "Tab id to attribute the notification to. Falls back to BATTY_TAB_ID, then the focused tab (the Session's most recently focused terminal tab when a status view is focused), when omitted.")
    var tab: String?

    @Flag(name: .long, help: "Emit the Bell Feed row id, whether the row was recorded, collapsed or dropped (muted or focused), and the session, pane and tab ids as JSON.")
    var json = false

    private nonisolated static let emptyTitle = "--title must not be empty"
    nonisolated static let emptyTitleMessage = "batty: \(emptyTitle)"

    nonisolated func run() throws {
        try run(
            environment: ProcessInfo.processInfo.environment,
            remote: { RemoteNotify.live(context: $0, environment: $1) },
            contactApp: { request in
                try runEditVerb(verb: XPCVerb.notify, request: request, replyType: NotifyReply.self, timeout: 3.0, json: json)
            },
            printOutput: { print($0) },
            printError: { fputs($0 + "\n", stderr) }
        )
    }

    /// No defaults, so a test can neither reach the app nor the terminal it
    /// runs in.
    nonisolated func run(
        environment: [String: String],
        remote: (BelfryTerminalContext, [String: String]) -> RemoteNotify,
        contactApp: (NotifyRequest) throws -> Void,
        printOutput: (String) -> Void,
        printError: (String) -> Void
    ) throws {
        guard !title.isEmpty else {
            printError(Self.emptyTitleMessage)
            throw ExitCode.failure
        }
        if case let .remoteTerminal(context) = AgentContextNote.resolve(environment: environment) {
            return try sendThroughTerminal(remote(context, environment), after: nil, printOutput: printOutput, printError: printError)
        }
        let targetTabID = try resolveTargetTabID(flag: tab, environment: environment)
        let bodyOverride = body.flatMap { $0.isEmpty ? nil : $0 }
        try contactApp(NotifyRequest(tabID: targetTabID, title: title, body: bodyOverride, sound: sound))
    }

    /// `refusal` is why the Batty showing the terminal didn't take the request. Call this with one
    /// only when it `allowsTerminalRoute`, or the user may be notified twice.
    nonisolated func sendThroughTerminal(
        _ remote: RemoteNotify,
        after refusal: RemoteChannelClient.Failure?,
        printOutput: (String) -> Void,
        printError: (String) -> Void
    ) throws {
        let why = refusal.map { "\(AgentContextNote.remoteCommandWarningPrefix)\(remote.context.hostLabel): \($0.message)" }
        do {
            if refusal != nil, tab != nil {
                throw RemoteNotify.Failure(message: "batty: notify: --tab can't be used through this terminal's output; leave it out to notify the Tab showing this terminal.")
            }
            var reply = try remote.send(title: title, body: body, tab: tab)
            reply.reason = refusal?.status
            if let why, !json { printError(why) }
            printOutput(json ? try RemoteNotify.jsonText(reply) : RemoteNotify.plainText(reply))
        } catch let failure as RemoteNotify.Failure {
            if let why { printError(why) }
            printError(failure.message)
            throw ExitCode.failure
        }
    }

    /// `--tab` resolution: explicit flag → `BATTY_TAB_ID` env → `nil` (let
    /// the app resolve the focused tab). Same chain shape as `PaneCommand
    /// .swift`'s `resolveTargetPaneID`, one tier further down (tab, not
    /// pane) — a `BellFeedEntry` needs a real tab, not merely a real pane.
    private nonisolated func resolveTargetTabID(flag: String?, environment: [String: String]) throws -> UUID? {
        switch BattyTargetResolver.resolve(flag: flag, environmentKey: .tabID, environment: environment) {
        case let .success(id):
            return id
        case let .failure(.malformedFlag(raw)):
            fputs("batty: invalid --tab id: \(raw)\n", stderr)
            throw ExitCode.failure
        }
    }
}

extension NotifyCommand: ChannelCommand {
    nonisolated var wantsJSON: Bool { json }

    nonisolated func channelRequest() throws -> (verb: ChannelVerb, args: [String: ChannelJSON]) {
        let (title, body, _) = channelTexts
        guard !title.isEmpty else { throw ChannelCommandError(message: Self.emptyTitle) }
        return (.notify, [
            "title": .string(title), "body": body.isEmpty ? nil : .string(body),
            "sound": RemoteChannelEdit.flag(sound), "tab": try RemoteChannelEdit.id(tab, option: "tab"),
        ].compactMapValues { $0 })
    }

    nonisolated func channelText(_ answer: ChannelAnswer) -> [String]? {
        guard let reply = answer.result(as: NotifyReply.self) else { return nil }
        let place = "Batty on \(answer.mac ?? "the Mac showing this terminal")"
        switch (reply.result, reply.dropReason) {
        case (.recorded, _): return ["batty: shown in \(place)"]
        case (.collapsed, _): return ["batty: shown in \(place), added to the same unread notification"]
        case (.dropped, .muted): return ["batty: not shown: this Session's notifications are muted in \(place)"]
        case (.dropped, .focused): return ["batty: not shown: the user is looking at that Tab in \(place)"]
        case (.dropped, nil), (nil, _): return nil
        }
    }

    nonisolated func channelNotes(_ answer: ChannelAnswer) -> [String] {
        channelTexts.isCut ? ["the text was cut: a title can have 200 characters and a body 1,000"] : []
    }

    /// Batty refuses a text over its limit, so it is cut here.
    private nonisolated var channelTexts: (title: String, body: String, isCut: Bool) {
        let (title, body) = (ChannelText.clean(title), ChannelText.clean(body ?? ""))
        let shortTitle = ChannelText.shortened(title, to: ChannelLimits.notifyTitle)
        let shortBody = ChannelText.shortened(body, to: ChannelLimits.notifyBody)
        return (shortTitle, shortBody, shortTitle != title || shortBody != body)
    }
}

extension NotifyCommand: CapabilitiesDescribable {
    nonisolated static var agentNotes: String? { "Closing the Tab deletes this row; notify a Tab you'll keep open if the user must still see it." }

    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload {
        CapabilitiesInputSchemaPayload(
            properties: [
                "title": CapabilitiesPropertyPayload(cliKind: .option, names: ["--title"], type: "string", description: "Notification title.", required: true),
                "body": CapabilitiesPropertyPayload(cliKind: .option, names: ["--body"], type: "string", description: "Notification body.", required: false),
                "sound": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--sound"], type: "boolean", description: "Request sound, subject to Settings → Notifications → \"Play sound\".", required: false, defaultValue: "false"),
                "tab": CapabilitiesPropertyPayload(cliKind: .option, names: ["--tab"], type: "string", description: "Tab id to attribute the notification to. Falls back to BATTY_TAB_ID, then the focused tab (the Session's most recently focused terminal tab when a status view is focused), when omitted.", required: false),
                "json": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--json"], type: "boolean", description: "Emit the Bell Feed row id, whether the row was recorded, collapsed or dropped (muted or focused), and the session, pane and tab ids as JSON.", required: false, defaultValue: "false"),
            ],
            required: ["title"]
        )
    }
}
