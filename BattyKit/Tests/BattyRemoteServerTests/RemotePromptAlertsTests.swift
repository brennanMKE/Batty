// RemotePromptAlertsTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Observation
import Testing

@MainActor
struct RemotePromptAlertsTests {
    private static let gordon = RemoteServerRef(pin: "aa11", name: "gordon")
    private static let joe = RemoteServerRef(pin: "bb22", name: "joe")
    private static let time = Date(timeIntervalSince1970: 1_800_000_000)

    @MainActor
    private final class Fixture {
        let data = FakeRemoteData()
        let clock = TestClock()
        var isEnabled = true
        var servers = [gordon, joe]
        var pins = ["aa11"]
        var capabilities: [String: [String]] = ["aa11": ["terminals/1", "prompts/1"], "bb22": ["prompts/1"]]
        private(set) var changes: [(pin: String, change: PromptLedger.Change)] = []
        private(set) var left: [String] = []
        private(set) lazy var alerts = RemotePromptAlerts(
            data: data, clock: clock, isEnabled: { [unowned self] in isEnabled }, servers: { [unowned self] in servers },
            pins: { [unowned self] in pins }, capabilities: { [unowned self] in capabilities[$0] })

        init() {
            alerts.onPrompts = { [unowned self] change, server, _ in changes.append((server.pin, change)) }
            alerts.onLeft = { [unowned self] pin in
                left.append(pin)
                return []
            }
        }

        /// The newest subscription to this server.
        func subscription(_ pin: String = "aa11") -> FakeRemoteSubscription? {
            Array(zip(data.subscribes, data.subscriptions)).last { $0.0.server.pin == pin }?.1
        }

        func send(_ ids: [String], pin: String = "aa11", watcher: PromptWatcherState = .running) throws {
            let prompts = ids.map { PermissionPrompt(id: $0, kind: .privacy, firstSeenAt: time, origin: .notKnown) }
            let json = try BelfryJSON.encoder().encode(PromptsSnapshot(prompts: prompts, asOf: time, watcher: watcher))
            subscription(pin)?.send(.snapshot(seq: 1, json: json))
        }

        func known(_ pin: String = "aa11", _ id: String) -> Bool { alerts.prompt(pin: pin, id: id) != nil }
    }

    private func error(_ kind: RemoteErrorKind = .serverBusy) -> RemoteTerminalError { RemoteTerminalError(.dataSubscriptionNotLive, operation: .data, serverName: "gordon") }

    @Test func subscribesOnlyWithSettingCapabilityAndATab() {
        let f = Fixture()
        f.isEnabled = false
        f.alerts.update()
        f.isEnabled = true
        f.pins = []
        f.alerts.update()
        #expect(f.data.subscribes.isEmpty)
        f.pins = ["aa11"]
        f.alerts.update()
        f.alerts.update()
        #expect(f.data.subscribes == [.init(server: Self.gordon, open: DataOpen(service: "prompts", version: 1, topic: "prompts"), paused: false)])
        f.pins = ["bb22"]
        f.alerts.update()
        #expect(f.data.subscriptions.map(\.cancelCount) == [1, 0] && f.data.subscribes.map(\.server.pin) == ["aa11", "bb22"])
        f.isEnabled = false
        f.alerts.update()
        #expect(f.data.subscriptions.map(\.cancelCount) == [1, 1] && f.left == ["aa11", "bb22"])
    }

    @Test func aServerWithoutPromptsIsNotAsked() {
        let f = Fixture()
        f.capabilities["aa11"] = ["terminals/1", "prompts/2"]
        f.alerts.update()
        f.capabilities["aa11"] = nil
        f.alerts.update()
        #expect(f.data.subscribes.isEmpty)
    }

    @Test func aFollowedServerStaysWhileItsCapabilitiesAreNotKnown() throws {
        let f = Fixture()
        f.alerts.update()
        try f.send(["p-1"])
        f.capabilities["aa11"] = nil
        f.alerts.update()
        #expect(f.subscription()?.cancelCount == 0 && f.left.isEmpty)
        f.capabilities["aa11"] = ["terminals/1"]
        f.alerts.update()
        #expect(f.subscription()?.cancelCount == 1 && f.left == ["aa11"])
    }

