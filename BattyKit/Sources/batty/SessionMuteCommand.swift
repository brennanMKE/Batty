// SessionMuteCommand.swift

import ArgumentParser
import BattyCLICore
import BattyXPCCore
import Foundation

/// `batty session mute|unmute` (#0704): the Sidebar's Mute/Unmute
/// Notifications. Unlike `session remind`, no focused-Session fallback.
struct SessionMuteCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mute",
        abstract: "Mute a session's notifications.",
        discussion: "New bells from the session add no Bell Feed row; existing rows stay. Muting a muted session succeeds. An unknown session id exits 4."
    )

    static let noSessionOutsideBattyMessage = "run inside a Batty Pane or pass --session"

    @Option(name: .long, help: "Session id. Defaults to BATTY_SESSION_ID.")
    var session: String?

    @Flag(name: .long, help: "Emit JSON instead of plain text.")
    var json = false

    nonisolated static func resolveSessionID(flag: String?, environment: [String: String]) throws -> UUID {
        switch BattyTargetResolver.resolve(flag: flag, environmentKey: .sessionID, environment: environment) {
        case .success(let id?):
            return id
        case .success(nil):
            throw ValidationError(noSessionOutsideBattyMessage)
        case .failure(.malformedFlag(let raw)):
            throw ValidationError("invalid --session id: \(raw)")
        }
    }

    nonisolated func run() throws {
        try runSessionMute(muted: true, sessionFlag: session, json: json)
    }
}

struct SessionUnmuteCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "unmute",
        abstract: "Unmute a session's notifications.",
        discussion: "Bells dropped while muted don't come back. An unknown session id exits 4."
    )

    @Option(name: .long, help: "Session id. Defaults to BATTY_SESSION_ID.")
    var session: String?

    @Flag(name: .long, help: "Emit JSON instead of plain text.")
    var json = false

    nonisolated func run() throws {
        try runSessionMute(muted: false, sessionFlag: session, json: json)
    }
}

nonisolated func runSessionMute(muted: Bool, sessionFlag: String?, json: Bool) throws {
    let sessionID = try SessionMuteCommand.resolveSessionID(flag: sessionFlag, environment: ProcessInfo.processInfo.environment)
    let endpoint = try resolveProjectAppEndpoint()
    let reply = try unwrapBellOutcome(AppServiceClient.sessionMute(
        endpoint: endpoint, request: SessionMuteRequest(sessionID: sessionID, muted: muted), timeout: 3.0))
    if json { try printBellJSON(reply, what: "session mute") }
}

private nonisolated let sessionMuteSchema = CapabilitiesInputSchemaPayload(
    properties: [
        "session": CapabilitiesPropertyPayload(cliKind: .option, names: ["--session"], type: "string", description: "Session id. Defaults to BATTY_SESSION_ID.", required: false),
        "json": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--json"], type: "boolean", description: "Emit JSON instead of plain text.", required: false, defaultValue: "false"),
    ]
)

extension SessionMuteCommand: CapabilitiesDescribable {
    nonisolated static var agentNotes: String? { "New bells from the Session add no Bell Feed row and no notification; rows already in the Feed stay. Muting a muted Session succeeds." }

    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload { sessionMuteSchema }
}

extension SessionUnmuteCommand: CapabilitiesDescribable {
    nonisolated static var agentNotes: String? { "Bells dropped while muted don't come back." }

    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload { sessionMuteSchema }
}
