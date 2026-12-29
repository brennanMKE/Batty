// CapabilitiesPayload.swift

import Foundation

/// What a verb does in a remote terminal: a shell Belfry runs on another Mac
/// for the Batty that shows it.
public nonisolated enum RemoteTerminalPlace: String, Codable, Sendable, CaseIterable {
    /// Acts on the Batty showing the terminal.
    case client
    /// Acts on the Batty of the computer the terminal runs on.
    case host
    /// Needs no Batty app.
    case local
    case refused
}

/// The `batty capabilities [--json]` wire shape (#0384): a static,
/// compiled-in description of this CLI build's verb roster and exit-code
/// vocabulary, and in a remote terminal the Batty showing it. Never crosses XPC — the CLI and the app ship in the same
/// bundle, so the CLI already knows its own surface without asking the app,
/// and this must succeed even when Batty is not running at all.
public nonisolated struct CapabilitiesVerbPayload: Codable, Sendable, Equatable {
    public let name: String
    public let abstract: String
    public let aliases: [String]
    /// #0402: this verb's parameters as an MCP-shaped `inputSchema`, plus
    /// the cross-parameter conflicts imperative validation code enforces
    /// but no dump of ArgumentParser's own metadata can see.
    public let inputSchema: CapabilitiesInputSchemaPayload
    /// #0402: MCP `tools/list`'s behavioral hints for this verb — see
    /// `CapabilitiesAnnotationsPayload`'s doc comment for what "derived"
    /// means here.
    public let annotations: CapabilitiesAnnotationsPayload
    /// Curated facts from the verb's `discussion` that change what an agent
    /// does, shown after the abstract in the MCP tool description and the CLI
    /// reference. Not the discussion itself: true of every reply form (no
    /// output layout, no `--json`, no `Example:` lines), parameters named by
    /// their schema key and verbs by path, at most 300 characters. Omitted
    /// when nil.
    public let agentNotes: String?
    /// What the verb does in a remote terminal. Inside one it is what works there now, with the
    /// Batty that shows it; anywhere else, what this build can do.
    public let remoteTerminal: RemoteTerminalPlace

    public init(
        name: String,
        abstract: String,
        aliases: [String],
        inputSchema: CapabilitiesInputSchemaPayload,
        annotations: CapabilitiesAnnotationsPayload,
        agentNotes: String? = nil,
        remoteTerminal: RemoteTerminalPlace
    ) {
        self.name = name
        self.abstract = abstract
        self.aliases = aliases
        self.inputSchema = inputSchema
        self.annotations = annotations
        self.agentNotes = agentNotes
        self.remoteTerminal = remoteTerminal
    }

    public func placed(_ place: RemoteTerminalPlace) -> CapabilitiesVerbPayload {
        CapabilitiesVerbPayload(name: name, abstract: abstract, aliases: aliases, inputSchema: inputSchema,
                                annotations: annotations, agentNotes: agentNotes, remoteTerminal: place)
    }
}

/// The Batty showing the remote terminal that `capabilities` ran in.
public nonisolated struct CapabilitiesClientPayload: Codable, Sendable, Equatable {
    public let answers: Bool
    /// As in `status --json`: `ok`, or why it doesn't answer.
    public let status: String
    public let mac: String?
    public let app: String?
    /// Why verbs are refused, or why nobody answers. Nil when all is well.
    public let reason: String?

    public init(answers: Bool, status: String, mac: String?, app: String?, reason: String?) {
        self.answers = answers
        self.status = status
        self.mac = mac
        self.app = app
        self.reason = reason
    }
}

public nonisolated struct CapabilitiesExitCodePayload: Codable, Sendable, Equatable {
    public let code: Int32
    public let meaning: String

    public init(code: Int32, meaning: String) {
        self.code = code
        self.meaning = meaning
    }
}