    @Test func anInterruptionChangesNothing() throws {
        let f = Fixture()
        f.alerts.update()
        try f.send(["p-1"])
        #expect(f.changes.count == 1, "precondition")
        let error = error()
        for event in [RemoteDataEvent.interrupted(error, attempt: 1, retrying: true), .notPermitted(error), .needsUser(error),
                      .opened(DataOpened(service: "prompts", version: 1))] {
            f.subscription()?.send(event)
            f.alerts.update()
        }
        // The server or its watcher started again: nothing to tell yet, and then the same prompt.
        try f.send([], watcher: .failed)
        try f.send(["p-1"])
        #expect(f.changes.count == 1 && f.left.isEmpty && f.data.subscribes.count == 1 && f.known("aa11", "p-1"))
    }

    @Test func anEndedSubscriptionIsTriedAgainLater() async throws {
        let f = Fixture()
        f.alerts.update()
        try f.send(["p-1"])
        f.subscription()?.send(.ended(error()))
        await f.clock.advance(by: .seconds(599))
        f.alerts.update()
        #expect(f.data.subscribes.count == 1 && f.left.isEmpty, "its entries stay meanwhile")
        await f.clock.advance(by: .seconds(1))
        f.alerts.update()
        #expect(f.data.subscribes.count == 2)
        try f.send(["p-1"])
        #expect(f.changes.count == 1, "nothing new")
    }

    @Test func anUnreadableSnapshotChangesNothing() throws {
        let f = Fixture()
        f.alerts.update()
        try f.send(["p-1"])
        f.subscription()?.send(.snapshot(seq: 2, json: Data(#"{"prompts":"none"}"#.utf8)))
        let huge = #"{"prompts":[],"asOf":"2027-01-15T08:00:00Z","watcher":"running","x":""# + String(repeating: "x", count: RemotePromptAlerts.maxSnapshotBytes) + "\"}"
        f.subscription()?.send(.snapshot(seq: 3, json: Data(huge.utf8)))
        #expect(f.changes.count == 1 && f.known("aa11", "p-1") && f.left.isEmpty && f.subscription()?.cancelCount == 0)
    }

    @Test func twoServersWithTheSameIDsStayApart() throws {
        let f = Fixture()
        f.pins = ["aa11", "bb22"]
        f.alerts.update()
        try f.send(["p-1"])
        try f.send(["p-1"], pin: "bb22")
        #expect(f.changes.map(\.pin) == ["aa11", "bb22"] && f.changes.allSatisfy { $0.change.new.map(\.id) == ["p-1"] })
        try f.send([])
        #expect(!f.known("aa11", "p-1") && f.known("bb22", "p-1"))
    }

    /// Also for a snapshot that was on its way when the setting went off.
    @Test func switchedOffNothingIsKept() throws {
        let f = Fixture()
        f.alerts.update()
        try f.send(["p-1"])
        f.isEnabled = false
        try f.send(["p-1", "p-2"])
        #expect(f.changes.count == 1 && f.left == ["aa11"] && f.subscription()?.cancelCount == 1)
        #expect(!f.known("aa11", "p-1") && f.alerts.watchers.isEmpty)
    }

    @Test func anUnpairedServerIsForgotten() throws {
        let f = Fixture()
        f.alerts.update()
        try f.send(["p-1"])
        f.servers = [Self.joe]
        f.alerts.update()
        #expect(f.left == ["aa11"] && !f.known("aa11", "p-1"))
    }

    @Test func theWatcherIsWrittenOnlyWhenItDiffers() throws {
        let f = Fixture()
        f.alerts.update()
        try f.send([], watcher: .off)
        #expect(f.alerts.watchers == ["aa11": .off])
        var writes = 0
        withObservationTracking { _ = f.alerts.watchers } onChange: { MainActor.assumeIsolated { writes += 1 } }
        try f.send([], watcher: .off)
        f.alerts.update()
        #expect(writes == 0)
        try f.send([], watcher: .running)
        #expect(writes == 1 && f.alerts.watchers == ["aa11": .running])
    }
}
