// RemoteClientStatusTests.swift

import ArgumentParser
import BattyChannelCore
import BattyCLICore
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

    private func status(_ arguments: [String] = [], environment: [String: String] = ChannelDispatch.belfry, channel: (any RemoteChannelTransport)?) throws -> Outcome {
        let command = try StatusCommand.parse(arguments)
        return try outcome { output, report in
            try command.run(environment: environment, channel: channel, connect: { .failure(.appUnavailable) }, output: output, report: report)
        }
    }

    private func ping(reachable: Bool = true, environment: [String: String] = ChannelDispatch.belfry, channel: (any RemoteChannelTransport)?) throws -> Outcome {
        let command = try PingCommand.parse([])
        return try outcome { output, report in
            try command.run(environment: environment, channel: channel, ping: { (reachable, nil) }, output: output, report: report)
        }
    }

    private static func answering() throws -> ScriptedChannelTransport {
        ScriptedChannelTransport(result: try ChannelJSON(encoding: ChannelHello(handled: [.id, .sessionInfo])))
    }

    @Test func statusAndPingSayWhetherAClientAnswers() throws {
        let yes = "batty: remote terminal on cameron: Batty on MacBook answers requests from this terminal"
        let no = "batty: remote terminal on cameron: no Batty answers requests from this terminal: No Batty controls this terminal."
        let late = "batty: remote terminal on cameron: no Batty answers requests from this terminal: none answered within 4 seconds"
        for (transport, line) in [(try Self.answering(), yes), (ScriptedChannelTransport(.noClient), no), (ScriptedChannelTransport(.unknown), late)] {
            #expect(try status(channel: transport).reports.first == line)
            #expect(try ping(channel: transport).reports == [line])
            #expect(transport.actions == [.hello, .hello])
            #expect(transport.sent.map(\.limit) == [.seconds(3), .seconds(3)])
            #expect(transport.sent.map(\.total) == [.seconds(4), .seconds(4)])
        }
    }

    @Test func statusJSONHasTheClient() throws {
        func payload(_ transport: ScriptedChannelTransport) throws -> StatusJSONPayload {
            let text = try #require(try status(["--json"], channel: transport).output.first)
            return try JSONDecoder().decode(StatusJSONPayload.self, from: Data(text.utf8))
        }
        #expect(try payload(Self.answering()).client
            == StatusClientPayload(answers: true, status: "ok", mac: "MacBook", app: "Batty/1.7.0", verbs: ["id", "session info"]))
        #expect(try payload(ScriptedChannelTransport(status: .off, app: nil, mac: nil)).client
            == StatusClientPayload(answers: false, status: "off", mac: nil, app: nil, verbs: nil))
    }

    @Test func theirExitCodeIsTheServers() throws {
        for transport in [try Self.answering(), ScriptedChannelTransport(.unreachable)] {
            #expect(try status(channel: transport).exitCode == XPCExitCode.appUnavailable)
            #expect(try ping(channel: transport).exitCode == 0)
            #expect(try ping(reachable: false, channel: transport).exitCode == XPCExitCode.brokerUnreachable)
        }
    }

    @Test func nothingIsSentOutsideARemoteTerminalOrWithoutAChannel() throws {
        for environment in [[:], AgentContextNoteTests.full, AgentContextNoteRemoteRefusalTests.battyPane] {
            let transport = ScriptedChannelTransport(.noClient)
            #expect(try status(["--json"], environment: environment, channel: transport).reports == ["batty: app unavailable"])
            #expect(try ping(environment: environment, channel: transport).reports.isEmpty)
            #expect(transport.sent.isEmpty)
        }
        let without = try status(["--json"], channel: nil)
        #expect(without.reports == ["batty: app unavailable"])
        #expect(without.output == ["""
        {
          "exitCode" : 3,
          "message" : "batty: app unavailable",
          "state" : "appUnavailable"
        }
        """])
        #expect(try ping(channel: nil).reports.isEmpty)
    }
}
