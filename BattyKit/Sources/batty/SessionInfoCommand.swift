// SessionInfoCommand.swift

import ArgumentParser
import BattyCLICore
import BattyXPCCore
import Foundation

/// `batty session` — `info` (#0274), `focus` (#0381), `close` (#0382),
/// `remind` (#0567), and `rename` and `set` (#0703).
struct SessionNounCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "session",
        abstract: "Inspect or control a Batty session.",
        subcommands: [SessionInfoCommand.self, SessionFocusCommand.self, SessionCloseCommand.self, SessionRemindCommand.self, SessionRenameCommand.self, SessionSetCommand.self, SessionMuteCommand.self, SessionUnmuteCommand.self]
    )
}

/// Shared `--session` resolution for the `--session`-flag subcommands
/// (`info`, `remind`; `close` uses `resolveCloseTarget`, #0734): explicit flag → `BATTY_SESSION_ID` env → `nil` (let
/// the app resolve the focused session). Mirrors `PaneCommand.swift`'s
/// `resolveTargetPaneID(flag:)` — review round 1 (#0382) found this exact
/// chain duplicated verbatim across `SessionInfoCommand`/`SessionCloseCommand`
/// and hoisted it here. `SessionFocusCommand` below keeps its own resolver:
/// its target is a positional `<id>` argument, not a `--session` flag, so
/// its error text ("invalid session id," no `--session` prefix) is
/// legitimately different, the same way `PaneFocusCommand` keeps its own
/// positional-argument resolver distinct from this file's flag-based one.
/// `nonisolated` — called from each subcommand's `nonisolated func run()`.
nonisolated func resolveTargetSessionID(flag: String?) throws -> UUID? {
    switch BattyTargetResolver.resolve(flag: flag, environmentKey: .sessionID) {
    case let .success(id):
        return id
    case let .failure(.malformedFlag(raw)):
        fputs("batty: invalid --session id: \(raw)\n", stderr)
        throw ExitCode.failure
    }
}

