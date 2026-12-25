// RemoteChannelBuiltTests.swift

import ArgumentParser
import BattyCLICore
import BattyXPCCore
import Foundation
import Testing
@testable import batty
@testable import BattyKit

struct RemoteChannelBuiltTests {
    @Test func aLiveChannelNeedsASocketAndASecret() {
        let named = ["BELFRY_TERMINAL_ID": "t", "BELFRY_HOST": "cameron"]
        let socket = ["BELFRY_SOCKET": "/nowhere/s"]
        for (environment, isLive) in [
            (named, false), (socket, false), (["BELFRY_STATUS_SECRET": "s"], false),
            (socket.merging(["BELFRY_STATUS_SECRET": "s"]) { $1 }, true), (socket.merging(["BELFRY_CONTROL_SECRET": "s"]) { $1 }, true),
            (socket.merging(["BELFRY_SECRET": "s"]) { $1 }, false), (["BELFRY_SOCKET": "", "BELFRY_STATUS_SECRET": "s"], false),
        ] {
            let environment = environment.merging(named) { $1 }
            #expect((RemoteChannel.live(environment: environment, channelIsBuilt: true) != nil) == isLive, "\(environment)")
            #expect(BelfryTerminalContext.hasChannel(in: environment, channelIsBuilt: true) == isLive, "\(environment)")
        }
    }

    /// Both ends are off together: `batty` sends nothing, and the app takes nothing.
    @Test @MainActor func thisBuildHasNoChannel() {
        let environment = ["BELFRY_TERMINAL_ID": "t", "BELFRY_HOST": "cameron", "BELFRY_SOCKET": "/nowhere/s", "BELFRY_STATUS_SECRET": "s"]
        #expect(!RemoteVerbTable.channelIsBuilt)
        #expect(RemoteTerminalBridge.takesProgramRequests == RemoteVerbTable.channelIsBuilt)
        #expect(RemoteChannel.live(environment: environment) == nil)
        #expect(!BelfryTerminalContext.hasChannel(in: environment))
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

    @Test func aBuildWithoutTheChannelListsNothingOfIt() {
        let flags = MCPToolGroupsTests.remoteOn
        let codes = CapabilitiesCommand.exitCodes(flags: flags, channelIsBuilt: false)
        #expect(codes.map(\.code) == [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 64])
        #expect(!codes.contains { $0.meaning.contains("In a remote terminal") })
        for path in RemoteVerbTableTests.channelClient {
            #expect(RemoteVerbTable.place(for: path, channelIsBuilt: false) == .refused)
            #expect(!RemoteVerbTable.works(path, channelIsBuilt: false))
        }
    }

    @Test func everyExitCodeIsListed() throws {
        let codes = CapabilitiesCommand.exitCodes(flags: MCPToolGroupsTests.remoteOn, channelIsBuilt: true)
        #expect(codes.map(\.code) == [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 64])
        for code: Int32 in [3, 4, 5, 11, 12] {
            #expect(try #require(codes.first { $0.code == code }).meaning.contains("In a remote terminal"), "\(code)")
        }
        let off = FeatureFlags(sharedProjectImages: true)
        #expect(CapabilitiesCommand.exitCodes(flags: off, channelIsBuilt: true) == CapabilitiesCommand.exitCodes(flags: off))
    }
}
