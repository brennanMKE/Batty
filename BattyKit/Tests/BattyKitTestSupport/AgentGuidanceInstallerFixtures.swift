// AgentGuidanceInstallerFixtures.swift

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
