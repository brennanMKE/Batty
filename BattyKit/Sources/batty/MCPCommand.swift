// MCPCommand.swift

import ArgumentParser
import BattyCLICore
import BattyXPCCore
import Foundation

/// `batty mcp`: serves the verbs `batty capabilities` lists as MCP tools over
/// stdin/stdout, until stdin closes: a core set at start-up (every tool for
/// Claude Code), the rest in groups an agent loads with `batty_tools`.
struct MCPCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mcp",
        abstract: "Serve this CLI's verbs as MCP tools over stdin/stdout: a core set (every tool for Claude Code), with the rest in groups an agent loads with batty_tools."
    )

    @Flag(name: .customLong("all-tools"), help: "List every tool at start instead of the core set (Claude Code always gets every tool); agents otherwise load servers, projects and bells with batty_tools.")
    var allTools = false

    nonisolated func run() throws {
        guard let executableURL = Bundle.main.executableURL else {
            fputs("batty: cannot locate this executable to run tools\n", stderr)
            throw ExitCode.failure
        }
        let environment = ProcessInfo.processInfo.environment
        let payload = CapabilitiesCommand.buildPayload(channelIsBuilt: CapabilitiesCommand.channelIsBuilt(in: environment))
        let catalog = MCPToolCatalog(payload: payload)
        let startupGroups = MCPToolGroup.startupGroups(
            allToolsFlag: allTools,
            defaults: UserDefaults(suiteName: ServiceNames.current.appBundleIdentifier)
        )
        let cliName = ServiceNames.current.cliCommandName
        let server = MCPServer(
            catalog: catalog,
            runner: SubprocessToolRunner(executableURL: executableURL),
            serverName: ServiceNames.current.cliCommandName,
            serverVersion: payload.cliVersion,
            startupGroups: startupGroups,
            remoteTerminal: AgentContextNote.resolve(environment: environment).isRemoteTerminal,
            hasChannel: RemoteVerbTable.channelIsBuilt && BelfryTerminalContext.hasChannel(in: environment),
            updates: .live(executableURL: executableURL, environment: environment),
            instructions: { listing, client in
                MCPInstructions.text(environment: environment, listing: listing, client: client, cliName: cliName)
            }
        )
        // The root command is a blocking ParsableCommand, so bridge here.
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            await server.serve(input: .standardInput, output: .standardOutput)
            done.signal()
        }
        done.wait()
    }
}

extension MCPCommand: CapabilitiesDescribable {
    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload {
        CapabilitiesInputSchemaPayload(
            properties: [
                "all-tools": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--all-tools"], type: "boolean", description: "List every tool at start instead of the core set; Claude Code always gets every tool.", required: false, defaultValue: "false"),
            ]
        )
    }
}
