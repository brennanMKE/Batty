// RunMemberControlTests.swift

@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

nonisolated struct RunMemberControlTests {
    static let myKey = "abc"
    static let otherKey = "ffee"

    static func device(_ permissions: [String] = ["controlOwn", "controlOthers"]) -> DeviceInfo {
        DeviceInfo(deviceName: "This Mac", keyHash: myKey, permissions: permissions)
    }

    static let ownStream = ControllerStreamName.of(GatewayStreamName.of(terminalID: "t1", client: "batty"))
    /// As `belfry control` names its stream.
    static let otherStream = "0f8fad5b-d9cb-469f-a165-70867728950e"

    /// `holder` is the key that has control; an empty one is a local client's. `stream` is what it
    /// calls its stream; an older one gives no name.
    static func info(creator: TerminalCreator? = .device(name: "This Mac", keyHash: myKey), client: String? = "batty", holder: String? = nil, stream: String? = nil,
                     policy: ControllerPolicy = .any, parent: String? = nil, labels: [String: String] = [:]) -> TerminalInfo {
        TerminalInfo(
            id: "t1", title: "zsh", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24,
            controller: holder.map { _ in "Somebody" }, controlledBy: holder.flatMap { $0.isEmpty ? nil : .device(name: "Somebody", keyHash: $0) },
            creator: creator, client: client, labels: labels, controllerPolicy: policy, parent: parent, controllerStream: stream)
    }

    private static func rule(_ info: TerminalInfo, _ permissions: [String] = ["controlOwn", "controlOthers"], hadControl: Bool = false, mayRemain: Bool = false) -> RunMemberControl {
        RunMemberControl.of(info, device: device(permissions), myClient: "batty", hadControl: hadControl, ownStreamMayRemain: mayRemain)
    }

    @Test func everyCreatorPermissionAndHolderHasOneAnswer() {
        let mine = TerminalCreator.device(name: "This Mac", keyHash: Self.myKey)
        let creators: [TerminalCreator?] = [mine, .device(name: "Other", keyHash: Self.otherKey), .local(client: "belfry"), .unknown(type: "x"), nil]
        for creator in creators {
            for permissions in [[], ["controlOwn"], ["controlOthers"], ["controlOwn", "controlOthers"], ["observeOthers", "observeLocal"]] {
                for policy in [ControllerPolicy.any, .creatorOnly, .unknown("x")] {
                    let holders: [(key: String?, stream: String?)] = [
                        (nil, nil), (Self.myKey, nil), (Self.otherKey, nil), ("", nil),
                        (Self.myKey, Self.ownStream), (Self.myKey, Self.otherStream), (Self.otherKey, Self.ownStream), ("", Self.ownStream),
                    ]
                    for (holder, stream) in holders {
                        // A name alone proves nothing.
                        let isFree = holder == nil || (holder == Self.myKey && stream == Self.ownStream)
                        let allowed = permissions.contains("controlOwn") && (creator == mine || (permissions.contains("controlOthers") && policy == .any))
                        let expected: RunMemberControl = !allowed ? .watch(mayTake: false) : isFree ? .control : .watch(mayTake: true)
                        // What the app calls itself doesn't matter.
                        for client in ["batty", "batty-beta", nil] {
                            #expect(Self.rule(Self.info(creator: creator, client: client, holder: holder, stream: stream, policy: policy), permissions) == expected,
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
            #expect(Self.rule(Self.info(holder: Self.myKey, stream: Self.ownStream), hadControl: hadControl, mayRemain: mayRemain) == .control)
            #expect(Self.rule(Self.info(holder: Self.myKey, stream: Self.otherStream), hadControl: hadControl, mayRemain: mayRemain) == .watch(mayTake: true))
        }
    }

    @Test func anotherProgramOfThisMacIsNotRobbed() {
        let held = Self.info(client: "belfry", holder: Self.myKey)
        #expect(Self.rule(held) == .watch(mayTake: true))
        #expect(Self.rule(held, hadControl: true) == .watch(mayTake: true))
        #expect(Self.rule(held, hadControl: true, mayRemain: true) == .control)
        // An attach that the server hasn't confirmed can be this Tab's own too.
        #expect(Self.rule(held, mayRemain: true) == .control)
        #expect(Self.rule(Self.info(holder: Self.otherKey), hadControl: true, mayRemain: true) == .watch(mayTake: true))
    }

    @Test func aProgramsTerminalIsOnlyWatchedAtFirst() {
        let agent = Self.info(labels: [RemoteAgentLabels.nameKey: "ios-build", RemoteAgentLabels.agentKey: "claude"])
        for info in [Self.info(parent: "t0"), agent] {
            #expect(Self.rule(info) == .watch(mayTake: true))
            // The user took it, and the connection dropped.
            #expect(Self.rule(info, hadControl: true) == .control)
        }
        #expect(Self.rule(Self.info(policy: .creatorOnly, parent: "t0")) == .watch(mayTake: false))
    }
}
