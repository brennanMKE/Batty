// RemoteTerminalRegistryFixtures.swift

@testable import BattyHostTestSupport
import AppKit
@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol

@MainActor
final class RemoteRegistryFixture {
    static let me = "cc33"
    static let gordon = RemoteServerRef(pin: "aa11", name: "gordon")
    static let joe = RemoteServerRef(pin: "bb22", name: "joe")

    let testDefaults: TestDefaults
    let calls = FakeTargetedGatewayCalls()
    let clock = TestClock()
    let wake = NotificationCenter()
    var gate = true
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    var servers: [RemoteServerRef]
    var openTabs: [OpenRemoteTab] = []
    var waitingPins: Set<String> = []
    var access: [String] = []
    var capabilities: [String: [String]] = [:]
    /// Terminals `isAccountedFor` names.
    var accounted: Set<String> = []
    /// Asked in place of `calls`.
    var heldCalls: (any GatewayCalling)?
    /// Pushes lists where a server's `capabilities` say so.
    var data: FakeRemoteData?

    init(servers: [RemoteServerRef] = [gordon], defaults: TestDefaults = TestDefaults()) {
        self.servers = servers
        testDefaults = defaults
    }

    var defaults: UserDefaults { testDefaults.defaults }

    func registry() -> RemoteTerminalRegistry {
        RemoteTerminalRegistry(
            calls: { [unowned self] in heldCalls ?? calls },
            clock: clock,
            defaults: defaults,
            gateOpen: { [unowned self] in gate },
            servers: { [unowned self] in servers },
            openTabs: { [unowned self] in openTabs },
            waitingPins: { [unowned self] in waitingPins },
            noteAccess: { [unowned self] pin, _ in access.append(pin) },
            capabilities: { [unowned self] pin in capabilities[pin] },
            isAccountedFor: { [unowned self] _, terminal in accounted.contains(terminal.id) },
            now: { [unowned self] in now },
            uptime: { [clock] in clock.now.timeIntervalSince1970 },
            wakeCenter: wake,
            clientName: "batty",
            data: data,
            noteInfo: { [unowned self] pin, info in capabilities[pin] = info.capabilities }
        )
    }

    func device(_ permissions: [String] = ["controlOwn"], pin: String = "aa11") {
        calls.answer("device", pin: pin, with: .success(.device(DeviceInfo(deviceName: "Batty", keyHash: Self.me, permissions: permissions))))
    }

    func terminals(_ list: [TerminalInfo], pin: String = "aa11") {
        calls.answer("terminals", pin: pin, with: .success(.terminals(list)))
    }

    func terminalCalls(pin: String? = nil) -> Int {
        calls.calls.filter { $0.kind == "terminals" && (pin == nil || $0.target?.pin == pin) }.count
    }

    static func terminal(_ id: String, mine: Bool = true, client: String? = "batty", state: TerminalState = .running, labels: [String: String] = [:],
                         controller: String? = nil, parent: String? = nil) -> TerminalInfo {
        TerminalInfo(id: id, title: "zsh", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24, controller: controller, state: state,
                     creator: mine ? .device(name: "Batty", keyHash: me) : .device(name: "Joe", keyHash: "dd44"), client: client, labels: labels, parent: parent)
    }

    func statuses(_ list: [TerminalRecordStatus], pin: String = "aa11") {
        calls.answer("terminalStatuses", pin: pin, with: .success(.terminalStatuses(list)))
    }

    func statusCalls() -> [GatewayCall] {
        calls.calls.filter { $0.kind == "terminalStatuses" }
    }

    static func lost(_ id: String, endedAt: Date) -> TerminalRecordStatus {
        TerminalRecordStatus(id: id, state: .lost, record: TerminalRecord(id: id, title: "zsh", createdAt: Date(timeIntervalSince1970: 0), state: .lost, endedAt: endedAt))
    }

    func tearDown() { testDefaults.tearDown() }
}
