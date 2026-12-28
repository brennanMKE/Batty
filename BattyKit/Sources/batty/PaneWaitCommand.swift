// PaneWaitCommand.swift

import ArgumentParser
import BattyXPCCore
import Foundation

/// `--pane`/`--tab` for `pane wait` and `pane state` (#0710). No
/// `BATTY_*` or focused-pane fallback: the caller's own Pane is never the
/// one it means to read.
nonisolated enum PaneCommandTargetCLI {
    static let paneHelp = "Pane id whose command tab to read (from pane split). Pass --pane, --tab or both."
    static let tabHelp = "Tab id whose command to read (the tabID from `pane split` or `tab new`). Pass --pane, --tab or both."
    static let paneHelpForOutput = "Pane id (from pane split); reads its only tab you opened. Pass --pane, --tab or both."
    static let tabHelpForOutput = "Tab id (the tabID from `pane split` or `tab new`) of a tab you opened. Pass --pane, --tab or both."

    /// The message for a bad target, or nil with the parsed ids.
    static func validate(pane: String?, tab: String?, verb: String) -> Result<(paneID: UUID?, tabID: UUID?), PaneTargetError> {
        guard pane != nil || tab != nil else { return .failure(PaneTargetError(message: "\(verb) needs --pane or --tab")) }
        var paneID: UUID?
        var tabID: UUID?
        if let pane {
            guard let id = UUID(uuidString: pane) else { return .failure(PaneTargetError(message: "invalid --pane id: \(pane)")) }
            paneID = id
        }
        if let tab {
            guard let id = UUID(uuidString: tab) else { return .failure(PaneTargetError(message: "invalid --tab id: \(tab)")) }
            tabID = id
        }
        return .success((paneID, tabID))
    }

    /// ``validate(pane:tab:verb:)``, printing the message and exiting 1 on failure.
    static func parse(pane: String?, tab: String?, verb: String) throws -> (paneID: UUID?, tabID: UUID?) {
        switch validate(pane: pane, tab: tab, verb: verb) {
        case let .success(ids):
            return ids
        case let .failure(error):
            fputs("batty: \(error.message)\n", stderr)
            throw ExitCode.failure
        }
    }

    struct PaneTargetError: Error, Equatable {
        let message: String
    }

    static func targetProperties() -> [String: CapabilitiesPropertyPayload] {
        [
            "pane": CapabilitiesPropertyPayload(cliKind: .option, names: ["--pane"], type: "string", description: paneHelp, required: false),
            "tab": CapabilitiesPropertyPayload(cliKind: .option, names: ["--tab"], type: "string", description: tabHelp, required: false),
            "json": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--json"], type: "boolean", description: "Emit JSON instead of plain text.", required: false, defaultValue: "false"),
        ]
    }
}

struct PaneWaitCommand: ParsableCommand {
    static let abstract = "Wait for the command a Pane's Tab was started with (-c or --wait) to exit, and report its exit status. Only observes: never types into or signals the command. Returns at once if it already exited; after a timeout the command keeps running and pane wait can be called again."
    static let timeoutDescription = "Seconds to wait for the command to exit, counted from this call (or from when it starts, if it hasn't yet), at most 86400. Defaults to 600. A command that hasn't started gets up to 30 seconds more to start. The command keeps running after a timeout."

    static let configuration = CommandConfiguration(
        commandName: "wait",
        abstract: abstract,
        discussion: """
        Exits 0 when the command exited 0, 9 when it exited non-zero, and 10 \
        when the wait ended without an exit status (a timeout, a command \
        that never ran or a closed tab), with a reason on stderr; --json \
        carries exitCode, durationMs and waitResult, the same keys --wait \
        uses. A tab without a -c or --wait command, or an unknown \
        id, exits 4. With Keep terminals running on, Batty still knows the \
        command after it was quit and reopened, also if the command ended \
        meanwhile; a wait that ran when Batty quit fails, so call pane wait \
        again. When Batty can't tell whether the command still runs (a \
        --wait command after a relaunch, or a terminal helper that doesn't \
        answer), it says so and exits 4. After a relaunch the reply has no \
        command text.
        """
    )

    @Option(name: .long, help: ArgumentHelp(stringLiteral: PaneCommandTargetCLI.paneHelp))
    var pane: String?

    @Option(name: .long, help: ArgumentHelp(stringLiteral: PaneCommandTargetCLI.tabHelp))
    var tab: String?

    @Option(name: .long, help: ArgumentHelp(stringLiteral: timeoutDescription))
    var timeout: Double?

    @Flag(name: .long, help: "Emit JSON (sessionID, paneID, tabID, command, exitCode, durationMs, waitResult).")
    var json = false

    nonisolated static func timeoutError(_ timeout: Double?) -> String? {
        guard let timeout, let error = WaitTimeout.validationError(timeout) else { return nil }
        return "--timeout \(error)"
    }

    nonisolated static func clientTimeout(_ timeout: Double?) -> TimeInterval {
        CommandWaitCLI.clientTimeout(wait: true, timeout: timeout)
    }

