// PaneWaitCommandTests.swift

import ArgumentParser
import BattyXPCCore
import Foundation
import Testing
@testable import batty

struct PaneWaitCommandTests {
    private let id = UUID()

    @Test func parsesPaneTabTimeoutAndJSON() throws {
        let tab = UUID()
        let command = try PaneWaitCommand.parse(["--pane", id.uuidString, "--tab", tab.uuidString, "--timeout", "20", "--json"])
        #expect(command.pane == id.uuidString)
        #expect(command.tab == tab.uuidString)
        #expect(command.timeout == 20)
        #expect(command.json)
        let target = try PaneCommandTargetCLI.validate(pane: command.pane, tab: command.tab, verb: "pane wait").get()
        #expect(target.paneID == id)
        #expect(target.tabID == tab)
    }

    @Test func requiresPaneOrTab() {
        #expect(throws: PaneCommandTargetCLI.PaneTargetError(message: "pane wait needs --pane or --tab")) {
            try PaneCommandTargetCLI.validate(pane: nil, tab: nil, verb: "pane wait").get()
        }
    }

    @Test func rejectsAMalformedID() {
        #expect(throws: PaneCommandTargetCLI.PaneTargetError(message: "invalid --pane id: nope")) {
            try PaneCommandTargetCLI.validate(pane: "nope", tab: nil, verb: "pane wait").get()
        }
        #expect(throws: PaneCommandTargetCLI.PaneTargetError(message: "invalid --tab id: nope")) {
            try PaneCommandTargetCLI.validate(pane: nil, tab: "nope", verb: "pane wait").get()
        }
    }

    @Test(arguments: [0, -1, 86_401])
    func rejectsAnInvalidTimeout(_ seconds: Double) {
        #expect(PaneWaitCommand.timeoutError(seconds)?.hasPrefix("--timeout ") == true)
        #expect(PaneWaitCommand.timeoutError(30) == nil)
        #expect(PaneWaitCommand.timeoutError(nil) == nil)
    }

    @Test func clientTimeoutIncludesTheStartBound() {
        #expect(PaneWaitCommand.clientTimeout(20) == 20 + CommandWaitDefaults.startTimeoutSeconds + 10)
        #expect(PaneWaitCommand.clientTimeout(nil) == CommandWaitDefaults.timeoutSeconds + CommandWaitDefaults.startTimeoutSeconds + 10)
    }

    @Test func exitStatusFollowsCommandWait() {
        #expect(CommandWaitCLI.exit(for: .exited, exitCode: 0, timeoutSeconds: 5).status == 0)
        let failed = CommandWaitCLI.exit(for: .exited, exitCode: 3, timeoutSeconds: 5)
        #expect(failed.status == XPCExitCode.commandFailed)
        #expect(failed.message == "command exited 3")
        let timedOut = CommandWaitCLI.exit(for: .timedOut, exitCode: nil, timeoutSeconds: 5)
        #expect(timedOut.status == XPCExitCode.waitIncomplete)
        #expect(timedOut.message == "still running after 5 seconds")
    }

    @Test func paneStateRequiresPaneOrTab() {
        #expect(throws: PaneCommandTargetCLI.PaneTargetError(message: "pane state needs --pane or --tab")) {
            try PaneCommandTargetCLI.validate(pane: nil, tab: nil, verb: "pane state").get()
        }
    }
}

struct PaneStateCLITests {
    private func reply(_ state: CommandRunStateName, exitCode: Int? = nil, durationMs: Int? = nil, startedAt: String? = nil) -> PaneStateReply {
        PaneStateReply(sessionID: UUID(), paneID: UUID(), tabID: UUID(), state: state, exitCode: exitCode, durationMs: durationMs, startedAt: startedAt)
    }

    @Test(arguments: [
        (CommandRunStateName.none, nil as Int?, nil as Int?, "none"),
        (.pending, nil, nil, "pending"),
        (.notRun, nil, nil, "not run"),
        (.exited, 3, 12_400, "exited 3 after 12.4 s"),
        (.exited, nil, nil, "exited with an unknown status"),
    ])
    func lineForEveryState(_ state: CommandRunStateName, _ exitCode: Int?, _ durationMs: Int?, _ expected: String) {
        let calendar = Calendar(identifier: .gregorian)
        #expect(PaneStateCLI.line(for: reply(state, exitCode: exitCode, durationMs: durationMs), calendar: calendar, locale: Locale(identifier: "en_US")) == expected)
    }

    @Test func stateLineNamesTheServer() {
        let calendar = Calendar(identifier: .gregorian)
        let server = ServerListItem(serverID: UUID(), name: "api", port: 8090, kind: .terminal, state: .listening, url: "u", pid: 4321)
        let reply = PaneStateReply(sessionID: UUID(), paneID: UUID(), tabID: UUID(), state: .none, server: server)
        #expect(PaneStateCLI.line(for: reply, calendar: calendar, locale: Locale(identifier: "en_US")) == "none (server api: listening, pid 4321)")
        var starting = server
        starting.state = .starting
        starting.pid = nil
        let pending = PaneStateReply(sessionID: UUID(), paneID: UUID(), tabID: UUID(), state: .none, server: starting)
        #expect(PaneStateCLI.line(for: pending, calendar: calendar, locale: Locale(identifier: "en_US")) == "none (server api: starting)")
    }

    @Test func runningLineShowsTheStartTime() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let line = PaneStateCLI.line(for: reply(.running, startedAt: "2027-01-15T08:00:00Z"), calendar: calendar, locale: Locale(identifier: "en_US"))
        #expect(line.hasPrefix("running since "))
        #expect(line.contains("8:00:00"))
    }
}
