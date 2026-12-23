// AgentGuidanceInstallerTests.swift

import BattyCLICore
import Foundation
import os
import Testing

nonisolated final class RecordingCommandRunner: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<[[String]]>(initialState: [])
    let status: (URL, [String]) -> Int32

    init(status: @escaping (URL, [String]) -> Int32 = { _, _ in 0 }) {
        self.status = status
    }

    var calls: [[String]] { lock.withLock { $0 } }

    var runner: AgentGuidanceInstaller.CommandRunner {
        { [self] executable, arguments in
            lock.withLock { $0.append([executable.lastPathComponent] + arguments) }
            return AgentCommandResult(status: status(executable, arguments), stdout: "", stderr: "boom")
        }
    }
}

/// A fake home and a fake app bundle carrying the bundled skill.
nonisolated struct AgentInstallFixture {
    let root: URL
    let home: URL
    let fileManager = FileManager.default
    static let skill = "---\nname: batty-cli\ndescription: Drive Batty.\n---\n\n# Batty CLI\n"

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "batty-0647-\(UUID().uuidString)", directoryHint: .isDirectory)
        home = root.appending(path: "home", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    func identity(beta: Bool = false) throws -> AgentGuidanceIdentity {
        let app = root.appending(path: beta ? "Batty Beta.app" : "Batty.app", directoryHint: .isDirectory)
        let contents = app.appending(path: "Contents", directoryHint: .isDirectory)
        let skillDirectory = contents.appending(path: "Resources/AgentGuidance/skills/batty-cli", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: skillDirectory, withIntermediateDirectories: true)
        try Data(Self.skill.utf8).write(to: skillDirectory.appending(path: "SKILL.md"))
        let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleShortVersionString": "1.5.0"], format: .xml, options: 0)
        try plist.write(to: contents.appending(path: "Info.plist"))
        try fileManager.createDirectory(at: contents.appending(path: "Resources/bin"), withIntermediateDirectories: true)
        let cli = contents.appending(path: "Resources/bin/batty")
        fileManager.createFile(atPath: cli.path(percentEncoded: false), contents: Data())
        return try #require(AgentGuidanceIdentity.fromBundledCLI(executableURL: cli, isBeta: beta))
    }

    func mkdir(_ path: String) throws {
        try fileManager.createDirectory(at: home.appending(path: path, directoryHint: .isDirectory), withIntermediateDirectories: true)
    }

    func installer(
        runner: RecordingCommandRunner = RecordingCommandRunner(),
        environment: [String: String] = [:],
        executables: [String: URL] = [:]
    ) -> AgentGuidanceInstaller {
        AgentGuidanceInstaller(
            homeDirectory: home,
            environment: environment,
            commandRunner: runner.runner,
            executableLookup: { executables[$0] }
        )
    }

    func read(_ path: String) -> String? {
        try? String(contentsOf: home.appending(path: path), encoding: .utf8)
    }

    func json(_ path: String) throws -> [String: Any] {
        let data = try Data(contentsOf: home.appending(path: path))
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func cleanUp() {
        try? fileManager.removeItem(at: root)
    }
}

nonisolated struct AgentGuidanceInstallerTests {
    private let claude = URL(filePath: "/fake/bin/claude")

    private func skillCopies(_ plan: AgentInstallPlan) -> [AgentHost] {
        plan.actions.compactMap { if case let .copySkill(host, _) = $0 { host } else { nil } }
    }

    @Test func dryRunPlanListsEveryDetectedHostAndWritesNothing() throws {
        let fixture = try AgentInstallFixture()
        defer { fixture.cleanUp() }
        try fixture.mkdir(".cursor")
        try fixture.mkdir(".codex")
        let runner = RecordingCommandRunner()
        let before = try FileManager.default.contentsOfDirectory(atPath: fixture.home.path(percentEncoded: false))
        let plan = fixture.installer(runner: runner, executables: ["claude": claude]).plan(identity: try fixture.identity())
        #expect(plan.hosts == [.claudeCode, .cursor, .codex, .crossTool])
        #expect(plan.render().contains(".cursor/skills/batty-cli"))
        #expect(plan.render().contains(".codex/config.toml"))
        #expect(runner.calls.isEmpty)
        #expect(fixture.read(".codex/config.toml") == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.home.path(percentEncoded: false)) == before)
    }

    @Test func dryRunSummaryNamesTheSessionStartHook() throws {
        let fixture = try AgentInstallFixture()
        defer { fixture.cleanUp() }
        let runner = RecordingCommandRunner()
        let plan = fixture.installer(runner: runner, executables: ["claude": claude]).plan(identity: try fixture.identity())
        let stage = try #require(plan.actions.first { if case .stageMarketplace = $0 { true } else { false } })
        #expect(stage.summary.contains("SessionStart hook"))
        #expect(stage.summary.contains("agent context"))
        #expect(plan.render().contains("SessionStart hook"))
        #expect(plan.render().contains("agent context"))
        #expect(runner.calls.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: fixture.home.appending(path: "Library/Application Support").path(percentEncoded: false)))
    }

    @Test(arguments: [
        "{ \"hooks\" :{\"SessionStart\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"echo mine\"}]}]},\n\t\"model\":\"opus\"  }\n",
        "",
        "{\"hooks\":",
    ])
    func claudeInstallLeavesSettingsJSONByteForByte(contents: String) throws {
        let fixture = try AgentInstallFixture()
        defer { fixture.cleanUp() }
        try fixture.mkdir(".claude")
        let settings = fixture.home.appending(path: ".claude/settings.json")
        let original = Data(contents.utf8)
        try original.write(to: settings)
        let installer = fixture.installer(executables: ["claude": claude])
        let identity = try fixture.identity()
        for _ in 0..<2 {
            #expect(!installer.apply(installer.plan(identity: identity)).hasFailures)
            #expect(try Data(contentsOf: settings) == original)
        }
        _ = installer.apply(installer.removalPlan(identity: identity, hosts: [.claudeCode]))
        #expect(try Data(contentsOf: settings) == original)
        let names = try FileManager.default.contentsOfDirectory(atPath: fixture.home.appending(path: ".claude").path(percentEncoded: false))
        #expect(names.filter { $0.hasPrefix("settings.json") } == ["settings.json"])
    }

    @Test func detectsHostsFromHomeDirectoriesAndEnvironment() throws {
        let fixture = try AgentInstallFixture()
        defer { fixture.cleanUp() }
        try fixture.mkdir(".claude")
        try fixture.mkdir(".cursor")
        try fixture.mkdir("xdg/opencode")
        try fixture.mkdir("codexhome")
        let environment = [
            "XDG_CONFIG_HOME": fixture.home.appending(path: "xdg").path(percentEncoded: false),
            "CODEX_HOME": fixture.home.appending(path: "codexhome").path(percentEncoded: false),
        ]
        let plan = fixture.installer(environment: environment).plan(identity: try fixture.identity())
        #expect(plan.hosts == [.claudeCode, .openCode, .cursor, .codex, .crossTool])
        #expect(plan.actions.contains(.copySkill(host: .codex, destination: fixture.home.appending(path: "codexhome/skills/batty-cli", directoryHint: .isDirectory))))
        #expect(plan.actions.contains(.copySkill(host: .openCode, destination: fixture.home.appending(path: "xdg/opencode/skills/batty-cli", directoryHint: .isDirectory))))
    }

    @Test func installNeverTouchesGlobalInstructionFiles() throws {
        let fixture = try AgentInstallFixture()
        defer { fixture.cleanUp() }
        for directory in [".claude", ".codex", ".config/opencode", ".cursor"] {
            try fixture.mkdir(directory)
        }
        let sentinel = Data("## Batty\nhand-written\n".utf8)
        let files = [".claude/CLAUDE.md", ".codex/AGENTS.md", ".config/opencode/AGENTS.md"]
        for file in files {
            try sentinel.write(to: fixture.home.appending(path: file))
        }
        let installer = fixture.installer(runner: RecordingCommandRunner(), executables: ["claude": claude])
        let plan = installer.plan(identity: try fixture.identity())
        let rendered = plan.render()
        for fragment in ["CLAUDE.md", ".codex/AGENTS.md", "opencode/AGENTS.md"] {
            #expect(!rendered.contains(fragment))
        }
        _ = installer.apply(plan)
        for file in files {
            #expect(try Data(contentsOf: fixture.home.appending(path: file)) == sentinel)
        }
        let backups = fixture.home.appending(path: "Library/Application Support/Batty/AgentGuidanceBackups", directoryHint: .isDirectory)
        let backedUp = (FileManager.default.enumerator(atPath: backups.path(percentEncoded: false))?.allObjects as? [String]) ?? []
        #expect(!backedUp.contains { $0.hasSuffix("CLAUDE.md") || $0.hasSuffix("AGENTS.md") })
    }

    @Test(arguments: [false, true])
    func stagedMarketplaceUsesVariantNames(beta: Bool) throws {
        let fixture = try AgentInstallFixture()
        defer { fixture.cleanUp() }
        let installer = fixture.installer(executables: ["claude": claude])
        let identity = try fixture.identity(beta: beta)
        _ = installer.apply(installer.plan(identity: identity))
        let support = beta ? "Library/Application Support/Batty Beta/AgentPlugin" : "Library/Application Support/Batty/AgentPlugin"
        let marketplace = try fixture.json("\(support)/.claude-plugin/marketplace.json")
        #expect(marketplace["name"] as? String == (beta ? "batty-beta-local" : "batty-local"))
        let plugin = beta ? "batty-beta" : "batty"
        let manifest = try fixture.json("\(support)/\(plugin)/.claude-plugin/plugin.json")
        #expect(manifest["name"] as? String == plugin)
        #expect(fixture.read("\(support)/\(plugin)/skills/batty-cli/SKILL.md") == AgentInstallFixture.skill)
    }

    @Test func pluginMCPEntryRunsTheBundledCLIWithMcp() throws {
        let fixture = try AgentInstallFixture()
        defer { fixture.cleanUp() }
        let installer = fixture.installer(executables: ["claude": claude])
        let identity = try fixture.identity()
        _ = installer.apply(installer.plan(identity: identity))
        let mcp = try fixture.json("Library/Application Support/Batty/AgentPlugin/batty/.mcp.json")
        let server = try #require((mcp["mcpServers"] as? [String: Any])?["batty"] as? [String: Any])
        #expect(server["command"] as? String == identity.cliExecutablePath)
        #expect(identity.cliExecutablePath.hasSuffix("Batty.app/Contents/Resources/bin/batty"))
        #expect(server["args"] as? [String] == ["mcp"])
    }

    @Test func pluginVersionIsTheCLIVersion() throws {
        let fixture = try AgentInstallFixture()
        defer { fixture.cleanUp() }
        let installer = fixture.installer(executables: ["claude": claude])
        _ = installer.apply(installer.plan(identity: try fixture.identity()))
        let manifest = try fixture.json("Library/Application Support/Batty/AgentPlugin/batty/.claude-plugin/plugin.json")
        #expect(manifest["version"] as? String == "1.5.0")
    }

    @Test func claudeCodeInstallRunsMarketplaceAddThenPluginInstall() throws {
        let fixture = try AgentInstallFixture()
        defer { fixture.cleanUp() }
        let runner = RecordingCommandRunner()
        let installer = fixture.installer(runner: runner, executables: ["claude": claude])
        let report = installer.apply(installer.plan(identity: try fixture.identity()))
        let marketplace = installer.marketplaceDirectory(for: try fixture.identity()).path(percentEncoded: false)
        #expect(runner.calls == [
            ["claude", "plugin", "marketplace", "add", marketplace],
            ["claude", "plugin", "install", "batty@batty-local"],
        ])
        #expect(!report.hasFailures)
    }

    @Test func claudeCodeRerunUpdatesInPlace() throws {
        let fixture = try AgentInstallFixture()
        defer { fixture.cleanUp() }
        let runner = RecordingCommandRunner()
        let installer = fixture.installer(runner: runner, executables: ["claude": claude])
        let identity = try fixture.identity()
        _ = installer.apply(installer.plan(identity: identity))
        let second = installer.apply(installer.plan(identity: identity))
        #expect(!second.hasFailures)
        // Both claude commands are idempotent (checked against claude 2.x), so a re-run repeats them.
        #expect(runner.calls.count == 4)
        #expect(Array(runner.calls[2...]) == Array(runner.calls[..<2]))
        #expect(second.entries.contains { $0.outcome == .unchanged })
        let hooks = try fixture.json("Library/Application Support/Batty/AgentPlugin/batty/hooks/hooks.json")
        let sessionStart = try #require((hooks["hooks"] as? [String: Any])?["SessionStart"] as? [[String: Any]])
        #expect(sessionStart.count == 1)
        #expect((sessionStart.first?["hooks"] as? [[String: Any]])?.count == 1)
    }

    @Test(arguments: [false, true])
    func pluginSessionStartHookRunsAgentContext(beta: Bool) throws {
        let fixture = try AgentInstallFixture()
        defer { fixture.cleanUp() }
        let installer = fixture.installer(executables: ["claude": claude])
        let identity = try fixture.identity(beta: beta)
        _ = installer.apply(installer.plan(identity: identity))
        let support = beta ? "Library/Application Support/Batty Beta/AgentPlugin" : "Library/Application Support/Batty/AgentPlugin"
        let plugin = beta ? "batty-beta" : "batty"
        let file = try fixture.json("\(support)/\(plugin)/hooks/hooks.json")
        #expect(Set(file.keys) == ["description", "hooks"])
        let hooks = try #require(file["hooks"] as? [String: Any])
        #expect(Set(hooks.keys) == ["SessionStart"])
        let groups = try #require(hooks["SessionStart"] as? [[String: Any]])
        #expect(groups.count == 1)
        #expect(groups.first?["matcher"] == nil)
        let entries = try #require(groups.first?["hooks"] as? [[String: Any]])
        #expect(entries.count == 1)
        let hook = try #require(entries.first)
        #expect(hook["type"] as? String == "command")
        #expect(hook["timeout"] as? Int == 10)
        #expect(hook["command"] as? String == "'\(identity.cliExecutablePath)' agent context")
        if beta { #expect(identity.cliExecutablePath.contains("Batty Beta.app")) }
    }

    @Test func sessionStartHookCommandQuotesForShell() {
        #expect(AgentGuidanceInstaller.sessionStartHookCommand(cliExecutablePath: "/A/Batty Beta.app/x/batty") == "'/A/Batty Beta.app/x/batty' agent context")
        #expect(AgentGuidanceInstaller.sessionStartHookCommand(cliExecutablePath: "/A/It's.app/batty") == "'/A/It'\\''s.app/batty' agent context")
    }

    @Test func missingClaudeBinaryStagesAndPrintsTheCommands() throws {
        let fixture = try AgentInstallFixture()
        defer { fixture.cleanUp() }
        try fixture.mkdir(".claude")
        let runner = RecordingCommandRunner()
        let installer = fixture.installer(runner: runner)
        let plan = installer.plan(identity: try fixture.identity())
        let printed = plan.actions.compactMap { if case let .printClaudeCommands(commands) = $0 { commands } else { nil } }.first
        #expect(printed?.count == 2)
        #expect(printed?.last == "claude plugin install batty@batty-local")
        _ = installer.apply(plan)
        #expect(runner.calls.isEmpty)
        #expect(fixture.read("Library/Application Support/Batty/AgentPlugin/.claude-plugin/marketplace.json") != nil)
    }

    @Test func claudeIsFoundOutsidePATH() throws {
        let fixture = try AgentInstallFixture()
        defer { fixture.cleanUp() }
        try fixture.mkdir(".local/bin")
        let claude = fixture.home.appending(path: ".local/bin/claude")
        FileManager.default.createFile(atPath: claude.path(percentEncoded: false), contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])
        let lookup = AgentGuidanceInstaller.pathLookup(homeDirectory: fixture.home, environment: ["PATH": "/nonexistent"])
        #expect(lookup("claude")?.standardizedFileURL == claude.standardizedFileURL)
    }

    @Test func skillCopyReplacesADifferentCopyAndBacksItUpOutsideTheSkillsRoot() throws {
        let fixture = try AgentInstallFixture()
        defer { fixture.cleanUp() }
        try fixture.mkdir(".agents/skills/batty-cli")
        try Data("old".utf8).write(to: fixture.home.appending(path: ".agents/skills/batty-cli/SKILL.md"))
        let installer = fixture.installer()
        let report = installer.apply(installer.plan(identity: try fixture.identity()))
        #expect(!report.hasFailures)
        #expect(fixture.read(".agents/skills/batty-cli/SKILL.md") == AgentInstallFixture.skill)
        let skillsRoot = try FileManager.default.contentsOfDirectory(atPath: fixture.home.appending(path: ".agents/skills").path(percentEncoded: false))
        #expect(skillsRoot == ["batty-cli"])
        let backups = fixture.home.appending(path: "Library/Application Support/Batty/AgentGuidanceBackups")
        let stamps = try FileManager.default.contentsOfDirectory(atPath: backups.path(percentEncoded: false))
        let stamp = try #require(stamps.first)
        #expect(fixture.read("Library/Application Support/Batty/AgentGuidanceBackups/\(stamp)/agents/batty-cli/SKILL.md") == "old")
    }

    @Test func identicalSkillIsNotRewritten() throws {
        let fixture = try AgentInstallFixture()
        defer { fixture.cleanUp() }
        let installer = fixture.installer()
        let identity = try fixture.identity()
        _ = installer.apply(installer.plan(identity: identity))
        let second = installer.apply(installer.plan(identity: identity))
        #expect(second.entries.map(\.outcome) == [.unchanged])
        #expect(!FileManager.default.fileExists(atPath: fixture.home.appending(path: "Library/Application Support/Batty/AgentGuidanceBackups").path(percentEncoded: false)))
    }

    @Test func betaSkillDirectoryAndFrontmatterNameAreRenamed() throws {
        let fixture = try AgentInstallFixture()
        defer { fixture.cleanUp() }
        let installer = fixture.installer()
        _ = installer.apply(installer.plan(identity: try fixture.identity(beta: true)))
        let text = try #require(fixture.read(".agents/skills/batty-beta-cli/SKILL.md"))
        #expect(text.contains("\nname: batty-beta-cli\n"))
        #expect(!text.contains("\nname: batty-cli\n"))
    }

    @Test func cursorMCPEntryIsMergedKeepingOtherServers() throws {
        let fixture = try AgentInstallFixture()
        defer { fixture.cleanUp() }
        try fixture.mkdir(".cursor")
        try Data(#"{"mcpServers":{"other":{"command":"x"}},"theme":"dark","temperature":0.2}"#.utf8).write(to: fixture.home.appending(path: ".cursor/mcp.json"))
        let installer = fixture.installer()
        let identity = try fixture.identity()
        _ = installer.apply(installer.plan(identity: identity))
        let config = try fixture.json(".cursor/mcp.json")
        let servers = try #require(config["mcpServers"] as? [String: Any])
        #expect(servers["other"] != nil)
        #expect((servers["batty"] as? [String: Any])?["command"] as? String == identity.cliExecutablePath)
        #expect(config["theme"] as? String == "dark")
        let raw = try #require(fixture.read(".cursor/mcp.json"))
        #expect(raw.contains("0.2"))
        #expect(!raw.contains("0.200"))
        let backups = fixture.home.appending(path: "Library/Application Support/Batty/AgentGuidanceBackups")
        let stamp = try #require(try FileManager.default.contentsOfDirectory(atPath: backups.path(percentEncoded: false)).first)
        #expect(fixture.read("Library/Application Support/Batty/AgentGuidanceBackups/\(stamp)/cursor/mcp.json")?.contains("\"other\"") == true)
    }

    @Test func openCodeConfigThatIsNotStrictJSONIsLeftAloneAndReported() throws {
        let fixture = try AgentInstallFixture()
        defer { fixture.cleanUp() }
        try fixture.mkdir(".config/opencode")
        let jsonc = "{\n  // my settings\n  \"mcp\": {}\n}\n"
        try Data(jsonc.utf8).write(to: fixture.home.appending(path: ".config/opencode/opencode.json"))
        let installer = fixture.installer()
        let report = installer.apply(installer.plan(identity: try fixture.identity()))
        #expect(fixture.read(".config/opencode/opencode.json") == jsonc)
        let outcome = report.entries.first { if case .mergeMCPEntry(.openCode, _, _, _) = $0.action { true } else { false } }?.outcome
        guard case let .manual(text)? = outcome else {
            Issue.record("expected a manual outcome, got \(String(describing: outcome))")
            return
        }
        #expect(text.contains("\"batty\""))
    }

    private func backups(_ fixture: AgentInstallFixture) -> [String] {
        let dir = fixture.home.appending(path: "Library/Application Support/Batty/AgentGuidanceBackups")
        return (try? FileManager.default.contentsOfDirectory(atPath: dir.path(percentEncoded: false))) ?? []
    }

    private func codexConfig(_ fixture: AgentInstallFixture) -> URL {
        fixture.home.appending(path: ".codex/config.toml")
    }

    private func configBytes(_ fixture: AgentInstallFixture) -> [UInt8]? {
        (try? Data(contentsOf: codexConfig(fixture))).map { Array($0) }
    }

    private func backupURL(_ fixture: AgentInstallFixture) -> URL {
        fixture.home.appending(path: "Library/Application Support/Batty/AgentGuidanceBackups/\(backups(fixture).first ?? "")/codex/config.toml")
    }

    private func outcome(_ report: AgentInstallReport) -> AgentInstallOutcome? {
        report.entries.first { if case .writeCodexMCPBlock = $0.action { true } else { false } }?.outcome
    }

    private static let codexFixture = "# top comment\nmodel = \"o3\"\n\n[mcp_servers.other]\ncommand = \"x\"  # keep\n\n[profiles.x]\nk = 1\n"

    @Test func codexBlockIsAppendedKeepingOtherTablesByteForByte() throws {
        let fixture = try AgentInstallFixture()
        defer { fixture.cleanUp() }
        try fixture.mkdir(".codex")
        try Data(Self.codexFixture.utf8).write(to: codexConfig(fixture))
        let installer = fixture.installer()
        let identity = try fixture.identity()
        let report = installer.apply(installer.plan(identity: identity))
        guard case .done? = outcome(report) else { Issue.record("expected done"); return }
        #expect(configBytes(fixture) == Array((Self.codexFixture + "\n" + CodexConfigBlock.block(identity: identity)).utf8))
        #expect(backups(fixture).count == 1)
        #expect(try Data(contentsOf: backupURL(fixture)) == Data(Self.codexFixture.utf8))
    }

    @Test func codexRerunReplacesOnlyItsMarkedBlock() throws {
        let fixture = try AgentInstallFixture()
        defer { fixture.cleanUp() }
        try fixture.mkdir(".codex")
        try Data(Self.codexFixture.utf8).write(to: codexConfig(fixture))
        let installer = fixture.installer()
        let identity = try fixture.identity()
        _ = installer.apply(installer.plan(identity: identity))
        let tail = "\n[profiles.after]\nk = 2\n"
        let edited = try #require(fixture.read(".codex/config.toml"))
            .replacingOccurrences(of: identity.cliExecutablePath, with: "/hand/edited") + tail
        try Data(edited.utf8).write(to: codexConfig(fixture))
        _ = installer.apply(installer.plan(identity: identity))
        #expect(configBytes(fixture) == Array((Self.codexFixture + "\n" + CodexConfigBlock.block(identity: identity) + tail).utf8))
    }

    @Test func codexRerunAddsTheBelfryNamesToAnOlderBlock() throws {
        let fixture = try AgentInstallFixture()
        defer { fixture.cleanUp() }
        try fixture.mkdir(".codex")
        let installer = fixture.installer()
        let identity = try fixture.identity()
        let current = CodexConfigBlock.block(identity: identity)
        let older = current.replacingOccurrences(of: ", \"BELFRY_TERMINAL_ID\", \"BELFRY_HOST\"", with: "")
        #expect(older != current)
        let tail = "\n[profiles.after]\nk = 2\n"
        let original = Self.codexFixture + "\n" + older + tail
        try Data(original.utf8).write(to: codexConfig(fixture))
        guard case .done = outcome(installer.apply(installer.plan(identity: identity))) else {
            Issue.record("expected the older block to be replaced")
            return
        }
        #expect(configBytes(fixture) == Array((Self.codexFixture + "\n" + current + tail).utf8))
        #expect(try Data(contentsOf: backupURL(fixture)) == Data(original.utf8))
    }

    @Test func codexRerunWithCurrentBlockIsUnchanged() throws {
        let fixture = try AgentInstallFixture()
        defer { fixture.cleanUp() }
        try fixture.mkdir(".codex")
        try Data(Self.codexFixture.utf8).write(to: codexConfig(fixture))
        let installer = fixture.installer()
        let identity = try fixture.identity()
        _ = installer.apply(installer.plan(identity: identity))
        let first = configBytes(fixture)
        let backupsBefore = backups(fixture)
        try FileManager.default.removeItem(at: fixture.home.appending(path: "Library/Application Support/Batty/AgentGuidanceBackups"))
        let report = installer.apply(installer.plan(identity: identity))
        #expect(outcome(report) == .unchanged)
        #expect(backupsBefore.count == 1)
        #expect(backups(fixture).isEmpty)
        #expect(configBytes(fixture) == first)
    }

    @Test func codexUnmarkedTableOfSameNameIsManualAndUntouched() throws {
        let fixture = try AgentInstallFixture()
        defer { fixture.cleanUp() }
        try fixture.mkdir(".codex")
        let original = "[mcp_servers.batty]\ncommand = \"mine\"\n"
        try Data(original.utf8).write(to: codexConfig(fixture))
        let installer = fixture.installer()
        let report = installer.apply(installer.plan(identity: try fixture.identity()))
        guard case let .manual(text)? = outcome(report) else { Issue.record("expected manual"); return }
        #expect(text.contains("[mcp_servers.batty]"))
        #expect(configBytes(fixture) == Array(original.utf8))
        #expect(backups(fixture).isEmpty)
    }

    @Test func codexMissingConfigIsCreated() throws {
        let fixture = try AgentInstallFixture()
        defer { fixture.cleanUp() }
        try fixture.mkdir(".codex")
        let installer = fixture.installer()
        let identity = try fixture.identity()
        let report = installer.apply(installer.plan(identity: identity))
        #expect(outcome(report) == .done(""))
        #expect(configBytes(fixture) == Array(CodexConfigBlock.block(identity: identity).utf8))
        #expect(backups(fixture).isEmpty)
    }

    @Test func codexConfigHonoursCODEX_HOME() throws {
        let fixture = try AgentInstallFixture()
        defer { fixture.cleanUp() }
        let codexHome = fixture.root.appending(path: "codexhome", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: true)
        let installer = fixture.installer(environment: ["CODEX_HOME": codexHome.path(percentEncoded: false)])
        _ = installer.apply(installer.plan(identity: try fixture.identity()))
        #expect(FileManager.default.fileExists(atPath: codexHome.appending(path: "config.toml").path(percentEncoded: false)))
        #expect(fixture.read(".codex/config.toml") == nil)
    }

    @Test func codexConfigPermissionsArePreserved() throws {
        let fixture = try AgentInstallFixture()
        defer { fixture.cleanUp() }
        try fixture.mkdir(".codex")
        let path = codexConfig(fixture).path(percentEncoded: false)
        try Data(Self.codexFixture.utf8).write(to: codexConfig(fixture))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        let installer = fixture.installer()
        _ = installer.apply(installer.plan(identity: try fixture.identity()))
        let permissions = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
        #expect(permissions == 0o600)
        let backupPermissions = try FileManager.default.attributesOfItem(atPath: backupURL(fixture).path(percentEncoded: false))[.posixPermissions] as? Int
        #expect(backupPermissions == 0o600)
    }

    @Test func codexCRLFRerunReplacesTheBlockWithoutADuplicateTable() throws {
        let fixture = try AgentInstallFixture()
        defer { fixture.cleanUp() }
        try fixture.mkdir(".codex")
        let original = Self.codexFixture.replacingOccurrences(of: "\n", with: "\r\n")
        try Data(original.utf8).write(to: codexConfig(fixture))
        let installer = fixture.installer()
        let identity = try fixture.identity()
        _ = installer.apply(installer.plan(identity: identity))
        let crlfBlock = CodexConfigBlock.block(identity: identity, lineEnding: "\r\n")
        #expect(configBytes(fixture) == Array((original + "\r\n" + crlfBlock).utf8))
        let tail = "\r\n[profiles.after]\r\nk = 2\r\n"
        let edited = String(decoding: try #require(configBytes(fixture)), as: UTF8.self)
            .replacingOccurrences(of: identity.cliExecutablePath, with: "/hand/edited") + tail
        try Data(edited.utf8).write(to: codexConfig(fixture))
        let report = installer.apply(installer.plan(identity: identity))
        guard case .done? = outcome(report) else { Issue.record("expected done, got \(String(describing: outcome(report)))"); return }
        let result = String(decoding: try #require(configBytes(fixture)), as: UTF8.self)
        #expect(configBytes(fixture) == Array((original + "\r\n" + crlfBlock + tail).utf8))
        #expect(result.components(separatedBy: "[mcp_servers.batty]").count == 2)
        #expect(outcome(installer.apply(installer.plan(identity: identity))) == .unchanged)
    }

    @Test func codexCRLFUnmarkedTableOfSameNameIsManualAndUntouched() throws {
        let fixture = try AgentInstallFixture()
        defer { fixture.cleanUp() }
        try fixture.mkdir(".codex")
        let original = "a = 1\r\n[mcp_servers.batty]\r\ncommand = \"mine\"\r\n"
        try Data(original.utf8).write(to: codexConfig(fixture))
        let installer = fixture.installer()
        let report = installer.apply(installer.plan(identity: try fixture.identity()))
        guard case .manual? = outcome(report) else { Issue.record("expected manual"); return }
        #expect(configBytes(fixture) == Array(original.utf8))
        #expect(backups(fixture).isEmpty)
    }

    @Test func codexBOMIsPreserved() throws {
        let fixture = try AgentInstallFixture()
        defer { fixture.cleanUp() }
        try fixture.mkdir(".codex")
        let bom: [UInt8] = [0xEF, 0xBB, 0xBF]
        let original = bom + Array(Self.codexFixture.utf8)
        try Data(original).write(to: codexConfig(fixture))
        let installer = fixture.installer()
        let identity = try fixture.identity()
        _ = installer.apply(installer.plan(identity: identity))
        #expect(configBytes(fixture) == original + Array(("\n" + CodexConfigBlock.block(identity: identity)).utf8))
        #expect(try Data(contentsOf: backupURL(fixture)) == Data(original))
        #expect(outcome(installer.apply(installer.plan(identity: identity))) == .unchanged)
        #expect(configBytes(fixture) == original + Array(("\n" + CodexConfigBlock.block(identity: identity)).utf8))
    }

    @Test func codexConfigSymlinkIsKept() throws {
        let fixture = try AgentInstallFixture()
        defer { fixture.cleanUp() }
        try fixture.mkdir(".codex")
        let target = fixture.root.appending(path: "dotfiles/config.toml")
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(Self.codexFixture.utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: codexConfig(fixture), withDestinationURL: target)
        let installer = fixture.installer()
        let identity = try fixture.identity()
        _ = installer.apply(installer.plan(identity: identity))
        let type = try FileManager.default.attributesOfItem(atPath: codexConfig(fixture).path(percentEncoded: false))[.type] as? FileAttributeType
        #expect(type == .typeSymbolicLink)
        #expect(try Data(contentsOf: target) == Data((Self.codexFixture + "\n" + CodexConfigBlock.block(identity: identity)).utf8))
    }

    private func mode(_ url: URL) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))[.posixPermissions] as? Int
    }

    private func isLink(_ url: URL) throws -> Bool {
        try FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))[.type] as? FileAttributeType == .typeSymbolicLink
    }

    /// Links `path` in the fake home to a mode 600 file in a dotfiles folder and returns that file.
    private func linkedConfig(_ fixture: AgentInstallFixture, _ path: String, contents: String) throws -> URL {
        let link = fixture.home.appending(path: path)
        let target = fixture.root.appending(path: "dotfiles/\(link.lastPathComponent)")
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path(percentEncoded: false))
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        return target
    }

    private func servers(_ file: URL, key: String) throws -> [String: Any] {
        let root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        return try #require(root[key] as? [String: Any])
    }

    private static let cursorConfig = #"{"mcpServers":{"other":{"command":"x"}}}"#

    @Test func cursorConfigSymlinkIsKept() throws {
        let fixture = try AgentInstallFixture()
        defer { fixture.cleanUp() }
        let target = try linkedConfig(fixture, ".cursor/mcp.json", contents: Self.cursorConfig)
        let installer = fixture.installer()
        _ = installer.apply(installer.plan(identity: try fixture.identity()))
        #expect(try isLink(fixture.home.appending(path: ".cursor/mcp.json")))
        #expect(Set(try servers(target, key: "mcpServers").keys) == ["other", "batty"])
        #expect(try mode(target) == 0o600)
    }

    @Test func openCodeConfigSymlinkIsKept() throws {
        let fixture = try AgentInstallFixture()
        defer { fixture.cleanUp() }
        let target = try linkedConfig(fixture, ".config/opencode/opencode.json", contents: #"{"mcp":{"other":{"type":"local"}}}"#)
        let installer = fixture.installer()
        _ = installer.apply(installer.plan(identity: try fixture.identity()))
        #expect(try isLink(fixture.home.appending(path: ".config/opencode/opencode.json")))
        #expect(Set(try servers(target, key: "mcp").keys) == ["other", "batty"])
        #expect(try mode(target) == 0o600)
    }

    @Test func cursorConfigPermissionsArePreserved() throws {
        let fixture = try AgentInstallFixture()
        defer { fixture.cleanUp() }
        try fixture.mkdir(".cursor")
        let config = fixture.home.appending(path: ".cursor/mcp.json")
        try Data(Self.cursorConfig.utf8).write(to: config)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: config.path(percentEncoded: false))
        let installer = fixture.installer()
        _ = installer.apply(installer.plan(identity: try fixture.identity()))
        #expect(try servers(config, key: "mcpServers")["batty"] != nil)
        #expect(try mode(config) == 0o600)
        let stamp = try #require(backups(fixture).first)
        #expect(try mode(fixture.home.appending(path: "Library/Application Support/Batty/AgentGuidanceBackups/\(stamp)/cursor/mcp.json")) == 0o600)
    }

    @Test func uninstallKeepsTheCursorSymlinkAndPermissions() throws {
        let fixture = try AgentInstallFixture()
        defer { fixture.cleanUp() }
        let target = try linkedConfig(fixture, ".cursor/mcp.json", contents: #"{"mcpServers":{"other":{"command":"x"},"batty":{"command":"y"}}}"#)
        let installer = fixture.installer()
        let report = installer.apply(installer.removalPlan(identity: try fixture.identity(), hosts: [.cursor]))
        #expect(!report.hasFailures)
        #expect(try isLink(fixture.home.appending(path: ".cursor/mcp.json")))
        #expect(Set(try servers(target, key: "mcpServers").keys) == ["other"])
        #expect(try mode(target) == 0o600)
    }

    @Test func aRelativeSymlinkIsFollowed() throws {
        let fixture = try AgentInstallFixture()
        defer { fixture.cleanUp() }
        let target = try linkedConfig(fixture, ".cursor/mcp.json", contents: Self.cursorConfig)
        let link = fixture.home.appending(path: ".cursor/mcp.json").path(percentEncoded: false)
        try FileManager.default.removeItem(atPath: link)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "../../dotfiles/mcp.json")
        let installer = fixture.installer()
        _ = installer.apply(installer.plan(identity: try fixture.identity()))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link) == "../../dotfiles/mcp.json")
        #expect(Set(try servers(target, key: "mcpServers").keys) == ["other", "batty"])
    }

    @Test func aLinkToAMissingFileIsLeftAloneAndReported() throws {
        let fixture = try AgentInstallFixture()
        defer { fixture.cleanUp() }
        let target = try linkedConfig(fixture, ".cursor/mcp.json", contents: Self.cursorConfig)
        try FileManager.default.removeItem(at: target)
        let installer = fixture.installer()
        let report = installer.apply(installer.plan(identity: try fixture.identity()))
        #expect(report.hasFailures)
        #expect(report.render().contains("mcp.json is a link to a file that doesn't exist; left untouched"))
        #expect(try isLink(fixture.home.appending(path: ".cursor/mcp.json")))
        #expect(!FileManager.default.fileExists(atPath: target.path(percentEncoded: false)))
    }

    @Test(arguments: [".cursor/mcp.json", ".codex/config.toml"])
    func anUnreadableConfigIsReportedAndLeftAlone(path: String) throws {
        let fixture = try AgentInstallFixture()
        let config = fixture.home.appending(path: path)
        let name = config.path(percentEncoded: false)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: name)
            fixture.cleanUp()
        }
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        let contents = Data("not to be lost".utf8)
        try contents.write(to: config)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: name)
        let installer = fixture.installer()
        let identity = try fixture.identity()
        #expect(installer.apply(installer.plan(identity: identity)).hasFailures)
        #expect(installer.apply(installer.removalPlan(identity: identity, hosts: [path.hasPrefix(".cursor") ? .cursor : .codex])).hasFailures)
        #expect(try mode(config) == 0)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: name)
        #expect(try Data(contentsOf: config) == contents)
    }

    @Test func oneFailedDestinationDoesNotAbortTheRest() throws {
        let fixture = try AgentInstallFixture()
        defer { fixture.cleanUp() }
        let runner = RecordingCommandRunner { _, arguments in arguments.contains("marketplace") ? 1 : 0 }
        let installer = fixture.installer(runner: runner, executables: ["claude": claude])
        let report = installer.apply(installer.plan(identity: try fixture.identity()))
        #expect(report.hasFailures)
        #expect(runner.calls.count == 2)
        #expect(fixture.read(".agents/skills/batty-cli/SKILL.md") == AgentInstallFixture.skill)
    }

    @Test func prodAndBetaInstallsDoNotCollide() throws {
        let fixture = try AgentInstallFixture()
        defer { fixture.cleanUp() }
        try fixture.mkdir(".cursor")
        try fixture.mkdir(".codex")
        let installer = fixture.installer(executables: ["claude": claude])
        _ = installer.apply(installer.plan(identity: try fixture.identity(beta: false)))
        _ = installer.apply(installer.plan(identity: try fixture.identity(beta: true)))
        #expect(fixture.read(".agents/skills/batty-cli/SKILL.md") != nil)
        #expect(fixture.read(".agents/skills/batty-beta-cli/SKILL.md") != nil)
        #expect(fixture.read("Library/Application Support/Batty/AgentPlugin/.claude-plugin/marketplace.json") != nil)
        #expect(fixture.read("Library/Application Support/Batty Beta/AgentPlugin/.claude-plugin/marketplace.json") != nil)
        let servers = try #require(try fixture.json(".cursor/mcp.json")["mcpServers"] as? [String: Any])
        #expect(Set(servers.keys) == ["batty", "batty-beta"])
        let codex = try #require(fixture.read(".codex/config.toml"))
        #expect(codex.components(separatedBy: "# batty:begin").count == 2)
        #expect(codex.components(separatedBy: "# batty-beta:begin").count == 2)
    }
}
