// RunMemberControlTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

nonisolated struct RunMemberControlTests {
    private static func rule(_ info: TerminalInfo, _ permissions: [String] = ["controlOwn", "controlOthers"], hadControl: Bool = false, mayRemain: Bool = false) -> RunMemberControl {
        RunMemberControl.of(info, device: RunMemberControlFixtures.device(permissions), myClient: "batty", hadControl: hadControl, ownStreamMayRemain: mayRemain)
    }

    @Test func everyCreatorPermissionAndHolderHasOneAnswer() {
        let mine = TerminalCreator.device(name: "This Mac", keyHash: RunMemberControlFixtures.myKey)
        let creators: [TerminalCreator?] = [mine, .device(name: "Other", keyHash: RunMemberControlFixtures.otherKey), .local(client: "belfry"), .unknown(type: "x"), nil]
        for creator in creators {
            for permissions in [[], ["controlOwn"], ["controlOthers"], ["controlOwn", "controlOthers"], ["observeOthers", "observeLocal"]] {
                for policy in [ControllerPolicy.any, .creatorOnly, .unknown("x")] {
                    let holders: [(key: String?, stream: String?)] = [
                        (nil, nil), (RunMemberControlFixtures.myKey, nil), (RunMemberControlFixtures.otherKey, nil), ("", nil),
                        (RunMemberControlFixtures.myKey, RunMemberControlFixtures.ownStream), (RunMemberControlFixtures.myKey, RunMemberControlFixtures.otherStream), (RunMemberControlFixtures.otherKey, RunMemberControlFixtures.ownStream), ("", RunMemberControlFixtures.ownStream),
                    ]
                    for (holder, stream) in holders {
                        // A name alone proves nothing.
                        let isFree = holder == nil || (holder == RunMemberControlFixtures.myKey && stream == RunMemberControlFixtures.ownStream)
                        let allowed = permissions.contains("controlOwn") && (creator == mine || (permissions.contains("controlOthers") && policy == .any))
                        let expected: RunMemberControl = !allowed ? .watch(mayTake: false) : isFree ? .control : .watch(mayTake: true)
                        // What the app calls itself doesn't matter.
                        for client in ["batty", "batty-beta", nil] {
                            #expect(Self.rule(RunMemberControlFixtures.info(creator: creator, client: client, holder: holder, stream: stream, policy: policy), permissions) == expected,
                                    "\(String(describing: creator)) \(permissions) \(policy) \(holder ?? "free") \(stream ?? "no name")")
                        }
                    }
                }
            }
        }
    }

    /// The time since the Tab lost its stream says nothing about a stream with a name.
    @Test func aNameSaysWhoseTheStreamIs() {
        for (hadControl, mayRemain) in [(false, false), (true, false), (true, true), (false, true)] {
            #expect(Self.rule(RunMemberControlFixtures.info(holder: RunMemberControlFixtures.myKey, stream: RunMemberControlFixtures.ownStream), hadControl: hadControl, mayRemain: mayRemain) == .control)
            #expect(Self.rule(RunMemberControlFixtures.info(holder: RunMemberControlFixtures.myKey, stream: RunMemberControlFixtures.otherStream), hadControl: hadControl, mayRemain: mayRemain) == .watch(mayTake: true))
        }
    }

    @Test func anotherProgramOfThisMacIsNotRobbed() {
        let held = RunMemberControlFixtures.info(client: "belfry", holder: RunMemberControlFixtures.myKey)
        #expect(Self.rule(held) == .watch(mayTake: true))
        #expect(Self.rule(held, hadControl: true) == .watch(mayTake: true))
        #expect(Self.rule(held, hadControl: true, mayRemain: true) == .control)
        // An attach that the server hasn't confirmed can be this Tab's own too.
        #expect(Self.rule(held, mayRemain: true) == .control)
        #expect(Self.rule(RunMemberControlFixtures.info(holder: RunMemberControlFixtures.otherKey), hadControl: true, mayRemain: true) == .watch(mayTake: true))
    }

    @Test func aProgramsTerminalIsOnlyWatchedAtFirst() {
        let agent = RunMemberControlFixtures.info(labels: [RemoteAgentLabels.nameKey: "ios-build", RemoteAgentLabels.agentKey: "claude"])
        for info in [RunMemberControlFixtures.info(parent: "t0"), agent] {
            #expect(Self.rule(info) == .watch(mayTake: true))
            // The user took it, and the connection dropped.
            #expect(Self.rule(info, hadControl: true) == .control)
        }
        #expect(Self.rule(RunMemberControlFixtures.info(policy: .creatorOnly, parent: "t0")) == .watch(mayTake: false))
    }
}
