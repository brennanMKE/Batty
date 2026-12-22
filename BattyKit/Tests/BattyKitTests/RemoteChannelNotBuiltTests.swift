// RemoteChannelNotBuiltTests.swift

import ArgumentParser
import BattyCLICore
import BattyXPCCore
import Foundation
import Testing
@testable import batty

struct RemoteChannelNotBuiltTests {
    /// Both change together when the CLI gets a real transport.
    @Test func theReleasedCLIHasNoChannel() {
        var environment = ChannelDispatch.belfry
        environment["BELFRY_STATUS_SECRET"] = "test"
        environment["BELFRY_SECRET"] = "test"
        #expect(!RemoteVerbTable.channelIsBuilt)
        #expect(RemoteChannel.live(environment: environment) == nil)
    }

    @Test func withoutAChannelEveryVerbIsAsBefore() throws {
        for path in RemoteVerbTableTests.channelClient.union(RemoteVerbTableTests.unbuiltClient).union(RemoteVerbTableTests.refused).sorted() {
            let arguments = path.split(separator: " ").map(String.init) + (RemoteTerminalRouterTests.arguments[path] ?? [])
            let run = try ChannelDispatch(arguments, channel: nil)
            #expect(run.exitCode == 1, "\(path)")
            #expect(run.reports == [RemoteVerbTable.refusalMessage(path: path, context: RemoteChannelClientTests.context)])
            #expect(run.output.isEmpty)
        }
    }

    /// The refusal comes before the options are read, and there is no JSON.
    @Test(arguments: [["--session", "garbage"], ["--json"], ["--include-dimensions"]])
    func optionsDoNotChangeTheRefusal(options: [String]) throws {
        for (path, verb) in [("list", ["list"]), ("session info", ["session", "info"])] {
            let run = try ChannelDispatch(verb + options, channel: nil)
            #expect(run.reports == [RemoteVerbTable.refusalMessage(path: path, context: RemoteChannelClientTests.context)])
            #expect(run.output.isEmpty)
        }
    }

    /// Only the listed verbs use a channel, so having one changes nothing for the rest.
    @Test func aChannelChangesOnlyItsOwnVerbs() throws {
        for path in RemoteVerbTableTests.unbuiltClient.union(RemoteVerbTableTests.refused).sorted() {
            let transport = ScriptedChannelTransport(.noClient)
            let arguments = path.split(separator: " ").map(String.init) + (RemoteTerminalRouterTests.arguments[path] ?? [])
            #expect(try ChannelDispatch(arguments, channel: transport).exitCode == 1, "\(path)")
            #expect(transport.sent.isEmpty, "\(path)")
        }
    }

    @Test func capabilitiesExitCodesAndMCPListAreAsBefore() {
        let flags = MCPToolGroupsTests.remoteOn
        let codes = CapabilitiesCommand.exitCodes(flags: flags)
        #expect(codes.map(\.code) == [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 64])
        #expect(!codes.contains { $0.meaning.contains("In a remote terminal") })
        for path in RemoteVerbTableTests.channelClient {
            #expect(RemoteVerbTable.place(for: path) == .refused)
            #expect(!RemoteVerbTable.works(path))
        }
    }

    @Test func everyExitCodeIsListedOnceBuilt() throws {
        let codes = CapabilitiesCommand.exitCodes(flags: MCPToolGroupsTests.remoteOn, channelIsBuilt: true)
        #expect(codes.map(\.code) == [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 64])
        for code: Int32 in [3, 4, 5, 11, 12] {
            #expect(try #require(codes.first { $0.code == code }).meaning.contains("In a remote terminal"), "\(code)")
        }
        let off = FeatureFlags(sharedProjectImages: true)
        #expect(CapabilitiesCommand.exitCodes(flags: off, channelIsBuilt: true) == CapabilitiesCommand.exitCodes(flags: off))
    }
}
