// ChannelVerbTableTests.swift

@testable import BattyChannelCore
@testable import batty
import BattyXPCCore
import Testing

/// Holds the channel to the CLI's own names, so that no second vocabulary appears.
struct ChannelVerbTableTests {
    private func parameters(_ name: String) -> Set<String>? {
        CapabilitiesCommand.verbs().first { $0.name == name }.map { Set($0.inputSchema.properties.keys) }
    }

    /// `terminal show` gets its command with #1234 part C.
    @Test func everyVerbButHelloIsACLIVerb() {
        #expect(ChannelVerb.allCases.filter { parameters($0.commandPath) == nil } == [.hello, .terminalShow])
    }

    @Test func everyFieldIsAParameterOfItsVerb() throws {
        for verb in ChannelVerb.allCases where verb != .hello && verb != .terminalShow {
            let known = try #require(parameters(verb.commandPath))
            #expect(verb.fields.map(\.name).filter { !known.contains($0) } == [], "\(verb)")
        }
    }

    @Test func refusedNamesAreRealParameterNames() {
        let all = CapabilitiesCommand.verbs().reduce(into: Set<String>()) { $0.formUnion($1.inputSchema.properties.keys) }
        #expect(ChannelVerb.refusedNames.subtracting(all) == ["window"])
    }

    @Test(arguments: ChannelVerb.allCases)
    func everyActionNamesItsVerb(_ verb: ChannelVerb) throws {
        #expect(ChannelFixture.fullAction(verb).verb == verb)
        for args in ChannelFixture.argSets(verb) {
            #expect(try ChannelRequest.validate(ChannelFixture.body(verb, args: args)).action.verb == verb)
        }
    }

    @Test func onlyVerbsThatChangeOrShowSomethingAsk() {
        #expect(ChannelVerb.allCases.filter { $0.kind != .tell } == [.projectCreate, .projectEdit, .sessionRename, .sessionSet, .tabRename, .backgroundApply,
                                                                          .sessionRemind, .reminderCancel, .sessionMute, .sessionUnmute, .terminalShow])
    }
}