    nonisolated func run() throws {
        let target = try PaneCommandTargetCLI.parse(pane: pane, tab: tab, verb: "pane wait")
        if let message = Self.timeoutError(timeout) {
            fputs("batty: \(message)\n", stderr)
            throw ExitCode.failure
        }
        let seconds = timeout ?? CommandWaitDefaults.timeoutSeconds
        let endpoint = try resolveProjectAppEndpoint()
        let reply = try unwrapBellOutcome(AppServiceClient.paneWait(
            endpoint: endpoint,
            request: PaneWaitRequest(paneID: target.paneID, tabID: target.tabID, waitTimeoutSeconds: seconds),
            timeout: Self.clientTimeout(timeout)))
        if json { try printBellJSON(reply, what: "pane wait") }
        let outcome = CommandWaitCLI.exit(for: reply.waitResult, exitCode: reply.exitCode, timeoutSeconds: seconds)
        if let message = outcome.message { fputs("batty: \(message)\n", stderr) }
        if outcome.status != 0 { throw ExitCode(outcome.status) }
    }
}

struct PaneStateCommand: ParsableCommand {
    static let abstract = "Report whether the command a Pane's Tab was started with is pending, running or exited, with its exit status and duration. Only observes; never sends input."

    static let configuration = CommandConfiguration(
        commandName: "state",
        abstract: abstract,
        discussion: """
        Prints one line: none, pending, running since <time>, exited N after \
        S s, or not run. --pane alone reads the pane's only command tab, or \
        its active tab (none) when it has no command. Exits 0 whatever the \
        state; an unknown id exits 4, and so does a command of which Batty \
        can't tell whether it still runs, which happens only after Batty was \
        reopened or lost its terminal helper. A server's terminal Tab reports none, \
        as `none (server <name>: <state>[, pid N])`, with the server in the \
        reply's server field; use batty server wait or server list for it.
        """
    )

    @Option(name: .long, help: ArgumentHelp(stringLiteral: PaneCommandTargetCLI.paneHelp))
    var pane: String?

    @Option(name: .long, help: ArgumentHelp(stringLiteral: PaneCommandTargetCLI.tabHelp))
    var tab: String?

    @Flag(name: .long, help: "Emit JSON instead of plain text.")
    var json = false

    nonisolated func run() throws {
        let target = try PaneCommandTargetCLI.parse(pane: pane, tab: tab, verb: "pane state")
        let endpoint = try resolveProjectAppEndpoint()
        let reply = try unwrapBellOutcome(AppServiceClient.paneState(
            endpoint: endpoint, request: PaneStateRequest(paneID: target.paneID, tabID: target.tabID), timeout: 3.0))
        if json {
            try printBellJSON(reply, what: "pane state")
        } else {
            print(PaneStateCLI.line(for: reply, calendar: .current, locale: .current))
        }
    }
}

nonisolated enum PaneStateCLI {
    static func line(for reply: PaneStateReply, calendar: Calendar, locale: Locale) -> String {
        switch reply.state {
        case .none:
            guard let server = reply.server else { return "none" }
            return "none (server \(server.name): \(server.state.rawValue)" + (server.pid.map { ", pid \($0)" } ?? "") + ")"
        case .pending: return "pending"
        case .notRun: return "not run"
        case .running:
            guard let raw = reply.startedAt, let date = try? Date.ISO8601FormatStyle().parse(raw) else { return "running" }
            var style = Date.FormatStyle(date: .omitted, time: .standard, locale: locale, calendar: calendar, timeZone: calendar.timeZone)
            style.calendar = calendar
            return "running since \(date.formatted(style))"
        case .exited:
            var line = "exited " + (reply.exitCode.map(String.init) ?? "with an unknown status")
            if let ms = reply.durationMs {
                line += " after " + String(format: "%.1f s", locale: Locale(identifier: "en_US_POSIX"), Double(ms) / 1000)
            }
            return line
        }
    }
}

extension PaneWaitCommand: CapabilitiesDescribable {
    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload {
        var properties = PaneCommandTargetCLI.targetProperties()
        properties["json"] = CapabilitiesPropertyPayload(cliKind: .flag, names: ["--json"], type: "boolean", description: "Emit JSON (sessionID, paneID, tabID, command, exitCode, durationMs, waitResult).", required: false, defaultValue: "false")
        properties["timeout"] = CapabilitiesPropertyPayload(cliKind: .option, names: ["--timeout"], type: "number", description: timeoutDescription, required: false, defaultValue: "600", maximum: Int(WaitTimeout.maximumSeconds))
        return CapabilitiesInputSchemaPayload(properties: properties)
    }
}

extension PaneStateCommand: CapabilitiesDescribable {
    nonisolated static var agentNotes: String? { "state is about the command the Tab was started with (-c or --wait). A server's terminal Tab reports none; use server_wait or server_list for it." }

    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload {
        CapabilitiesInputSchemaPayload(properties: PaneCommandTargetCLI.targetProperties())
    }
}

extension PaneWaitCommand: RemotePaneCommand {
    nonisolated func run(in remote: RemotePane) throws { try remote.wait(pane: pane, tab: tab, timeout: timeout, json: json) }
}

extension PaneStateCommand: RemotePaneCommand {
    nonisolated func run(in remote: RemotePane) throws { try remote.state(pane: pane, tab: tab, json: json) }
}
