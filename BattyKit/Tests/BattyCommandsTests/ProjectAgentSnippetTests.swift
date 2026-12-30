// ProjectAgentSnippetTests.swift

import BattyCLICore
import Foundation
import Testing
@testable import batty

nonisolated struct ProjectAgentSnippetTests {
    private func directory(_ files: [String: String]) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appending(path: "batty-0647-snippet-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (name, text) in files {
            try Data(text.utf8).write(to: directory.appending(path: name))
        }
        return directory
    }

    @Test func prefersAgentsMDWhenClaudeMDImportsIt() throws {
        let dir = try directory(["AGENTS.md": "# A\n", "CLAUDE.md": "@AGENTS.md\n"])
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(try ProjectAgentSnippet.targetFile(in: dir).lastPathComponent == "AGENTS.md")
    }

    @Test func prefersAgentsMDWhenItIsTheOnlyFile() throws {
        let dir = try directory(["AGENTS.md": "# A\n"])
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(try ProjectAgentSnippet.targetFile(in: dir).lastPathComponent == "AGENTS.md")
    }

    @Test func usesClaudeMDWhenItDoesNotImportAgentsMD() throws {
        let dir = try directory(["AGENTS.md": "# A\n", "CLAUDE.md": "# C\n"])
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(try ProjectAgentSnippet.targetFile(in: dir).lastPathComponent == "CLAUDE.md")
    }

    @Test func usesClaudeMDWhenItIsTheOnlyFile() throws {
        let dir = try directory(["CLAUDE.md": "# C\n"])
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(try ProjectAgentSnippet.targetFile(in: dir).lastPathComponent == "CLAUDE.md")
    }

    @Test func createsAgentsMDWhenNeitherExists() throws {
        let dir = try directory([:])
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(try ProjectAgentSnippet.targetFile(in: dir).lastPathComponent == "AGENTS.md")
        #expect(try ProjectAgentSnippet.apply(to: nil) == ProjectAgentSnippet.block + "\n")
    }

    @Test func insertsTheMarkedBlockOnce() throws {
        let result = try ProjectAgentSnippet.apply(to: "# Project\n")
        #expect(result == "# Project\n\n" + ProjectAgentSnippet.block + "\n")
        #expect(result.ranges(of: ProjectAgentSnippet.beginMarker).count == 1)
    }

    @Test func rerunReplacesTheBlockInsteadOfDuplicating() throws {
        let once = try ProjectAgentSnippet.apply(to: "# Project\n")
        let twice = try ProjectAgentSnippet.apply(to: once)
        #expect(twice == once)
        let stale = once.replacingOccurrences(of: "batty notify", with: "old text")
        #expect(try ProjectAgentSnippet.apply(to: stale) == once)
    }

    @Test func textOutsideTheMarkersIsPreservedByteForByte() throws {
        let before = "# Rules\r\n\nKeep  two  spaces.\t\n\n"
        let after = "\n\n## After\nTrailing text with no newline"
        let existing = before + ProjectAgentSnippet.beginMarker + "\nold body\n" + ProjectAgentSnippet.endMarker + after
        let result = try ProjectAgentSnippet.apply(to: existing)
        #expect(result == before + ProjectAgentSnippet.block + after)
    }

    @Test func unmatchedMarkerIsRefused() {
        #expect(throws: ProjectAgentSnippet.SnippetError.unmatchedMarker(file: "the file")) {
            try ProjectAgentSnippet.apply(to: "x\n" + ProjectAgentSnippet.beginMarker + "\nno end\n")
        }
        #expect(throws: ProjectAgentSnippet.SnippetError.unmatchedMarker(file: "the file")) {
            try ProjectAgentSnippet.apply(to: ProjectAgentSnippet.endMarker + "\n" + ProjectAgentSnippet.beginMarker)
        }
    }

    @Test func nonTTYWithoutYesIsRefused() {
        #expect(ProjectAgentSnippet.confirmationRequired(isTTY: false, yes: false, dryRun: false) == .refuse)
        #expect(ProjectAgentSnippet.confirmationRequired(isTTY: false, yes: true, dryRun: false) == .write)
        #expect(ProjectAgentSnippet.confirmationRequired(isTTY: true, yes: false, dryRun: false) == .prompt)
    }

    @Test func dryRunNeverWrites() {
        #expect(ProjectAgentSnippet.confirmationRequired(isTTY: true, yes: true, dryRun: true) == .preview)
        #expect(ProjectAgentSnippet.confirmationRequired(isTTY: false, yes: false, dryRun: true) == .preview)
    }

    @Test func blockCarriesTheSharedRuleLines() {
        for line in AgentContextNote.ruleLines(cliName: "batty") {
            #expect(ProjectAgentSnippet.block.contains(line))
        }
        #expect(ProjectAgentSnippet.block.hasPrefix(ProjectAgentSnippet.beginMarker))
        #expect(ProjectAgentSnippet.block.hasSuffix(ProjectAgentSnippet.endMarker))
    }

    @Test func blockCarriesTheRemoteTerminalGuidance() throws {
        let block = ProjectAgentSnippet.block
        let guidance = try #require(block.range(of: AgentContextNote.remoteTerminalGuidance))
        let firstRule = try #require(block.range(of: AgentContextNote.ruleLines(cliName: "batty")[0]))
        #expect(guidance.upperBound <= firstRule.lowerBound)
    }

    @Test func rerunUpgradesAnOldBlockToTheRemoteAwareOne() throws {
        let before = "# Project\n\nUser rules stay.\n\n"
        let after = "\n\n## Later\nMore user text\n"
        let oldBlock = ProjectAgentSnippet.beginMarker + "\n## Batty\n\nThis project is often worked on inside Batty (macOS terminal multiplexer). When `BATTY_PANE_ID` is set you are in a Batty Pane; drive Batty with `batty` (`batty-beta` in Batty Beta) — run `batty capabilities` first.\n\n- Use `batty notify` to get the user's attention.\n" + ProjectAgentSnippet.endMarker
        #expect(!oldBlock.contains(AgentContextNote.remoteTerminalGuidance))
        let result = try ProjectAgentSnippet.apply(to: before + oldBlock + after)
        #expect(result == before + ProjectAgentSnippet.block + after)
        #expect(result.contains(AgentContextNote.remoteTerminalGuidance))
    }

    private struct Outcome {
        let succeeded: Bool
        let output: String
        let errors: String
    }

    private func addSnippet(_ directory: URL, dryRun: Bool = false, confirm: (() -> Bool)? = nil) -> Outcome {
        var output: [String] = []
        var errors: [String] = []
        let succeeded = AgentInstallCommand.addSnippet(
            projectPath: directory.path(percentEncoded: false),
            dryRun: dryRun,
            yes: confirm == nil,
            confirm: confirm,
            print: { output.append($0) },
            printError: { errors.append($0) }
        )
        return Outcome(succeeded: succeeded, output: output.joined(separator: "\n"), errors: errors.joined(separator: "\n"))
    }

    private static let notUTF8: [Data] = [
        "Regeln f\u{FC}r Agenten\n".data(using: .isoLatin1)!,
        "Rules\n".data(using: .utf16)!,
        "Rules\n".data(using: .utf16LittleEndian)!,
        Data("# Rules\n".utf8) + [0xC3] + Data(" more\n".utf8),
    ]

    @Test(arguments: notUTF8)
    func aFileThatIsNotUTF8IsLeftAloneByteForByte(contents: Data) throws {
        let dir = try directory([:])
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "AGENTS.md")
        try contents.write(to: file)
        let outcome = addSnippet(dir)
        #expect(!outcome.succeeded)
        #expect(outcome.output.isEmpty)
        #expect(outcome.errors.contains("AGENTS.md isn't UTF-8 text"))
        #expect(try Data(contentsOf: file) == contents)
    }

    @Test func anUnreadableFileIsLeftAlone() throws {
        let dir = try directory(["AGENTS.md": "# Rules\n"])
        let file = dir.appending(path: "AGENTS.md")
        let path = file.path(percentEncoded: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
        let outcome = addSnippet(dir)
        #expect(!outcome.succeeded)
        #expect(outcome.output.isEmpty)
        #expect(outcome.errors.contains("AGENTS.md can't be read"))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        #expect(try String(contentsOf: file, encoding: .utf8) == "# Rules\n")
    }

    @Test(arguments: [true, false], [true, false])
    func anUnusableClaudeMDIsRefusedNotTreatedAsMissing(withAgentsMD: Bool, readable: Bool) throws {
        let dir = try directory(withAgentsMD ? ["AGENTS.md": "# A\n"] : [:])
        defer { try? FileManager.default.removeItem(at: dir) }
        let claude = dir.appending(path: "CLAUDE.md")
        let path = claude.path(percentEncoded: false)
        let contents = readable ? Self.notUTF8[0] : Data("# C\n".utf8)
        try contents.write(to: claude)
        if !readable { try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path) }
        let outcome = addSnippet(dir)
        #expect(!outcome.succeeded)
        #expect(outcome.errors.contains("CLAUDE.md"))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        #expect(try Data(contentsOf: claude) == contents)
        #expect((try? String(contentsOf: dir.appending(path: "AGENTS.md"), encoding: .utf8)) == (withAgentsMD ? "# A\n" : nil))
    }

    @Test func aBOMIsKept() throws {
        let dir = try directory([:])
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "AGENTS.md")
        let original = Data([0xEF, 0xBB, 0xBF]) + Data("# Rules\n".utf8)
        try original.write(to: file)
        #expect(addSnippet(dir).succeeded)
        #expect(try Data(contentsOf: file) == original + Data(("\n" + ProjectAgentSnippet.block + "\n").utf8))
    }

    @Test func aSymlinkedAgentsMDIsKept() throws {
        let dir = try directory(["shared.md": "# Rules\n"])
        defer { try? FileManager.default.removeItem(at: dir) }
        let link = dir.appending(path: "AGENTS.md").path(percentEncoded: false)
        let target = dir.appending(path: "shared.md")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path(percentEncoded: false))
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "shared.md")
        #expect(addSnippet(dir).succeeded)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link) == "shared.md")
        #expect(try String(contentsOf: target, encoding: .utf8) == "# Rules\n\n" + ProjectAgentSnippet.block + "\n")
        #expect(try FileManager.default.attributesOfItem(atPath: target.path(percentEncoded: false))[.posixPermissions] as? Int == 0o600)
    }

    @Test func aDryRunReportsAnUnusableFile() throws {
        let dir = try directory([:])
        defer { try? FileManager.default.removeItem(at: dir) }
        try Self.notUTF8[0].write(to: dir.appending(path: "AGENTS.md"))
        let outcome = addSnippet(dir, dryRun: true)
        #expect(!outcome.succeeded)
        #expect(outcome.output.isEmpty)
        #expect(outcome.errors.contains("isn't UTF-8 text"))
    }

    @Test func aMissingFileIsStillCreated() throws {
        let dir = try directory([:])
        defer { try? FileManager.default.removeItem(at: dir) }
        let outcome = addSnippet(dir)
        #expect(outcome.succeeded)
        #expect(outcome.output.contains("Project: create "))
        #expect(try String(contentsOf: dir.appending(path: "AGENTS.md"), encoding: .utf8) == ProjectAgentSnippet.block + "\n")
    }

    @Test func anEmptyFileGetsTheSection() throws {
        let dir = try directory(["AGENTS.md": ""])
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(addSnippet(dir).succeeded)
        #expect(try String(contentsOf: dir.appending(path: "AGENTS.md"), encoding: .utf8) == ProjectAgentSnippet.block + "\n")
    }

    @Test func aFileEditedAfterItWasReadIsNotOverwritten() throws {
        let dir = try directory(["AGENTS.md": "# Rules\n"])
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "AGENTS.md")
        let change = try ProjectAgentSnippet.change(in: dir)
        let edited = Data("# Rules\nNew rule\n".utf8)
        try edited.write(to: file)
        let error = #expect(throws: (any Error).self) { try change.write() }
        #expect(error?.localizedDescription == "AGENTS.md changed in the meantime, so it was left untouched; try again")
        #expect(try Data(contentsOf: file) == edited)
    }

    @Test func aFileCreatedAfterTheLookIsNotReplaced() throws {
        let dir = try directory([:])
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "AGENTS.md")
        let change = try ProjectAgentSnippet.change(in: dir)
        let created = Data("# Mine\n".utf8)
        try created.write(to: file)
        #expect(throws: (any Error).self) { try change.write() }
        #expect(try Data(contentsOf: file) == created)
    }

    @Test func aFileRemovedAfterItWasReadIsNotBroughtBack() throws {
        let dir = try directory(["AGENTS.md": "# Rules\n"])
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "AGENTS.md")
        let change = try ProjectAgentSnippet.change(in: dir)
        try FileManager.default.removeItem(at: file)
        #expect(throws: (any Error).self) { try change.write() }
        #expect(!FileManager.default.fileExists(atPath: file.path(percentEncoded: false)))
    }

    @Test(arguments: [true, false])
    func aLinkMadeOrMovedMeanwhileIsNotFollowed(wasLink: Bool) throws {
        let dir = try directory(["one.md": "# Same\n", "two.md": "# Same\n"])
        defer { try? FileManager.default.removeItem(at: dir) }
        let link = dir.appending(path: "AGENTS.md").path(percentEncoded: false)
        if wasLink { try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "one.md") }
        let change = try ProjectAgentSnippet.change(in: dir)
        if wasLink { try FileManager.default.removeItem(atPath: link) }
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "two.md")
        #expect(throws: (any Error).self) { try change.write() }
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link) == "two.md")
        for name in ["one.md", "two.md"] {
            #expect(try String(contentsOf: dir.appending(path: name), encoding: .utf8) == "# Same\n")
        }
    }

    @Test(arguments: [true, false])
    func aFileChangedWhileTheQuestionWaitsIsLeftAlone(existed: Bool) throws {
        let dir = try directory(existed ? ["AGENTS.md": "# Rules\n"] : [:])
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "AGENTS.md")
        let edited = Data("# Edited meanwhile\n".utf8)
        let outcome = addSnippet(dir, confirm: {
            do { try edited.write(to: file) } catch { Issue.record(error) }
            return true
        })
        #expect(!outcome.succeeded)
        #expect(outcome.errors.contains("AGENTS.md changed in the meantime, so it was left untouched; try again"))
        #expect(!outcome.output.contains("Wrote"))
        #expect(try Data(contentsOf: file) == edited)
    }
}
