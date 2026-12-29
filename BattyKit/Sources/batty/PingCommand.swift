// PingCommand.swift

import ArgumentParser
import BattyCLICore
import BattyXPCCore
import Foundation

struct PingCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "ping",
        abstract: "Check whether the Batty broker is reachable."
    )

    @Option(name: .long, help: ArgumentHelp(RemoteTargetOption.help, visibility: ProjectWriteOptions.remoteOptionVisibility))
    var on: RemoteTargetOption?

    nonisolated func run() throws {
        let environment = ProcessInfo.processInfo.environment
        try run(environment: environment, channel: RemoteChannel.live(environment: environment))
    }

    nonisolated func run(
        environment: [String: String],
        channel: (any RemoteChannelTransport)?,
        ping: () -> (reachable: Bool, message: String?) = {
            let outcome = BrokerPingClient.ping(timeout: 3.0)
            return (outcome.reachable, outcome.message)
        },
        output: (String) -> Void = { print($0) },
        report: (String) -> Void = { fputs($0 + "\n", stderr) }
    ) throws {
        if on != .host, let client = RemoteClientStatus.report(environment: environment, channel: channel) {
            guard client.answers else {
                report(client.line)
                throw ExitCode(client.payload.exitCode)
            }
            output(client.line)
            return
        }
        let outcome = ping()
        let line = AgentContextNote.pingLine(reachable: outcome.reachable, message: outcome.message, environment: environment)
        guard outcome.reachable else {
            report(line)
            throw ExitCode(XPCExitCode.brokerUnreachable)
        }
        output(line)
    }
}

extension PingCommand: RemoteTargetCommand {}

extension PingCommand: CapabilitiesDescribable {
    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload { .empty }

    nonisolated static func capabilitiesInputSchema(flags: FeatureFlags) -> CapabilitiesInputSchemaPayload {
        capabilitiesInputSchema.addingRemoteTarget(flags: flags)
    }
}
