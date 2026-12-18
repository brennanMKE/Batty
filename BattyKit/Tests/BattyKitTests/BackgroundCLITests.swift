// BackgroundCLITests.swift

import ArgumentParser
import BattyCLICore
import BattyXPCCore
import Foundation
import Testing
@testable import batty

struct BackgroundCLITests {
    @Test func theTreeContainsBackgroundList() throws {
        let noun = try #require(BattyCLI.configuration.subcommands.first { $0.configuration.commandName == "background" })
        #expect(noun.configuration.subcommands.map { $0.configuration.commandName } == ["list", "apply"])
        #expect(CapabilitiesCommand.verbs().contains { $0.name == "background list" })
    }

    @Test func listParsesSetAndJSON() throws {
        let command = try BackgroundListCommand.parse(["--set", "Deep Space", "--json"])
        #expect(command.set == "Deep Space" && command.json)
    }

    @Test func tableShowsSetTitleIDAndDownloaded() {
        let table = BackgroundListCommand.table([
            BackgroundListEntry(set: "Deep Space", title: "Nebula", id: "https://example.invalid/n.png", source: .hosted, fullURL: "https://example.invalid/n.png", downloaded: true),
            BackgroundListEntry(set: "My Images", title: "cat.png", id: "abc123", source: .myImages, downloaded: true, digest: "abc123"),
        ])
        let lines = table.split(separator: "\n").map(String.init)
        #expect(lines[0].hasPrefix("SET") && lines[0].contains("TITLE") && lines[0].contains("ID") && lines[0].hasSuffix("DOWNLOADED"))
        #expect(lines[1].contains("Deep Space") && lines[1].contains("Nebula") && lines[1].contains("https://example.invalid/n.png") && lines[1].hasSuffix("yes"))
        #expect(lines[2].contains("abc123"))
        #expect(BackgroundListCommand.table([]) == "No background images.")
    }

    @Test func theTreeContainsBackgroundApply() {
        #expect(CapabilitiesCommand.verbs().contains { $0.name == "background apply" })
    }

    @Test func levelsAreExclusive() {
        #expect(throws: (any Error).self) { try BackgroundApplyCommand.parse(["--pane", UUID().uuidString, "--tab", UUID().uuidString, "--none"]) }
    }

    @Test func sourcesAreExclusive() {
        #expect(throws: (any Error).self) { try BackgroundApplyCommand.parse(["--background-id", "https://x/y.png", "--background-file", "a.png"]) }
        #expect(throws: (any Error).self) { try BackgroundApplyCommand.parse(["--background-set", "Space"]) }
    }

    @Test func noneWithOpacityIsAnError() {
        #expect(throws: (any Error).self) { try BackgroundApplyCommand.parse(["--none", "--opacity", "20"]) }
    }

    @Test func sourceOrOpacityIsRequired() throws {
        #expect(throws: (any Error).self) { try BackgroundApplyCommand.parse([]) }
        _ = try BackgroundApplyCommand.parse(["--terminal-opacity", "80"])
    }

    @Test func relativeFileResolvesAgainstTheCwd() throws {
        let command = try BackgroundApplyCommand.parse(["--background-file", "pics/a.png", "--opacity", "30"])
        let request = command.makeRequest(sessionID: nil, paneID: nil, tabID: nil, cwd: "/Users/test/work")
        #expect(request.source == .file("/Users/test/work/pics/a.png"))
        #expect(request.imageOpacityPercent == 30)
    }

    @Test func noLevelTargetsTheSession() throws {
        let command = try BackgroundApplyCommand.parse(["--none"])
        let session = UUID()
        #expect(command.makeRequest(sessionID: session, paneID: nil, tabID: nil, cwd: "/").level == .session(session))
        let tab = UUID()
        #expect(command.makeRequest(sessionID: nil, paneID: nil, tabID: tab, cwd: "/").level == .tab(tab))
    }
}

extension BackgroundCLITests {
    @Test func backgroundListIsRefusedInARemoteTerminal() throws {
        var reports: [String] = []
        let command = try BackgroundListCommand.parse([])
        #expect(throws: ExitCode.failure) {
            try command.run(environment: AgentContextNoteRemoteRefusalTests.belfry) { reports.append($0) }
        }
        #expect(reports == [AgentContextNote.remoteRefusal(.background, environment: AgentContextNoteRemoteRefusalTests.belfry)])
    }

    @Test(arguments: [["--none"], ["--pane", "11111111-1111-1111-1111-111111111111", "--opacity", "20"]] as [[String]])
    func backgroundApplyIsRefusedInARemoteTerminal(arguments: [String]) throws {
        var reports: [String] = []
        let command = try BackgroundApplyCommand.parse(arguments)
        #expect(throws: ExitCode.failure) {
            try command.run(environment: AgentContextNoteRemoteRefusalTests.belfry) { reports.append($0) }
        }
        #expect(reports == [AgentContextNote.remoteRefusal(.background, environment: AgentContextNoteRemoteRefusalTests.belfry)])
    }
}
