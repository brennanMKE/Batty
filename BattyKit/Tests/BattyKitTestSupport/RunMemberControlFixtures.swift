// RunMemberControlFixtures.swift

@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol

nonisolated enum RunMemberControlFixtures {
    static let myKey = "abc"
    static let otherKey = "ffee"

    static func device(_ permissions: [String] = ["controlOwn", "controlOthers"]) -> DeviceInfo {
        DeviceInfo(deviceName: "This Mac", keyHash: RunMemberControlFixtures.myKey, permissions: permissions)
    }

    static let ownStream = ControllerStreamName.of(GatewayStreamName.of(terminalID: "t1", client: "batty"))

    /// As `belfry control` names its stream.
    static let otherStream = "0f8fad5b-d9cb-469f-a165-70867728950e"

    /// `holder` is the key that has control; an empty one is a local client's. `stream` is what it
    /// calls its stream; an older one gives no name.
    static func info(creator: TerminalCreator? = .device(name: "This Mac", keyHash: RunMemberControlFixtures.myKey), client: String? = "batty", holder: String? = nil, stream: String? = nil,
                     policy: ControllerPolicy = .any, parent: String? = nil, labels: [String: String] = [:]) -> TerminalInfo {
        TerminalInfo(
            id: "t1", title: "zsh", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24,
            controller: holder.map { _ in "Somebody" }, controlledBy: holder.flatMap { $0.isEmpty ? nil : .device(name: "Somebody", keyHash: $0) },
            creator: creator, client: client, labels: labels, controllerPolicy: policy, parent: parent, controllerStream: stream)
    }
}