public nonisolated struct CapabilitiesPayload: Codable, Sendable, Equatable {
    public let cliVersion: String
    public let verbs: [CapabilitiesVerbPayload]
    public let exitCodes: [CapabilitiesExitCodePayload]
    /// #0402: the JSON Schema dialect every verb's `inputSchema` follows,
    /// stated once here rather than repeated identically on all 16 verbs —
    /// MCP's own `tools/list` defaults to 2020-12 unless a schema names its
    /// own `$schema`, so this key makes that choice explicit rather than
    /// assumed.
    public let jsonSchemaDialect: String
    /// Only in a remote terminal.
    public let client: CapabilitiesClientPayload?

    public init(
        cliVersion: String,
        verbs: [CapabilitiesVerbPayload],
        exitCodes: [CapabilitiesExitCodePayload],
        jsonSchemaDialect: String,
        client: CapabilitiesClientPayload? = nil
    ) {
        self.cliVersion = cliVersion
        self.verbs = verbs
        self.exitCodes = exitCodes
        self.jsonSchemaDialect = jsonSchemaDialect
        self.client = client
    }

    /// The same with each verb where `place` puts it.
    public func placing(_ place: (CapabilitiesVerbPayload) -> RemoteTerminalPlace) -> CapabilitiesPayload {
        CapabilitiesPayload(cliVersion: cliVersion, verbs: verbs.map { $0.placed(place($0)) }, exitCodes: exitCodes,
                            jsonSchemaDialect: jsonSchemaDialect, client: client)
    }

    /// Listed only in builds that list the `remote` verbs.
    public static let remoteLimitReachedExitCode = CapabilitiesExitCodePayload(
        code: XPCExitCode.remoteLimitReached,
        meaning: "remote verbs only: a Belfry server limit refused the request (terminal limit, rate limit or capacity); --json has usage and, when rate-limited, retryAfterSeconds."
    )

    /// Listed only in builds whose remote terminals can reach the Batty showing them.
    public static let awaitingUserExitCode = CapabilitiesExitCodePayload(
        code: XPCExitCode.awaitingUser,
        meaning: "In a remote terminal only: the user hasn't answered in the Batty showing it. It isn't done yet and may still happen; running it again doesn't help."
    )

    /// Listed with `awaitingUserExitCode`.
    public static let partlyDoneExitCode = CapabilitiesExitCodePayload(
        code: XPCExitCode.partlyDone,
        meaning: "terminal show only: some of the terminals are shown and some aren't; the output says which and why."
    )

    /// What some codes also mean once a remote terminal can reach the Batty showing it.
    public static let remoteChannelMeanings: [Int32: String] = [
        XPCExitCode.appUnavailable: "In a remote terminal: no Batty controls it, or Belfry isn't answering.",
        XPCExitCode.requestFailed: "In a remote terminal: the Batty showing it declined or refused, or couldn't do it.",
        XPCExitCode.sessionTerminated: "In a remote terminal: the Batty showing it didn't answer; stderr says whether it may have been done.",
        XPCExitCode.remoteLimitReached: "In a remote terminal: another request is waiting, or there were too many.",
    ]

    /// The exit-code vocabulary in numeric order: `ArgumentParser`'s own
    /// `0`/`1`/`64` (success, CLI-side failure, invalid syntax — see
    /// `XPCExitCode.swift`'s doc comment) plus every code `XPCExitCode`
    /// itself defines. `BattyXPCCore` must not depend on `ArgumentParser`
    /// (same discipline as `XPCExitCode`), so the three framework codes are
    /// passed in by the caller (`ExitCode.success/.failure
    /// /.validationFailure.rawValue`) rather than hardcoded here — this
    /// stays the single place the *numbers* are assembled, so
    /// `docs/batty-cli-agent-workflows.md`'s failure table (#0368) and this
    /// verb read the same vocabulary and cannot drift apart silently.
    public static func standardExitCodes(success: Int32, failure: Int32, validationFailure: Int32) -> [CapabilitiesExitCodePayload] {
        let codes = [
            CapabilitiesExitCodePayload(code: success, meaning: "Success."),
            CapabilitiesExitCodePayload(code: failure, meaning: "CLI-side failure — invalid path, malformed id, a bad option combination, or a verb refused in a remote terminal."),
            CapabilitiesExitCodePayload(code: XPCExitCode.brokerUnreachable, meaning: "Broker unreachable — agent not registered, or awaiting SMAppService approval."),
            CapabilitiesExitCodePayload(code: XPCExitCode.appUnavailable, meaning: "Broker answered but no app endpoint was registered, and the app could not be started."),
            CapabilitiesExitCodePayload(code: XPCExitCode.requestFailed, meaning: "Delivered to the app, which replied with a failure."),
            CapabilitiesExitCodePayload(code: XPCExitCode.sessionTerminated, meaning: "No answer came back: Batty quit or didn't answer in time; stderr says whether it may have been done."),
            CapabilitiesExitCodePayload(code: XPCExitCode.appRunningUnregistered, meaning: "The app is running but not registered with the broker, and did not re-register within the poll bound."),
            CapabilitiesExitCodePayload(code: XPCExitCode.appBundleUnresolved, meaning: "Could not determine, deterministically, which on-disk app bundle to target."),
            CapabilitiesExitCodePayload(code: validationFailure, meaning: "Invalid CLI syntax (ArgumentParser usage error)."),
            CapabilitiesExitCodePayload(code: XPCExitCode.awaitingConfirmation, meaning: "Reached the app, but the Project's startup commands need approval and the prompt in Batty went unanswered. Nothing was opened."),
            CapabilitiesExitCodePayload(code: XPCExitCode.commandFailed, meaning: "--wait, pane wait and server wait only: the command ran and exited non-zero (for a server: before listening); the reply's exitCode has its status."),
            CapabilitiesExitCodePayload(code: XPCExitCode.waitIncomplete, meaning: "--wait, pane wait and server wait only: the wait ended without an exit status (still running or starting after --timeout, never started or run, its Tab closed, or a server stopped or exited 0); the reply's waitResult says which. A timed-out command or server keeps running."),
            CapabilitiesExitCodePayload(code: XPCExitCode.notStarted, meaning: "Batty was busy and didn't start the request in time. Nothing was done; try again."),
        ]
        return codes.sorted { $0.code < $1.code }
    }
}
