// NewSessionCommandRemoteTerminalTests.swift

import ArgumentParser
import BattyCLICore
@testable import BattyCLITestSupport
@testable import BattyCommandsTestSupport
import BattyXPCCore
import Foundation
import Testing
@testable import batty

nonisolated struct NewSessionCommandRemoteTerminalTests {
    private static let belfry = AgentContextNoteFixtures.belfry
    private static let context = BelfryTerminalContext(terminalID: "t-0996abcd", host: "cameron")

    /// The production connect step over a fake broker and app.
    private func connect(endpoint: NSXPCListenerEndpoint?, warn: (String) -> Void) -> Swift.Result<NSXPCListenerEndpoint, AppConnectDance.Failure> {
        AppConnectDance.resolveEndpoint(
            fetchEndpoint: { _ in .endpoint(endpoint) },
            resolveAppBundle: { .success(URL(fileURLWithPath: "/Applications/Batty.app", isDirectory: true)) },
            launch: { _ in
                Issue.record("launched the app")
                return false
            },
            isAppRunning: { _ in false },
            sleep: { _ in },
            environment: Self.belfry,
            warn: warn
        )
    }

    @Test(arguments: [[], ["--no-wait"]])
    func newNeverOpensWhenBattyIsNotRunning(flags: [String]) throws {
        let command = try NewSessionCommand.parse(["/tmp"] + flags)
        var warnings: [String] = []
        #expect(throws: ExitCode(XPCExitCode.appUnavailable)) {
            try command.run(
                environment: Self.belfry,
                steps: NewSessionCommand.Steps(
                    connect: { connect(endpoint: nil) { warnings.append($0) } },
                    open: { _ in Issue.record("opened the app") }))
        }
        #expect(warnings == [AgentContextNote.remoteCommandWarning(context: Self.context), AgentContextNote.remoteNotRunningMessage(context: Self.context)])
    }

    @Test func onHostWarnsAndNeverStartsBatty() async {
        await MainActor.run {
            var warnings: [String] = []
            #expect(throws: ExitCode(XPCExitCode.appUnavailable)) {
                try BattyCLI.dispatch(
                    ["new", "/tmp", "--on", "host"], environment: Self.belfry, channel: nil, terminal: ChannelDispatch.noTerminal,
                    report: { Issue.record("refused: \($0)") },
                    execute: { command in
                        try #require(command as? NewSessionCommand).run(
                            environment: Self.belfry,
                            steps: NewSessionCommand.Steps(
                                connect: { connect(endpoint: nil) { warnings.append($0) } },
                                open: { _ in Issue.record("opened the app") }))
                    })
            }
            #expect(warnings == [AgentContextNote.remoteCommandWarning(context: Self.context), AgentContextNote.remoteNotRunningMessage(context: Self.context)])
        }
    }

    @Test func newWarnsThenOpensWhenBattyIsRunning() throws {
        let command = try NewSessionCommand.parse(["/tmp", "--no-wait"])
        let endpoint = NSXPCListener.anonymous().endpoint
        var events: [String] = []
        try command.run(
            environment: Self.belfry,
            steps: NewSessionCommand.Steps(
                connect: { connect(endpoint: endpoint) { events.append($0) } },
                open: { _ in events.append("open") }))
        #expect(events == [AgentContextNote.remoteCommandWarning(context: Self.context), "open"])
    }

    @Test(arguments: [[:], AgentContextNoteFixtures.full, AgentContextNoteFixtures.battyPane])
    func newNeverConnectsFirstOutsideARemoteTerminal(environment: [String: String]) throws {
        let command = try NewSessionCommand.parse(["/tmp", "--no-wait"])
        var opened: [URL] = []
        try command.run(
            environment: environment,
            steps: NewSessionCommand.Steps(
                connect: {
                    Issue.record("connected before opening")
                    return .failure(.appUnavailable)
                },
                open: { opened.append($0) }))
        #expect(opened.count == 1)
    }
}
