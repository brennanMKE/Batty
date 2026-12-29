// CapabilitiesCommand.swift

import ArgumentParser
import BattyCLICore
import BattyXPCCore
import Foundation

/// Conformance point for a leaf `ParsableCommand` to describe its own
/// parameters as an MCP-shaped `inputSchema` (#0402). Every leaf command in
/// `BattyCLI`'s tree conforms — `CapabilitiesInputSchemaTests
/// .everyLeafCommandConformsToCapabilitiesDescribable` walks the same tree
/// `collectVerbs` below does and fails if a future leaf command omits this,
/// preserving #0384's "cannot silently go unreported" property for
/// parameters, not only for the verb roster itself.
///
/// **Hand-authored per command, not derived from ArgumentParser's own
/// argument metadata.** ArgumentParser's real reflection (the machinery
/// behind its hidden `--experimental-dump-help`, `DumpHelpGenerator`/
/// `ToolInfoV0(commandStack:)`) lives entirely inside the `ArgumentParser`
/// module and is not `public` — nothing outside that module, including this
/// file, can call it. This is candidate 3 from #0402's filing ("hand-authored
/// JSON Schema per verb, drift-gated by test"), not candidate 1: what keeps
/// each conformance honest is `CapabilitiesInputSchemaTests`' Mirror-based
/// drift oracle (built via each command's own `.parse(_:)`, using only
/// public `Mirror` reflection, no ArgumentParser internals), which fails if
/// a command's stored properties and its schema diverge — not a compiler
/// guarantee that the two can never diverge in content, only in count and
/// name. Round-1 review's B1 finding (a `direction` property whose declared
/// `cliKind`/`type`/`enum` combination described a `--direction` flag that
/// does not exist) is exactly the gap that leaves open: the drift oracle
/// catches a missing/extra *property*, not a wrong *shape* for one that
/// exists.
protocol CapabilitiesDescribable {
    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload { get }
    /// The schema for a build with `flags`, for a verb with a flag-gated
    /// parameter. Defaults to `capabilitiesInputSchema`.
    nonisolated static func capabilitiesInputSchema(flags: FeatureFlags) -> CapabilitiesInputSchemaPayload
    /// See `CapabilitiesVerbPayload.agentNotes` for the writing rules.
    nonisolated static var agentNotes: String? { get }
}

extension CapabilitiesDescribable {
    nonisolated static var agentNotes: String? { nil }
    nonisolated static func capabilitiesInputSchema(flags: FeatureFlags) -> CapabilitiesInputSchemaPayload { capabilitiesInputSchema }
}

