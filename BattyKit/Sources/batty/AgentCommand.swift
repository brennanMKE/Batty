// AgentCommand.swift

import ArgumentParser
import BattyCLICore
import BattyXPCCore
import Foundation

/// `batty agent`: agent-integration verbs.
struct AgentNounCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "agent",
        abstract: "Set up AI coding agents to use Batty.",
        subcommands: [AgentInstallCommand.self, AgentContextCommand.self]
    )
}

/// `batty agent install`: installs the bundled skill and MCP server for every
/// detected agent host, and optionally the Batty section of a project's agent file.
struct AgentInstallCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "install",
        abstract: "Install the Batty skill and MCP server for Claude Code, Codex, Cursor and OpenCode."
    )

    @Flag(name: .long, help: "Print what would be installed and write nothing.")
    var dryRun = false

    @Option(name: .long, help: "Also add a Batty section to this project's AGENTS.md or CLAUDE.md.")
    var project: String?

    @Flag(name: .long, help: "Write the project section without asking (required when not interactive).")
    var yes = false

    nonisolated func validate() throws {
        try refuseEmpty([(project, "--project")])
    }

    nonisolated func run() throws {
        guard let executable = Bundle.main.executableURL,
              let identity = AgentGuidanceIdentity.fromBundledCLI(executableURL: executable, isBeta: ServiceNames.current == .beta)
        else {
            fputs("batty: agent install must be run from the batty inside Batty.app\n", stderr)
            throw ExitCode.failure
        }
        let installer = AgentGuidanceInstaller(
            // `$HOME` first, as the shell installer does; `homeDirectoryForCurrentUser` ignores it.
            homeDirectory: ProcessInfo.processInfo.environment["HOME"].map { URL(filePath: $0, directoryHint: .isDirectory) }
                ?? FileManager.default.homeDirectoryForCurrentUser,
            environment: ProcessInfo.processInfo.environment,
            commandRunner: AgentGuidanceInstaller.processRunner
        )
        let plan = installer.plan(identity: identity)
        var failed = false
        if dryRun {
            print("(dry run — nothing will be written)")
            print(plan.render())
        } else {
            print(plan.render().components(separatedBy: "\n").first ?? "")
            let report = installer.apply(plan)
            print(report.render())
            failed = report.hasFailures
        }
        if let project {
            failed = !Self.addSnippet(projectPath: project, dryRun: dryRun, yes: yes) || failed
        }
        if failed { throw ExitCode.failure }
    }

    /// `confirm` asks the user; nil when there is no terminal to ask on.
    nonisolated static func addSnippet(
        projectPath: String,
        dryRun: Bool,
        yes: Bool,
        confirm: (() -> Bool)? = isatty(STDIN_FILENO) != 0 ? { Self.askToWrite() } : nil,
        print: (String) -> Void = { Swift.print($0) },
        printError: (String) -> Void = { fputs($0 + "\n", stderr) }
    ) -> Bool {
        guard let resolved = PathArgument.absolute(projectPath, currentDirectory: FileManager.default.currentDirectoryPath) else {
            printError("batty: \(EmptyArgument.message(projectPath, "--project") ?? "")")
            return false
        }
        let directory = URL(filePath: resolved, directoryHint: .isDirectory)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path(percentEncoded: false), isDirectory: &isDirectory), isDirectory.boolValue else {
            printError("batty: --project \(projectPath) is not a directory")
            return false
        }
        let change: ProjectAgentSnippet.Change
        do {
            change = try ProjectAgentSnippet.change(in: directory)
        } catch {
            printError("batty: \(error.description)")
            return false
        }
        let path = change.file.path(percentEncoded: false)
        if change.newText == change.existing {
            print("Project: \(path) already has the current Batty section.")
            return true
        }
        print("Project: \(change.existing == nil ? "create" : "update") \(path) with:")
        print(ProjectAgentSnippet.block)
        switch ProjectAgentSnippet.confirmationRequired(isTTY: confirm != nil, yes: yes, dryRun: dryRun) {
        case .preview:
            return true
        case .refuse:
            printError("batty: not writing \(change.file.lastPathComponent) without confirmation; pass --yes when not interactive")
            return false
        case .prompt:
            guard confirm?() == true else {
                print("Left unchanged.")
                return true
            }
        case .write:
            break
        }
        do {
            try change.write()
            print("Wrote \(path).")
            return true
        } catch {
            printError("batty: could not write \(path): \(error.localizedDescription)")
            return false
        }
    }

    private nonisolated static func askToWrite() -> Bool {
        print("Write it? [y/N] ", terminator: "")
        return readLine()?.lowercased().hasPrefix("y") ?? false
    }
}

extension AgentInstallCommand: CapabilitiesDescribable {
    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload {
        CapabilitiesInputSchemaPayload(properties: [
            "dry-run": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--dry-run"], type: "boolean", description: "Print what would be installed and write nothing.", required: false, defaultValue: "false"),
            "project": CapabilitiesPropertyPayload(cliKind: .option, names: ["--project"], type: "string", description: "Also add a Batty section to this project's AGENTS.md or CLAUDE.md.", required: false),
            "yes": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--yes"], type: "boolean", description: "Write the project section without asking (required when not interactive).", required: false, defaultValue: "false"),
        ])
    }
}

/// `batty agent context`: tells an AI agent it is in a Batty Pane, from `BATTY_*` alone, or in a remote terminal, from `BELFRY_*`.
struct AgentContextCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "context",
        abstract: "Print a note telling an AI agent it is in a Batty Pane, from BATTY_* alone."
    )

    @Flag(name: .long, help: "Emit JSON instead of a plain-text note.")
    var json = false

    nonisolated func run() {
        let output = AgentContextNote.render(
            environment: ProcessInfo.processInfo.environment,
            cliName: ServiceNames.current.cliCommandName,
            json: json
        )
        if let stdout = output.stdout { print(stdout) }
        if let stderr = output.stderr { fputs(stderr + "\n", Foundation.stderr) }
    }
}

extension AgentContextCommand: CapabilitiesDescribable {
    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload {
        CapabilitiesInputSchemaPayload(properties: [
            "json": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--json"], type: "boolean", description: "Emit JSON instead of a plain-text note.", required: false, defaultValue: "false"),
        ])
    }
}
