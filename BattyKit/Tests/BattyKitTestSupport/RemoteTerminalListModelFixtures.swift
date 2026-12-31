// RemoteTerminalListModelFixtures.swift

@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol

/// Answers by call kind and server pin.
nonisolated final class FakeTargetedGatewayCalls: GatewayCalling, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [GatewayCall] = []
    private var replies: [String: Result<GatewayReply, GatewayCallError>] = [:]

    var calls: [GatewayCall] { lock.withLock { recorded } }
    /// Consulted before the kind-and-pin answers; nil falls through to them.
    var answerCall: (@Sendable (GatewayCall) -> Result<GatewayReply, GatewayCallError>?)? {
        get { lock.withLock { override } }
        set { lock.withLock { override = newValue } }
    }
    private var override: (@Sendable (GatewayCall) -> Result<GatewayReply, GatewayCallError>?)?

    func answer(_ kind: String, pin: String, with result: Result<GatewayReply, GatewayCallError>) {
        lock.withLock { replies["\(kind) \(pin)"] = result }
    }

    func call(_ call: GatewayCall) async throws(GatewayCallError) -> GatewayReply {
        let result = lock.withLock {
            recorded.append(call)
            if let answer = override?(call) { return answer }
            return replies["\(call.kind) \(call.target?.pin ?? "")"] ?? .success(.done)
        }
        return try result.get()
    }
}

enum RemoteTerminalListModelFixtures {
    static let me = "cc33"
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let gordon = RemoteServerRef(pin: "aa11", name: "gordon")

    static func terminal(_ id: String, creator: TerminalCreator? = .device(name: "Batty", keyHash: RemoteTerminalListModelFixtures.me), client: String? = "batty", state: TerminalState = .running,
                         created: TimeInterval = -600, lastOutput: TimeInterval? = nil, controller: String? = nil, observers: Int = 0,
                         labels: [String: String] = [:], tags: [String] = [], controlledBy: TerminalCreator? = nil,
                         lastInput: TimeInterval? = nil) -> TerminalInfo {
        TerminalInfo(id: id, title: "zsh", workingDirectory: "/src", command: "make", createdAt: RemoteTerminalListModelFixtures.now.addingTimeInterval(created),
                     lastOutputAt: lastOutput.map { RemoteTerminalListModelFixtures.now.addingTimeInterval($0) }, columns: 120, rows: 40, controller: controller,
                     controlledBy: controlledBy, observerCount: observers, state: state, creator: creator, client: client, labels: labels,
                     tags: tags, lastInputAt: lastInput.map { RemoteTerminalListModelFixtures.now.addingTimeInterval($0) })
    }
}