/// `batty capabilities` — a static, compiled-in description of this build's
/// verb roster and exit-code vocabulary (#0384), so an agent facing an
/// installed `batty` can discover what it supports instead of guessing or
/// tripping a verb to see if it errors.
///
/// **Pinned decision (#0384): no XPC round trip.** The CLI and the app ship
/// in the same bundle, so the CLI already knows its own surface at compile
/// time; asking the app would add a failure mode (broker unreachable) to a
/// command whose entire job is to work *before* anything else is known to.
/// This must succeed with exit `0` even when Batty is not running at all —
/// the opposite of `status`, whose job is reporting whether the app answers.
///
/// **A remote terminal differs.** There most verbs are done by the Batty of
/// another Mac, with a version and a setting of its own, which this build can't
/// know. So it is asked once, for 4 seconds at most. Without an answer the
/// marks are this build's own, and the exit code is `0` all the same.
struct CapabilitiesCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "capabilities",
        abstract: "Report the verbs and exit-code vocabulary this batty build supports."
    )

    @Flag(name: .long, help: "Emit JSON instead of a plain-text summary.")
    var json = false

    nonisolated func run() throws {
        let environment = ProcessInfo.processInfo.environment
        try run(environment: environment, channel: RemoteChannel.live(environment: environment), output: { print($0) })
    }

    nonisolated func run(environment: [String: String], channel: (any RemoteChannelTransport)?, output: (String) -> Void) throws {
        let client = RemoteClientStatus.report(environment: environment, channel: channel).map(RemoteClientTools.init)
        let payload = Self.buildPayload(channelIsBuilt: Self.channelIsBuilt(in: environment), client: client)
        if json {
            guard let text = try? Self.jsonText(payload) else {
                fputs("batty: failed to encode capabilities as JSON\n", stderr)
                throw ExitCode.failure
            }
            output(text)
        } else {
            var remote: BelfryTerminalContext?
            if case let .remoteTerminal(context) = AgentContextNote.resolve(environment: environment) { remote = context }
            output(Self.plainTextSummary(payload, remote: remote))
        }
    }

    /// A terminal can lack what a request needs; there the verbs that send one are refused.
    static func channelIsBuilt(in environment: [String: String]) -> Bool {
        guard case .remoteTerminal = AgentContextNote.resolve(environment: environment) else { return RemoteVerbTable.channelIsBuilt }
        return RemoteVerbTable.channelIsBuilt && BelfryTerminalContext.hasChannel(in: environment)
    }

    static func jsonText(_ payload: CapabilitiesPayload) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(payload)
        guard let text = String(data: data, encoding: .utf8) else {
            throw CocoaError(.coderInvalidValue)
        }
        return text
    }

    /// The JSON Schema dialect every verb's `inputSchema` follows (#0402),
    /// matching MCP's own default.
    static let jsonSchemaDialect = "https://json-schema.org/draft/2020-12/schema"

    static func buildPayload(flags: FeatureFlags = .current, channelIsBuilt: Bool = RemoteVerbTable.channelIsBuilt, client: RemoteClientTools? = nil) -> CapabilitiesPayload {
        var verbs = Self.verbs(flags: flags, channelIsBuilt: channelIsBuilt)
        var clientPayload: CapabilitiesClientPayload?
        if let client {
            let marked = verbs.map { $0.placed(client.place(of: $0, channelIsBuilt: channelIsBuilt)) }
            clientPayload = client.payload(missing: zip(verbs, marked).filter { $0.remoteTerminal != $1.remoteTerminal }.map(\.0.name))
            verbs = marked
        }
        return CapabilitiesPayload(
            cliVersion: resolveAppVersion(),
            verbs: verbs,
            exitCodes: Self.exitCodes(flags: flags, channelIsBuilt: channelIsBuilt),
            jsonSchemaDialect: Self.jsonSchemaDialect,
            client: clientPayload
        )
    }

    static func exitCodes(flags: FeatureFlags, channelIsBuilt: Bool = RemoteVerbTable.channelIsBuilt) -> [CapabilitiesExitCodePayload] {
        var codes = CapabilitiesPayload.standardExitCodes(
            success: ExitCode.success.rawValue,
            failure: ExitCode.failure.rawValue,
            validationFailure: ExitCode.validationFailure.rawValue
        )
        if flags.listsRemoteCLI { codes.append(CapabilitiesPayload.remoteLimitReachedExitCode) }
        if flags.listsRemoteCLI, channelIsBuilt {
            codes = codes.map { code in
                CapabilitiesPayload.remoteChannelMeanings[code.code].map {
                    CapabilitiesExitCodePayload(code: code.code, meaning: "\(code.meaning) \($0)")
                } ?? code
            }
            codes += [CapabilitiesPayload.awaitingUserExitCode, CapabilitiesPayload.partlyDoneExitCode]
        }
        return codes.sorted { $0.code < $1.code }
    }

    /// Walks `BattyCLI`'s own subcommand tree rather than hand-listing verb
    /// names, so a verb wired into `BattyCLI.configuration.subcommands`
    /// later is reported automatically — the pinned decision in #0384: "a
    /// verb added later cannot silently go unreported." A noun with
    /// children (`session`, `pane`, `tab`) is never itself directly
    /// invocable, so only its leaves are reported (`session info`,
    /// `session focus`, `session close`, `pane split`, `pane close`, `pane
    /// focus`, `pane hide`, `pane show`, `tab focus`, `project list` and
    /// `project open`), joined with the noun
    /// as `"pane split"`. `XPCVerb.watch` is
    /// correctly absent from this list: it has no entry anywhere in
    /// `BattyCLI`'s tree because #0145 never gave it a CLI command.
    static func verbs(flags: FeatureFlags = .current, channelIsBuilt: Bool = RemoteVerbTable.channelIsBuilt) -> [CapabilitiesVerbPayload] {
        BattyCLI.subcommands(for: flags).flatMap { collectVerbs(from: $0, prefix: [], flags: flags, channelIsBuilt: channelIsBuilt) }
    }

    private static func collectVerbs(from type: ParsableCommand.Type, prefix: [String], flags: FeatureFlags, channelIsBuilt: Bool) -> [CapabilitiesVerbPayload] {
        let config = type.configuration
        guard config.shouldDisplay else { return [] }
        let name = config.commandName ?? String(describing: type)
        let path = prefix + [name]
        guard !config.subcommands.isEmpty else {
            let verbPath = path.joined(separator: " ")
            return [CapabilitiesVerbPayload(
                name: verbPath,
                abstract: config.abstract,
                aliases: config.aliases,
                inputSchema: (type as? CapabilitiesDescribable.Type)?.capabilitiesInputSchema(flags: flags) ?? .empty,
                annotations: Self.annotations(forVerbPath: verbPath),
                agentNotes: (type as? CapabilitiesDescribable.Type)?.agentNotes,
                remoteTerminal: RemoteVerbTable.place(for: verbPath, channelIsBuilt: channelIsBuilt)
            )]
        }
        return config.subcommands.flatMap { collectVerbs(from: $0, prefix: path, flags: flags, channelIsBuilt: channelIsBuilt) }
    }

    /// Batty's CLI grammar deliberately reuses a small, closed vocabulary of
    /// leaf verb *archetypes* across nouns (#0257's terminology amendment):
    /// every `focus` verb is activating and idempotent (`PaneFocusCommand`,
    /// `SessionFocusCommand`, `TabFocusCommand`'s own doc comments), every
    /// `hide`/`show` is idempotent (`PaneHideCommand`/`PaneShowCommand`'s
    /// "Idempotent" doc comments), every `close` fails rather than
    /// succeeding quietly on a stale/repeated id (`PaneCloseCommand`
    /// /`SessionCloseCommand`). `annotationsByArchetype` classifies that
    /// vocabulary once, keyed by archetype name, not by full verb path — but
    /// **membership in an archetype is an explicit per-verb-path opt-in**
    /// (`leafArchetypeByVerbPath` below), not an automatic match on a leaf's
    /// own `commandName`. Round-1 review demonstrated why the distinction
    /// matters: with a leaf-name-keyed table, adding a *new* `close` under a
    /// noun that never had one (e.g. a hypothetical `tab close`) would
    /// silently inherit `"close"`'s `destructiveHint: true` with every
    /// existing test green, because the old coverage test compared key
    /// *sets* — a new verb path with the same trailing word as an existing
    /// key was indistinguishable from an already-covered one. Keying the
    /// coverage table by full verb path instead means a new `tab close`
    /// is simply an unrecognized key until someone deliberately opts it in.
    ///
    /// **What is and isn't "derived" here, stated plainly:** coverage is —
    /// `CapabilitiesInputSchemaTests
    /// .leafArchetypeByVerbPathCoversExactlyTheShippedVerbPaths` walks
    /// `BattyCLI`'s own tree the same way `collectVerbs` does (joining each
    /// leaf's full path exactly as `collectVerbs` does) and fails if
    /// `leafArchetypeByVerbPath`'s keys and the shipped verb paths ever
    /// diverge in either direction, so a new verb (or a renamed one) cannot
    /// silently go unclassified, leave a stale entry behind, or get
    /// auto-classified by a same-named neighbor. A second test asserts every
    /// archetype `leafArchetypeByVerbPath` points at actually exists in
    /// `annotationsByArchetype`. The *values* — which hint is true for
    /// "close" versus "focus" — are asserted to match this codebase's own
    /// documented behavior, not mechanically derived from source: Swift has
    /// no static signal for a function's side-effect class, and the four
    /// imperative conflicts in `PaneCommand.swift` (#0402's Gap 2) are the
    /// standing proof that this codebase's semantics are not all reachable
    /// by reflection.
    ///
    /// Not `private`: `CapabilitiesInputSchemaTests`, in a different file of
    /// this same target, needs to read these directly to check coverage.
    static let annotationsByArchetype: [String: CapabilitiesAnnotationsPayload] = [
        "new": .init(readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false),
        "ping": .init(readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false),
        "status": .init(readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false),
        "list": .init(readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false),
        "info": .init(readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false),
        "focus": .init(readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false),
        // Activating like `focus`, but worst-case non-idempotent: with
        // `--new` every call opens another Session.
        "open": .init(readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false),
        "close": .init(readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: false),
        // Worst-case default: `pane split` is only idempotent with
        // `--unique` against a non-terminal `--view` (#0383) — the static
        // per-verb hint reflects its behavior without that flag, per MCP's
        // own "hints ... with worst-case defaults" guidance. See this
        // verb's `inputSchema.conflicts` for the `--unique` requirement
        // itself.
        "split": .init(readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false),
        "hide": .init(readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false),
        "show": .init(readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false),
        "id": .init(readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false),
        // Worst case: `--in` moves the due time on every call.
        "remind": .init(readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false),
        "notify": .init(readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false),
        "capabilities": .init(readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false),
        // Serves until stdin closes; the tools it runs carry their own hints.
        "mcp": .init(readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false),
        "install": .init(readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false),
        // Reuses the port's server entry, but restarts the server each time.
        "start": .init(readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false),
        // A repeated share reuses the entry and its Process Status Pane.
        "share": .init(readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false),
        // Signals nothing; a second unshare finds no server and fails.
        "unshare": .init(readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false),
        // Changes the tailnet's serve config, outside Batty.
        "tailnet": .init(readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: true),
        // Ends a process; a second stop finds nothing running.
        "stop": .init(readOnlyHint: false, destructiveHint: true, idempotentHint: true, openWorldHint: false),
        "restart": .init(readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: false),
        // Replaces the given fields: a repeat leaves the same Project, and
        // nothing is removed in the MCP sense.
        "edit": .init(readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false),
        // Removes a Reminder for good; a second cancel finds no such id.
        "cancel": .init(readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: false),
        // Rows stay in the Bell Feed; marks them read.
        "clear": .init(readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false),
        // Each call visits the next unread Tab.
        "jump": .init(readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false),
        "mute": .init(readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false),
        // Observes a Tab's command; sends it nothing.
        "wait": .init(readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false),
    ]

    /// The explicit per-verb-path opt-in into `annotationsByArchetype` — see
    /// that property's doc comment for why this indirection exists rather
    /// than keying directly by leaf name.
    static let leafArchetypeByVerbPath: [String: String] = [
        "new": "new",
        "ping": "ping",
        "status": "status",
        "list": "list",
        "session info": "info",
        "session focus": "focus",
        "session close": "close",
        "session remind": "remind",
        "session rename": "edit",
        "session set": "edit",
        "pane split": "split",
        "pane close": "close",
        "pane focus": "focus",
        "pane hide": "hide",
        "pane show": "show",
        "pane wait": "wait",
        "pane state": "info",
        "pane output": "info",
        "tab focus": "focus",
        "tab new": "new",
        "tab rename": "edit",
        "tab close": "close",
        "project list": "list",
        "project open": "open",
        "project create": "new",
        "project edit": "edit",
        "background list": "list",
        "background apply": "edit",
        "reminder list": "list",
        "reminder cancel": "cancel",
        "id": "id",
        "notify": "notify",
        "capabilities": "capabilities",
        "mcp": "mcp",
        "agent install": "install",
        "agent context": "id",
        "server start": "start",
        "server share": "share",
        "server list": "list",
        "server stop": "stop",
        "server restart": "restart",
        "server wait": "wait",
        "server unshare": "unshare",
        "server tailnet": "tailnet",
        "server serve": "start",
        "bell list": "list",
        "bell clear": "clear",
        "bell jump": "jump",
        "session mute": "mute",
        "session unmute": "mute",
        "remote servers": "list",
        "remote list": "list",
        "remote output": "info",
        "remote usage": "info",
        "remote open": "new",
        "remote attach": "open",
        "remote set": "edit",
        "remote terminate": "close",
        "terminal show": "show",
    ]

    static func annotations(forVerbPath verbPath: String) -> CapabilitiesAnnotationsPayload {
        guard let archetype = leafArchetypeByVerbPath[verbPath] else { return .worstCaseDefault }
        return annotationsByArchetype[archetype] ?? .worstCaseDefault
    }

    /// The human-readable `capabilities` body, including the agent-skill
    /// install pointer (#0403). Split out from `run()` so it's a pure
    /// function of a payload — testable without capturing real stdout —
    /// and kept entirely off the `--json` path: `run()`'s two branches
    /// (`JSONEncoder` here, this string there) never share output, so the
    /// skill pointer text structurally cannot leak into `--json`'s stdout
    /// (also asserted by `CapabilitiesCommandTests
    /// .payloadJSONTopLevelKeysAreStable`'s exact key-set check).
    ///
    /// Only in a `remote` terminal, a verb that is refused or acts on the
    /// server says so.
    static func plainTextSummary(_ payload: CapabilitiesPayload, remote: BelfryTerminalContext? = nil, own: ServiceNames.Variant = ServiceNames.current) -> String {
        var lines: [String] = []
        lines.append("batty \(payload.cliVersion) capabilities")
        if let client = payload.client { lines.append(clientLine(client)) }
        lines.append("verbs:")
        for verb in payload.verbs {
            let aliasText = verb.aliases.isEmpty ? "" : " (alias: \(verb.aliases.joined(separator: ", ")))"
            var remoteText = ""
            if let remote {
                switch verb.remoteTerminal {
                case .refused: remoteText = " (refused here)"
                case .host: remoteText = " (acts on \(own.appProductName) on \(remote.hostLabel))"
                case .client: remoteText = " (client: the user's Batty)"
                case .local: break
                }
            }
            lines.append("  \(verb.name)\(aliasText)\(remoteText) — \(verb.abstract)")
        }
        lines.append("exit codes:")
        for exitCode in payload.exitCodes {
            lines.append("  \(exitCode.code) — \(exitCode.meaning)")
        }
        lines.append("")
        lines.append(contentsOf: Self.skillInstallLines())
        return lines.joined(separator: "\n")
    }

    private static func clientLine(_ client: CapabilitiesClientPayload) -> String {
        let answer = client.answers ? "Batty\(RemoteClientStatus.version(of: client.app)) on \(client.mac ?? "the Mac showing this terminal") answers." : nil
        return "the user's Batty: " + [answer, client.reason].compactMap { $0 }.joined(separator: " ")
    }

    static let skillDownloadURL = "https://batty.sstools.co/docs/skill/batty-cli-skill-latest.zip"

    /// Points plain-text readers at `agent install`, then the site's skill zip; never on the `--json` path.
    static func skillInstallLines() -> [String] {
        [
            "agent skill:",
            "  This build carries the skill and an MCP server. Install both for every detected",
            "  agent host (Claude Code, Cursor, OpenCode, Codex):",
            "    \(ServiceNames.current.cliCommandName) agent install [--dry-run] [--project DIR]",
            "  Without the app's installer, download the skill:",
            "    \(skillDownloadURL)",
        ]
    }
}

extension CapabilitiesCommand: CapabilitiesDescribable {
    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload {
        CapabilitiesInputSchemaPayload(properties: [
            "json": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--json"], type: "boolean", description: "Emit JSON instead of a plain-text summary.", required: false, defaultValue: "false"),
        ])
    }
}
