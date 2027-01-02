// ProjectWriteRemoteTerminalTests.swift

import ArgumentParser
import BattyCLICore
@testable import BattyCLITestSupport
@testable import BattyCommandsTestSupport
import BattyXPCCore
import Foundation
import Testing
@testable import batty

nonisolated struct ProjectWriteRemoteTerminalTests {
    private struct Connected: Error {}

    private static let sessionID = "11111111-1111-1111-1111-111111111111"

    @Test func sessionWithoutFromSessionStaysAUsageError() {
        #expect(throws: (any Error).self) {
            try ProjectCreateCommand.parse(["--name", "Web", "--path", "/tmp", "--session", Self.sessionID])
        }
        #expect(throws: (any Error).self) {
            try ProjectEditCommand.parse(["Web", "--session", Self.sessionID])
        }
    }

    @Test(arguments: [[:], AgentContextNoteFixtures.full, AgentContextNoteFixtures.battyPane])
    func createAndEditStillConnectOutsideARemoteTerminal(environment: [String: String]) throws {
        let create = try ProjectCreateCommand.parse(["--from-session"]).options
        let edit = try ProjectEditCommand.parse(["Web", "--from-session"]).options
        for (options, verb, target) in [(create, XPCVerb.projectCreate, nil), (edit, XPCVerb.projectEdit, "Web")] {
            var connects = 0
            #expect(throws: Connected.self) {
                try options.run(
                    verb: verb, target: target, environment: environment,
                    connect: {
                        connects += 1
                        throw Connected()
                    })
            }
            #expect(connects == 1)
        }
    }

    /// Through the production connect step, with the app not running there.
    @Test func onHostWarnsOnceAndConnects() async {
        let environment = AgentContextNoteFixtures.belfry
        let context = BelfryTerminalContext(terminalID: "t-0996abcd", host: "cameron")
        for arguments in [
            ["project", "create", "--name", "Web", "--path", "/tmp"],
            ["project", "create", "--from-session", "--session", Self.sessionID],
            ["project", "edit", "Web", "--color", "red"],
        ] {
            await MainActor.run {
                var warnings: [String] = []
                #expect(throws: ExitCode(XPCExitCode.appUnavailable)) {
                    try BattyCLI.dispatch(
                        arguments + ["--on", "host"], environment: environment, channel: nil, terminal: ChannelDispatch.noTerminal,
                        report: { Issue.record("refused: \($0)") },
                        execute: { command in
                            let options = try #require((command as? ProjectCreateCommand)?.options ?? (command as? ProjectEditCommand)?.options)
                            try options.run(verb: XPCVerb.projectCreate, target: nil, environment: environment, connect: {
                                try resolveProjectAppEndpoint {
                                    AppConnectDance.resolveEndpoint(
                                        fetchEndpoint: { _ in .endpoint(nil) },
                                        resolveAppBundle: { .success(URL(fileURLWithPath: "/Applications/Batty.app", isDirectory: true)) },
                                        launch: { _ in
                                            Issue.record("launched the app")
                                            return false
                                        },
                                        isAppRunning: { _ in false }, sleep: { _ in }, environment: environment,
                                        warn: { warnings.append($0) })
                                }
                            })
                        })
                }
                #expect(warnings == [AgentContextNote.remoteCommandWarning(context: context), AgentContextNote.remoteNotRunningMessage(context: context)])
            }
        }
    }
}
