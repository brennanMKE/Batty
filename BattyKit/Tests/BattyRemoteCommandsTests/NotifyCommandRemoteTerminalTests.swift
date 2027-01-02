// NotifyCommandRemoteTerminalTests.swift

import ArgumentParser
@testable import batty
import BattyCLICore
@testable import BattyCLITestSupport
@testable import BattyCommandsTestSupport
import BattyXPCCore
import Foundation
import Testing

nonisolated struct NotifyCommandRemoteTerminalTests {
    private struct Result {
        var output: [String] = []
        var errors: [String] = []
        var exit: ExitCode?
    }

    private func runRemote(_ arguments: [String], fixture: RemoteNotifyFixture) throws -> Result {
        let command = try NotifyCommand.parse(arguments)
        var result = Result()
        do {
            try command.run(
                environment: fixture.environment,
                remote: { context, _ in
                    fixture.context = context
                    return fixture.make()
                },
                contactApp: { _ in Issue.record("contacted the app") },
                printOutput: { result.output.append($0) },
                printError: { result.errors.append($0) })
        } catch let exit as ExitCode {
            result.exit = exit
        }
        return result
    }

    @Test func remoteTerminalNeverContactsTheApp() throws {
        let sent = try runRemote(["--title", "t"], fixture: RemoteNotifyFixture())
        #expect(sent.output == ["batty: sent from cameron to the Mac showing this terminal"])
        #expect(sent.errors.isEmpty)
        #expect(sent.exit == nil)

        let json = try runRemote(["--title", "t", "--json"], fixture: RemoteNotifyFixture())
        #expect(json.output.count == 1)
        #expect(json.output.first?.contains("\"route\" : \"terminal\"") == true)

        let failures: [([String], (RemoteNotifyFixture) -> Void)] = [
            ([], { $0.chain = RemoteNotifyFixture.detached }),
            ([], { $0.chain = RemoteNotifyFixture.screen }),
            ([], { $0.chain = RemoteNotifyFixture.tmux; $0.tmuxAnswer = "off" }),
            ([], { $0.writeError = "Permission denied" }),
            (["--tab", UUID().uuidString], { _ in }),
            (["--tab", "not-an-id"], { _ in }),
        ]
        for (arguments, prepare) in failures {
            let fixture = RemoteNotifyFixture()
            prepare(fixture)
            let failed = try runRemote(["--title", "t", "--json"] + arguments, fixture: fixture)
            #expect(failed.exit == .failure)
            #expect(failed.output.isEmpty)
            #expect(failed.errors.count == 1)
        }
    }

    @Test func soundIsAccepted() throws {
        let fixture = RemoteNotifyFixture()
        let result = try runRemote(["--title", "t", "--sound"], fixture: fixture)
        #expect(result.exit == nil)
        #expect(fixture.writes.count == 1)
    }

    @Test(arguments: [[:], AgentContextNoteFixtures.full, AgentContextNoteFixtures.battyPane])
    func localPaneAndNoBattyStillUseTheApp(environment: [String: String]) throws {
        let command = try NotifyCommand.parse(["--title", "a;\nb", "--body", "c", "--sound"])
        var requests: [NotifyRequest] = []
        try command.run(
            environment: environment,
            remote: { context, _ in
                Issue.record("took the terminal route")
                let fixture = RemoteNotifyFixture()
                fixture.context = context
                return fixture.make()
            },
            contactApp: { requests.append($0) },
            printOutput: { _ in Issue.record("printed") },
            printError: { _ in Issue.record("printed an error") })
        let request = try #require(requests.first)
        #expect(requests.count == 1)
        #expect(request.tabID == environment["BATTY_TAB_ID"].flatMap(UUID.init(uuidString:)))
        #expect(request.title == "a;\nb")
        #expect(request.body == "c")
        #expect(request.sound == true)
    }
}
