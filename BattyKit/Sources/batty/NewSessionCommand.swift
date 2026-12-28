// NewSessionCommand.swift

import ArgumentParser
import BattyCLICore
import BattyXPCCore
import Foundation
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "NewSessionCommand")

/// The CLI's original (and still default) behavior: `batty <path>` and bare
/// `batty` create a session. Named `new`, not `open` — `issues/0257.md`
/// pins `batty open` to mean "activate/foreground Batty" and session
/// creation to `batty session new [<path>]` in the eventual noun/verb
/// grammar; `open` would collide with that reservation, `new` doesn't (the
/// CLI has never shipped in a tagged release, so renaming here costs
/// nothing). ArgumentParser's `defaultSubcommand` still makes the bare form
/// work unchanged. One edge case this introduces: a directory literally
/// named the same as another subcommand (`new`, `ping`, `status`, `list`,
/// or `session`) now needs `batty new new` / `batty new ping` / etc. to
/// disambiguate; `batty ping` used to just try (and fail to resolve) a
/// relative path called "ping".
///
/// Batty is started if needed, then asked to open the Session, and answers
/// with its ids (`XPCVerb.sessionNew`, #1140). A Batty from before that verb
/// is asked through the `batty://` URL, and the new Session is found by
/// comparing `list` before and after (#0380). `--no-wait` only sends the URL.
struct NewSessionCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "new",
        abstract: "Create a new Batty session rooted at a directory, printing its id and focused pane id."
    )

    @Argument(help: "Directory for the new session. Defaults to the current directory.")
    var path: String = "."

    @Flag(name: .long, help: "Emit JSON instead of the two-line session id / pane id text.")
    var json = false

    @Flag(name: .long, help: "Dispatch the batty:// URL and exit immediately without confirming the new session — the original fire-and-forget behavior.")
    var noWait = false

    @Option(name: .long, help: ArgumentHelp(RemoteTargetOption.help, visibility: ProjectWriteOptions.remoteOptionVisibility))
    var on: RemoteTargetOption?

    /// #0380 round 3 review (N7): without this, `--json --no-wait` silently
    /// printed nothing — `noWait`'s early return in `run()` happens before
    /// `json` is ever consulted, and that's not obvious from the flag help
    /// alone. Rejecting the combination up front (ArgumentParser's own
    /// `64`, "invalid command syntax") is more discoverable than a quietly
    /// empty stdout that reads like a bug.
    nonisolated func validate() throws {
        if json, noWait {
            throw ValidationError("--json has no effect with --no-wait, which exits before there is anything to report")
        }
        try refuseEmpty([(path, "the folder for the new Session")])
    }

    /// How often to look for Batty while it launches, with the connect step's
    /// interval of 0.25 s: about 15 s, since it may restore many terminals.
    private static let launchPollMaxAttempts = 60

    /// For the `list` before the URL is sent.
    private static let snapshotTimeout: TimeInterval = 3.0

    /// The search for the new Session in a Batty that can't name it: about
    /// 5 s. Each attempt is a round trip of its own bounded by
    /// `pollRequestTimeout`, so a Batty that never replies ends the poll after
    /// `pollMaxUnreachableReplies` of them, about 3.2 s, and one that always
    /// replies just in time after about 55 s.
    private static let pollMaxAttempts = 50
    private static let pollInterval: TimeInterval = 0.1
    private static let pollRequestTimeout: TimeInterval = 1.0

    /// The poll compares ids and folders only, and the app may wait as long
    /// for a slow folder's Tab title as one request here has.
    static let pollListRequest = ListRequest(skipsTitleWait: true)

    /// `list` calls without a reply, in a row, that end the poll. One can be
    /// an app that is busy for a second, and the Session may exist, so giving
    /// up then would make a caller create a second one.
    static let pollMaxUnreachableReplies = 3

    nonisolated func run() throws {
        try run(environment: ProcessInfo.processInfo.environment, steps: Steps())
    }

    /// The app's side of `batty new`, so that a test needs no Batty.
    struct Steps {
        var connect: () -> Swift.Result<NSXPCListenerEndpoint, AppConnectDance.Failure> = {
            AppConnectDance.resolveEndpoint(pollMaxAttempts: launchPollMaxAttempts)
        }
        var sessionNew: (NSXPCListenerEndpoint, String) -> AppServiceClient.Outcome<SessionNewReply> = {
            AppServiceClient.sessionNew(endpoint: $0, path: $1)
        }
        var list: (NSXPCListenerEndpoint, ListRequest, TimeInterval) -> AppServiceClient.Outcome<TopologyPayload> = {
            AppServiceClient.list(endpoint: $0, request: $1, timeout: $2)
        }
        var open: (URL) throws -> Void = { try openURL($0) }
        var output: (String) -> Void = { print($0) }
        var report: (String) -> Void = { fputs($0 + "\n", stderr) }
    }

    nonisolated func run(environment: [String: String], steps: Steps) throws {
        let resolved = try resolvePath(path)
        guard let url = SessionURLBuilder.buildURL(absolutePath: resolved) else {
            fputs("batty: failed to build IPC URL for path: \(resolved)\n", stderr)
            throw ExitCode.failure
        }

        // Sending the URL starts the app and never warns. In a remote
        // terminal the connect step, which warns and never launches there,
        // has to succeed first.
        let isRemoteTerminal = AgentContextNote.resolve(environment: environment).isRemoteTerminal
        if noWait {
            if isRemoteTerminal { _ = try resolveProjectAppEndpoint(connect: steps.connect) }
            try steps.open(url)
            return
        }

        let endpoint: NSXPCListenerEndpoint
        switch steps.connect() {
        case .success(let found):
            endpoint = found
        case .failure(.appUnavailable):
            _ = try resolveProjectAppEndpoint { .failure(.appUnavailable) }
            return
        case .failure(let failure):
            if isRemoteTerminal { _ = try resolveProjectAppEndpoint { .failure(failure) } }
            // Plain `batty .` works without the broker.
            try steps.open(url)
            steps.report("batty: asked Batty to open a Session, but its id isn't known (no connection to Batty)")
            return
        }

        let outcome = steps.sessionNew(endpoint, resolved)
        switch outcome {
        case .success(let reply):
            try printMatch(NewSessionMatch(sessionID: reply.sessionID, paneID: reply.paneID), output: steps.output)
        case .requestFailed(let message) where message.hasPrefix("unknown verb"):
            try printMatch(try openThroughURL(url, path: resolved, endpoint: endpoint, steps: steps), output: steps.output)
        default:
            // Never the URL now: the request may have been done.
            try outcome.fail()
        }
    }

    /// For a Batty from before `sessionNew`. It runs by now, so the list
    /// before the URL holds every Session it restored.
    private nonisolated func openThroughURL(_ url: URL, path resolved: String, endpoint: NSXPCListenerEndpoint, steps: Steps) throws -> NewSessionMatch {
        let before = steps.list(endpoint, ListRequest(), Self.snapshotTimeout)
        guard case .success(let snapshot) = before else { try before.fail() }
        try steps.open(url)
        let outcome = Self.pollForNewSession(
            path: resolved, snapshot: snapshot, maxAttempts: Self.pollMaxAttempts, interval: Self.pollInterval,
            fetchTopology: { steps.list(endpoint, Self.pollListRequest, Self.pollRequestTimeout) }
        )
        switch outcome {
        case .found(let match):
            return match
        case .failure(let code, let message):
            fputs("batty: \(message)\n", stderr)
            throw ExitCode(code)
        case .timedOut(sawAmbiguousMatch: true):
            logger.error("run: poll timed out with more than one session matching \(resolved, privacy: .public)")
            fputs("batty: multiple sessions matched \(resolved); could not determine which one is new, for example because another agent ran batty new there at the same time; look at batty list --json\n", stderr)
            throw ExitCode(XPCExitCode.requestFailed)
        case .timedOut(sawAmbiguousMatch: false):
            logger.notice("run: poll timed out — session may not have been created in time")
            fputs("batty: session may not have been created; Batty did not report it within the poll window\n", stderr)
            throw ExitCode(XPCExitCode.requestFailed)
        }
    }

    private nonisolated func printMatch(_ match: NewSessionMatch, output: (String) -> Void) throws {
        if json {
            output(try Self.jsonText(match))
        } else {
            output(match.sessionID.uuidString)
            output(match.paneID.uuidString)
        }
    }

    enum PollOutcome {
        case found(NewSessionMatch)
        case failure(Int32, String)
        /// `sawAmbiguousMatch` is true when an attempt found more than one
        /// new Session at the path.
        case timedOut(sawAmbiguousMatch: Bool)
    }

    /// A failed or terminated `list` ends the poll with that failure's exit
    /// code. A call without a reply ends it only the
    /// `pollMaxUnreachableReplies`th time in a row; if Batty is gone, those
    /// fail at once. No match yet, or more than one, keeps it polling.
    static func pollForNewSession(
        path: String,
        snapshot: TopologyPayload,
        maxAttempts: Int,
        interval: TimeInterval,
        fetchTopology: () -> AppServiceClient.Outcome<TopologyPayload>
    ) -> PollOutcome {
        var sawAmbiguousMatch = false
        var unreachableInARow = 0
        let signal = BoundedPoll.poll(maxAttempts: maxAttempts, interval: interval) { () -> PollOutcome? in
            let reply = fetchTopology()
            switch reply {
            case .success(let payload):
                unreachableInARow = 0
                let matches = NewSessionResolver.findNewSessions(before: snapshot, after: payload, path: path)
                switch matches.count {
                case 0:
                    return nil
                case 1:
                    return .found(matches[0])
                default:
                    // Can't tell which is new; it may clear up.
                    sawAmbiguousMatch = true
                    return nil
                }
            case .unreachable, .noAnswer, .notStarted:
                unreachableInARow += 1
                guard unreachableInARow >= pollMaxUnreachableReplies else { return nil }
                if case .unreachable = reply { return .failure(XPCExitCode.appUnavailable, "app unavailable") }
                // The URL was sent, so the Session may be there.
                return .failure(XPCExitCode.sessionTerminated, UnansweredText.noAnswer(verb: XPCVerb.sessionNew))
            case .requestFailed(let message):
                return .failure(XPCExitCode.requestFailed, "request failed — \(message)")
            case .appTerminated:
                return .failure(XPCExitCode.sessionTerminated, "app terminated")
            }
        }
        return signal ?? .timedOut(sawAmbiguousMatch: sawAmbiguousMatch)
    }

    private static func jsonText(_ match: NewSessionMatch) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(match), let text = String(data: data, encoding: .utf8) else {
            fputs("batty: failed to encode new session as JSON\n", stderr)
            throw ExitCode.failure
        }
        return text
    }
}

