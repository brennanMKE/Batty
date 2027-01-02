// RemoteClientStatusTests.swift

import ArgumentParser
import BattyChannelCore
import BattyCLICore
@testable import BattyCLITestSupport
@testable import BattyCommandsTestSupport
import BattyXPCCore
import Foundation
import Testing
@testable import batty

struct RemoteClientStatusTests {
    private struct Outcome {
        var output: [String] = []
        var reports: [String] = []
        var exitCode: Int32 = 0
    }

    private func outcome(_ run: ((String) -> Void, (String) -> Void) throws -> Void) throws -> Outcome {
        var outcome = Outcome()
        var output: [String] = []
        var reports: [String] = []
        do {
            try run({ output.append($0) }, { reports.append($0) })
        } catch let code as ExitCode {
            outcome.exitCode = code.rawValue
        }
        outcome.output = output
        outcome.reports = reports
        return outcome
    }

    /// The server's own Batty records an issue when it is asked, unless `asksServer`.
    private func status(_ arguments: [String] = [], environment: [String: String] = ChannelDispatch.belfry, channel: (any RemoteChannelTransport)?, asksServer: Bool = false) throws -> Outcome {
        let command = try StatusCommand.parse(arguments)
        return try outcome { output, report in
            try command.run(environment: environment, channel: channel, connect: {
                if !asksServer { Issue.record("asked the server's Batty") }
                return .failure(.appUnavailable)
            }, output: output, report: report)
        }
    }

    private func ping(_ arguments: [String] = [], reachable: Bool = true, environment: [String: String] = ChannelDispatch.belfry, channel: (any RemoteChannelTransport)?, asksServer: Bool = false) throws -> Outcome {
        let command = try PingCommand.parse(arguments)
        return try outcome { output, report in
            try command.run(environment: environment, channel: channel, ping: {
                if !asksServer { Issue.record("asked the server's broker") }
                return (reachable, nil)
            }, output: output, report: report)
        }
    }

    private func payload(_ outcome: Outcome) throws -> StatusJSONPayload {
        try JSONDecoder().decode(StatusJSONPayload.self, from: Data(try #require(outcome.output.first).utf8))
    }

    private static func answering() throws -> ScriptedChannelTransport {
        ScriptedChannelTransport(result: try ChannelJSON(encoding: ChannelHello(handled: [.id, .sessionInfo])))
    }

    @Test func anAnswerIsExitZeroWithoutTheServersBatty() throws {
        let transport = try Self.answering()
        for outcome in [try status(channel: transport), try ping(channel: transport), try status(["--on", "client"], channel: transport)] {
            #expect(outcome.output == ["batty: Batty 1.7.0 on MacBook takes requests from this terminal"])
            #expect(outcome.reports.isEmpty)
            #expect(outcome.exitCode == 0)
        }
        #expect(transport.actions == [.hello, .hello, .hello])
        #expect(transport.sent.allSatisfy { $0.limit == .seconds(3) && $0.total == .seconds(4) })

        let json = try status(["--json"], channel: transport)
        #expect(json.exitCode == 0 && json.reports.isEmpty && json.output.count == 1)
        #expect(try payload(json) == .ok(client: StatusClientPayload(answers: true, status: "ok", mac: "MacBook", app: "Batty/1.7.0", verbs: ["id", "session info"])))
        let keys = try #require(JSONSerialization.jsonObject(with: Data(json.output[0].utf8)) as? [String: Any]).keys
        #expect(Set(keys) == ["state", "exitCode", "client"])
    }

    @Test func anAnswerWithoutNamesIsStillAnAnswer() throws {
        let transport = ScriptedChannelTransport(app: nil, mac: nil)
        #expect(try ping(channel: transport).output == ["batty: Batty on the Mac showing this terminal takes requests from this terminal"])
    }

    @Test(arguments: [
        (ScriptedChannelTransport(.noClient), "noClient", XPCExitCode.appUnavailable, "No Batty controls this terminal."),
        (ScriptedChannelTransport(.clientLacksChannel(app: "Batty/1.6.4")), "clientLacksChannel", 1, "Batty 1.6.4 on the Mac showing this terminal can't take requests"),
        (ScriptedChannelTransport(.unknown), "unknown", XPCExitCode.sessionTerminated, "No Batty answered within 4 seconds."),
        (ScriptedChannelTransport(status: .off, app: nil, mac: nil), "off", XPCExitCode.requestFailed, "Requests from programs is set to Never for this server"),
    ])
    func eachFailureHasItsOwnExitCodeAndState(transport: ScriptedChannelTransport, state: String, exitCode: Int32, message: String) throws {
        for outcome in [try status(channel: transport), try ping(channel: transport)] {
            #expect(outcome.output.isEmpty)
            #expect(outcome.reports.count == 1 && outcome.reports[0].hasPrefix("batty: \(message)"), "\(outcome.reports)")
            #expect(outcome.exitCode == exitCode)
        }
        let json = try status(["--json"], channel: transport)
        #expect(json.exitCode == exitCode)
        let payload = try payload(json)
        #expect(payload.state == state && payload.exitCode == exitCode && payload.status == nil)
        #expect(payload.message == json.reports.first)
        #expect(payload.client == StatusClientPayload(answers: false, status: state, mac: nil, app: nil, verbs: nil))
    }

    @Test func withoutAChannelStatusStillPrintsJSON() throws {
        let json = try status(["--json"], channel: nil)
        #expect(json.exitCode == 1)
        let payload = try payload(json)
        #expect(payload.state == "noChannel" && payload.exitCode == 1 && payload.client == nil && payload.status == nil)
        #expect(payload.message == json.reports.first)
        let plain = try ping(channel: nil)
        #expect(plain.exitCode == 1 && plain.output.isEmpty)
        #expect(plain.reports == json.reports)
    }

    @Test func onHostAsksOnlyTheServer() throws {
        let transport = ScriptedChannelTransport(.noClient)
        for channel in [transport, nil] {
            let json = try status(["--on", "host", "--json"], channel: channel, asksServer: true)
            #expect(json.reports == ["batty: app unavailable"])
            #expect(json.exitCode == XPCExitCode.appUnavailable)
            #expect(try payload(json) == .failure(state: "appUnavailable", exitCode: XPCExitCode.appUnavailable, message: "batty: app unavailable"))
            let reached = try ping(["--on", "host"], channel: channel, asksServer: true)
            #expect(reached.exitCode == 0 && reached.reports.isEmpty)
            #expect(reached.output == [AgentContextNote.pingLine(reachable: true, message: nil, environment: ChannelDispatch.belfry)])
            #expect(try ping(["--on", "host"], reachable: false, channel: channel, asksServer: true).exitCode == XPCExitCode.brokerUnreachable)
        }
        #expect(transport.sent.isEmpty)
    }

    @Test func nothingChangesOutsideARemoteTerminal() throws {
        for environment in [[:], AgentContextNoteFixtures.full, AgentContextNoteFixtures.battyPane] {
            let transport = ScriptedChannelTransport(.noClient)
            let json = try status(["--json"], environment: environment, channel: transport, asksServer: true)
            #expect(json.reports == ["batty: app unavailable"])
            #expect(json.output == ["""
            {
              "exitCode" : 3,
              "message" : "batty: app unavailable",
              "state" : "appUnavailable"
            }
            """])
            let ping = try ping(environment: environment, channel: transport, asksServer: true)
            #expect(ping.output == ["batty: broker reachable"] && ping.reports.isEmpty && ping.exitCode == 0)
            #expect(transport.sent.isEmpty)
        }
    }
}
