// ChannelVerbTableTests.swift

@testable import BattyChannelCore
@testable import batty
@testable import BattyCLITestSupport
@testable import BattyCommandsTestSupport
import BattyXPCCore
import Testing

/// Holds the channel to the CLI's own names, so that no second vocabulary appears.
struct ChannelVerbTableTests {
    /// Options that `project create` and `edit` still read and no list has.
    private static let unlisted = Set(ProjectWriteOptions.unlistedProperties.keys)

    private func parameters(_ name: String) -> Set<String>? {
        CapabilitiesCommand.verbs(flags: MCPToolGroupsFixtures.remoteOn).first { $0.name == name }.map { Set($0.inputSchema.properties.keys) }
    }

    @Test func everyVerbButHelloIsACLIVerb() {
        #expect(ChannelVerb.allCases.filter { parameters($0.commandPath) == nil } == [.hello])
    }

    @Test func everyFieldIsAParameterOfItsVerb() throws {
        for verb in ChannelVerb.allCases where verb != .hello {
            let known = try #require(parameters(verb.commandPath)).union([.projectCreate, .projectEdit].contains(verb) ? Self.unlisted : [])
            // `terminal show` names these as `remote attach` does.
            let fields = verb.fields.map(\.name).map { verb == .terminalShow ? ["mode": "observe", "placement": "split"][$0] ?? $0 : $0 }
            // `pane split` sends `terminal.show` too, with its `pane`. `tab new` makes the terminal that it names, and the reason; `pane close` calls it `pane`.
            let own: [ChannelVerb: [String]] = [.tabNew: ["ids", "reason"], .sessionNew: ["ids", "reason"], .paneClose: ["ids"], .terminalShow: ["pane"]]
            #expect(fields.filter { !known.contains($0) } == own[verb] ?? [], "\(verb)")
        }
    }

    @Test func refusedNamesAreRealParameterNames() {
        let all = CapabilitiesCommand.verbs().reduce(into: Self.unlisted) { $0.formUnion($1.inputSchema.properties.keys) }
        #expect(ChannelVerb.refusedNames.subtracting(all) == ["window"])
    }

    @Test(arguments: ChannelVerb.allCases)
    func everyActionNamesItsVerb(_ verb: ChannelVerb) throws {
        #expect(ChannelFixture.fullAction(verb).verb == verb)
        for args in ChannelFixture.argSets(verb) {
            #expect(try ChannelRequest.validate(ChannelFixture.body(verb, args: args)).action.verb == verb)
        }
    }

    @Test func eachVerbHasItsKindAndNoneAsks() {
        func verbs(_ kind: ChannelVerb.Kind) -> [ChannelVerb] { ChannelVerb.allCases.filter { $0.kind == kind } }
        #expect(verbs(.tell) == [.hello, .id, .list, .sessionInfo, .notify, .projectList, .backgroundList, .reminderList, .paneClose, .bellList])
        #expect(verbs(.show) == [.terminalShow, .tabNew, .sessionNew])
        #expect(verbs(.edit) == [.projectCreate, .projectEdit, .projectOpen, .sessionRename, .sessionSet, .tabRename, .backgroundApply, .sessionRemind, .reminderCancel, .sessionMute, .sessionUnmute, .paneSplit,
                                  .paneFocus, .tabFocus, .sessionFocus, .paneHide, .paneShow, .bellClear, .bellJump, .tabClose, .sessionClose])
        #expect(ChannelHello(handled: ChannelVerb.allCases).verbs.allSatisfy { !$0.asks })
    }
}
