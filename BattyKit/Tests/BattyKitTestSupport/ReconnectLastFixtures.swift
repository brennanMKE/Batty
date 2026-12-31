// ReconnectLastFixtures.swift

@testable import BattyHostTestSupport
import AppKit
@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol

/// A store whose registry has listed gordon's terminals, with no remote Tab
/// closed in this launch: what the app knows right after a relaunch.
@MainActor
enum RemoteRelaunch {
    static let me = "cc33"
    static let t0 = Date(timeIntervalSince1970: 1_000)

    static func own(_ id: String, inputAt seconds: TimeInterval? = nil, controller: String? = nil, state: TerminalState = .running,
                    purpose: TerminalPurpose = .interactive, mine: Bool = true, labels: [String: String] = [:]) -> TerminalInfo {
        TerminalInfo(id: id, title: "zsh", createdAt: t0, columns: 80, rows: 24, controller: controller,
                     controlledBy: controller.map { .device(name: $0, keyHash: "dd44") }, state: state,
                     creator: mine ? .device(name: "Batty", keyHash: me) : .device(name: "Joe", keyHash: "dd44"),
                     client: "batty", labels: labels, purpose: purpose, lastInputAt: seconds.map { t0.addingTimeInterval($0) })
    }

    static func fixture(listing listed: [TerminalInfo]) async -> (RemoteCreateFixture, FakeTargetedGatewayCalls) {
        let f = RemoteCreateFixture()
        let calls = FakeTargetedGatewayCalls()
        f.store.remoteCalls = calls
        f.store.remoteTerminalRegistry = f.store.makeRemoteTerminalRegistry(clock: TestClock(), wakeCenter: nil)
        calls.answer("device", pin: "aa11", with: .success(.device(DeviceInfo(deviceName: "Batty", keyHash: me, permissions: ["controlOwn"]))))
        calls.answer("terminals", pin: "aa11", with: .success(.terminals(listed)))
        await f.store.remoteTerminalRegistry.refresh(pins: ["aa11"])
        return (f, calls)
    }
}