extension NewSessionCommand: RemoteTargetCommand {}

extension NewSessionCommand: RemotePaneCommand {
    /// The Session starts on the server, in a folder there.
    nonisolated func run(in remote: RemotePane) throws {
        try remote.split(.init(
            command: nil, cwd: path, place: .session, json: json,
            problem: noWait ? "`--no-wait` can't be used in a remote terminal, because the answer decides whether the new terminal stays" : nil))
    }
}

extension NewSessionCommand: CapabilitiesDescribable {
    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload {
        CapabilitiesInputSchemaPayload(
            properties: [
                "path": CapabilitiesPropertyPayload(cliKind: .positional, type: "string", description: "Directory for the new session. Defaults to the current directory.", required: false, defaultValue: "."),
                "json": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--json"], type: "boolean", description: "Emit JSON instead of the two-line session id / pane id text.", required: false, defaultValue: "false"),
                "no-wait": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--no-wait"], type: "boolean", description: "Dispatch the batty:// URL and exit immediately without confirming the new session — the original fire-and-forget behavior.", required: false, defaultValue: "false"),
            ],
            conflicts: [
                .mutuallyExclusive(["json", "no-wait"], description: "--json has no effect with --no-wait, which exits before there is anything to report"),
            ]
        )
    }

    nonisolated static func capabilitiesInputSchema(flags: FeatureFlags) -> CapabilitiesInputSchemaPayload {
        capabilitiesInputSchema.addingRemoteTarget(flags: flags)
    }
}
