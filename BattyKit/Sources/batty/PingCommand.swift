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

    nonisolated func run() throws {
        let outcome = BrokerPingClient.ping(timeout: 3.0)
        let environment = ProcessInfo.processInfo.environment
        let line = AgentContextNote.pingLine(reachable: outcome.reachable, message: outcome.message, environment: environment)
        guard outcome.reachable else {
            fputs(line + "\n", stderr)
            throw ExitCode(XPCExitCode.brokerUnreachable)
        }
        print(line)
    }
}

extension PingCommand: CapabilitiesDescribable {
    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload { .empty }
}