/// `batty session info` — the calling/target session's topology slice
/// (#0274), the single-session shape `batty list` nests.
///
/// **Target resolution retrofit (#0281):** `resolveSessionID()` below now
/// runs the shared `BattyTargetResolver` chain — `--session` flag →
/// `BATTY_SESSION_ID` env var → `nil` (the app's focused-session
/// resolution) — completing the seam #0274 deliberately left here (see that
/// issue's Resolution notes). `AppStateStore.sessionInfoPayload(sessionID:)`
/// already accepts `nil` as "no explicit target," so nothing app-side
/// changed.
struct SessionInfoCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "info",
        abstract: "Report the calling/target session's topology slice."
    )

    @Option(name: .long, help: "Session id to inspect. Falls back to BATTY_SESSION_ID, then the focused session, when omitted.")
    var session: String?


    @Flag(name: .long, help: "Emit JSON instead of a plain-text summary.")
    var json = false

    @Flag(name: .long, help: "Include `frame` and `visibleRect` dimensions in pane objects. Not included by default.")
    var includeDimensions = false

    nonisolated func run() throws {
        let sessionID = try resolveTargetSessionID(flag: session)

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
            switch AppServiceClient.sessionInfo(endpoint: endpoint, sessionID: sessionID, includeDimensions: includeDimensions, timeout: 3.0) {
            case .success(let payload):
                if json {
                    try Self.printJSON(payload)
                } else {
                    Self.printPlainText(payload, includeDimensions: includeDimensions)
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

    private static func printJSON(_ payload: TopologySessionPayload) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(payload), let text = String(data: data, encoding: .utf8) else {
            fputs("batty: failed to encode session as JSON\n", stderr)
            throw ExitCode.failure
        }
        print(text)
    }

    




    private static func printPlainText(_ payload: TopologySessionPayload, includeDimensions: Bool) {
        let flags = (payload.isActive ? " active" : "") + (payload.muted == true ? " muted" : "")
        let path = payload.path.map { " path=\($0)" } ?? ""
        let reminder = payload.reminder?.dueAt.map { " reminder=\($0)" } ?? ""
        print("session \(payload.id) \"\(payload.name)\"\(flags)\(path)\(reminder)")
        for pane in payload.allPanes {
            var paneFlags: [String] = []
            if pane.isHidden { paneFlags.append("hidden") }
            if pane.isFocused { paneFlags.append("focused") }
            var dims = ""
            if includeDimensions {
                if let frame = pane.frame {
                    dims += " frame=\(frame.x),\(frame.y),\(frame.width)x\(frame.height)"
                }
                if let visibleRect = pane.visibleRect {
                    dims += " visible=\(visibleRect.x),\(visibleRect.y),\(visibleRect.width)x\(visibleRect.height)"
                }
            }
            let paneFlagText = paneFlags.isEmpty ? "" : " " + paneFlags.joined(separator: " ")
            print("  pane \(pane.id) kind=\(pane.kind?.rawValue ?? "unknown")\(paneFlagText)\(dims)")
            for tab in pane.tabs {
                let tabFlags = tab.isActive ? " active" : ""
                let cwd = tab.workingDirectory.map { " cwd=\($0)" } ?? ""
                print("    tab \(tab.id) \"\(tab.title)\"\(tabFlags)\(cwd)")
            }
        }
    }



}

extension SessionInfoCommand: CapabilitiesDescribable {
    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload {
        CapabilitiesInputSchemaPayload(properties: [
            "session": CapabilitiesPropertyPayload(cliKind: .option, names: ["--session"], type: "string", description: "Session id to inspect. Falls back to BATTY_SESSION_ID, then the focused session, when omitted.", required: false),
            "json": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--json"], type: "boolean", description: "Emit JSON instead of a plain-text summary.", required: false, defaultValue: "false"),
            "include-dimensions": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--include-dimensions"], type: "boolean", description: "Include `frame` and `visibleRect` dimensions in pane objects. Not included by default.", required: false, defaultValue: "false"),
        ])
    }
}

/// `batty session focus` — #0381: one of the three "show the human what I
/// did" verbs, over XPC request/reply following #0282's mutation-verb
/// pattern so a stale/unknown id is visible to the caller (exit `4`)
/// instead of silently swallowed.
///
/// **Activating**, unlike every other mutation verb: #0257's 2026-07-27
/// terminology amendment names the `focus` verbs as the CLI's one
/// sanctioned exception to "a mutation aimed at a background session must
/// not switch the active session." Focusing a session that isn't the
/// window's selected session selects it, and brings the containing window
/// forward (the same bring-forward chain a Bell Feed click-to-jump uses).
struct SessionFocusCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "focus",
        abstract: "Select a session and activate its window.",
        discussion: """
        Selects the target session (making it the window's active session) \
        and brings its window forward. This is one of the CLI's sanctioned \
        focus-stealing exceptions (#0257): every other mutation verb aimed \
        at a background session leaves the active session untouched, but \
        focus verbs exist specifically to bring what an agent did to the \
        human's attention. Only id-based targeting is implemented; \
        name-based targeting (`<name>`) is not.
        """
    )

    @Argument(help: "Session id to focus. Falls back to BATTY_SESSION_ID, then the focused session, when omitted.")
    var id: String?

    nonisolated func run() throws {
        let targetSessionID = try resolveTargetSessionID(flag: id)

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
            switch AppServiceClient.sessionFocus(endpoint: endpoint, sessionID: targetSessionID, timeout: 3.0) {
            case .success:
                break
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

    /// `<id>` argument → `BATTY_SESSION_ID` env → `nil` (let the app
    /// resolve the focused session). Same chain shape as `SessionInfoCommand
    /// .resolveSessionID()`, driven by a positional argument rather than a
    /// `--session` flag — a focus verb's whole purpose is naming a target,
    /// so it reads as `batty session focus <id>`, not `batty session focus
    /// --session <id>`.
    private nonisolated func resolveTargetSessionID(flag: String?) throws -> UUID? {
        switch BattyTargetResolver.resolve(flag: flag, environmentKey: .sessionID) {
        case let .success(id):
            return id
        case let .failure(.malformedFlag(raw)):
            fputs("batty: invalid session id: \(raw)\n", stderr)
            throw ExitCode.failure
        }
    }
}

extension SessionFocusCommand: CapabilitiesDescribable {
    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload {
        CapabilitiesInputSchemaPayload(properties: [
            "id": CapabilitiesPropertyPayload(cliKind: .positional, type: "string", description: "Session id to focus. Falls back to BATTY_SESSION_ID, then the focused session, when omitted.", required: false),
        ])
    }
}

/// `batty session close` — #0382: reverses what `batty new`/`session new`
/// (eventually) built, over XPC request/reply following #0282's
/// mutation-verb pattern so a stale/unknown `--session` id or a refusal is
/// visible to the caller (exit `4`) instead of a silent no-op.
///
/// **Three distinct refusal causes**, mirroring `pane close` (#0283) one
/// tier up: an unknown/stale `--session` id (or none resolvable at all); a
/// session holding a Tab that libghostty reports as still needing close
/// confirmation, refused outright since XPC has no UI to confirm in (no
/// `--force` flag exists to bypass this, #0283's pinned shape applied here
/// unchanged); and closing what would be the app's very last session,
/// refused so an unattended agent cannot chain a single command into
/// quitting Batty with no confirmation dialog.
///
/// **Not activating**, unlike the `focus` verbs (#0381): closing a
/// background Session must not steal focus or switch the selected Session
/// (#0257) — there is nothing left to select if the closed Session was the
/// selection's target other than whatever `removeSession`'s existing
/// "only reassign if the removed session was selected" rule already picks.
struct SessionCloseCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "close",
        abstract: "Close a session, ending every Tab's Terminal Session across its panes.",
        discussion: """
        Ends every Tab's Terminal Session across the calling/target \
        session's panes and removes the session. Refused (exit 4) rather \
        than closed outright when: the session id is unknown/stale; a Tab \
        in the session needs confirmation to close and XPC has no UI to \
        give it (no --force flag exists to bypass this); or closing it \
        would leave Batty with zero sessions. Does not select the \
        session's window or activate it. Takes --session <id> or --self \
        and never falls back, so a missing id can't close the session this \
        command runs in.
        """
    )

    static let missingTargetMessage = "pass --session <id>, or --self to close the session this command runs in"
    static let bothMessage = "pass --session <id> or --self, not both"

    @Option(name: .long, help: "Session id to close (from `new` or `list --json`). Required unless --self.")
    var session: String?

    @Flag(name: .customLong("self"), help: "Close the session this command runs in (BATTY_SESSION_ID).")
    var `self` = false

    nonisolated func validate() throws {
        try validateCloseTarget(flag: session, isSelf: self.`self`, missing: Self.missingTargetMessage, both: Self.bothMessage)
    }

    nonisolated func run() throws {
        let targetSessionID = try resolveCloseTarget(flag: session, isSelf: self.`self`, flagName: "session", environmentKey: .sessionID)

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
            switch AppServiceClient.sessionClose(endpoint: endpoint, sessionID: targetSessionID, timeout: 3.0) {
            case .success:
                break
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
}

extension SessionCloseCommand: CapabilitiesDescribable {
    nonisolated static var agentNotes: String? { "Refused when a Tab needs confirmation to close (there is no force) or when it would leave Batty with no Session." }

    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload {
        CapabilitiesInputSchemaPayload(properties: [
            "session": CapabilitiesPropertyPayload(cliKind: .option, names: ["--session"], type: "string", description: "Session id to close (from `new` or `list --json`). Required unless --self.", required: false),
            "self": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--self"], type: "boolean", description: "Close the session this command runs in (BATTY_SESSION_ID).", required: false, defaultValue: "false"),
        ], conflicts: [
            .exactlyOne(["session", "self"], description: missingTargetMessage),
        ])
    }
}
