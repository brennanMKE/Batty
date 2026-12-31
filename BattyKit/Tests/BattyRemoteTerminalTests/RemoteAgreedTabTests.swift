// RemoteAgreedTabTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// A Tab the user allowed for a terminal that another program made with this
/// Mac's key (#1234).
nonisolated struct RemoteAgreedTabTests {
    typealias Base = RemoteTerminalBridgeTests
    typealias Harness = RemoteTerminalBridgeFixtures.Harness

    static func theirs(_ id: String = "t1", creatorKey: String = Base.myKey, controller: String? = nil, labels: [String: String] = [:],
                       state: TerminalState = .running) -> TerminalInfo {
        Base.slotInfo(id, creatorKey: creatorKey, client: "belfry", controller: controller, state: state, labels: labels)
    }

    /// Controlled with this Mac's key, which `belfry` on this Mac shares.
    static var controlledWithThisKey: TerminalInfo {
        var info = theirs(controller: "Mac")
        info.controlledBy = .device(name: "Mac", keyHash: Base.myKey)
        return info
    }

    static func harness(
        _ request: RemoteTerminalRequest = .attach(terminalID: "t1", role: .controller), _ list: [TerminalInfo] = [theirs()],
        offered: Bool = true, controls: RemoteControlRegistry? = nil, isAgreed: Bool = true, toControl: Bool = false
    ) -> Harness {
        let harness = Harness(request: request, controls: controls, isAgreed: isAgreed, isAgreedToControl: toControl)
        harness.channel.reply(RemoteTerminalBridgeFixtures.serving(list, capabilities: offered ? RemoteTerminalBridgeFixtures.offered : []))
        return harness
    }

    static func offer(_ harness: Harness) -> RemoteTabControl.Action? {
        let snapshot = harness.bridge.snapshot
        return RemoteTabControl.available(connection: snapshot.connection, observedSlot: snapshot.observedSlot, control: snapshot.control,
                                          gateOpen: true, canControlOnServer: true)
    }

    /// Live as controller.
    private func controlling(_ harness: Harness) async throws -> FakeRemoteChannel.Open {
        let open = try await harness.start()
        #expect(open.role == .controller)
        #expect(open.ifUncontrolled)
        open.events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.connection == .live(.controller))
        return open
    }

    private func reopenAfterDrop(_ harness: Harness, _ open: FakeRemoteChannel.Open) async throws -> FakeRemoteChannel.Open {
        open.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        try #require(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        return try await harness.nextOpen()
    }

    // MARK: - The first attach

    @Test func theFirstAttachNeverTakesControlFromAnother() async throws {
        let harness = Self.harness(.attach(terminalID: "t1", role: .controller), [Self.theirs(controller: "MacBook Pro")])
        let open = try await harness.start()
        #expect(open.role == .observer)
        open.events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.connection == .live(.observer))
        #expect(harness.bridge.persistedRecord?.role == .observer)
        #expect(harness.channel.opens.buffered.isEmpty)
    }

    /// The server counts control by the same key as free, so
    /// `ifUncontrolled` alone would take it.
    @Test func theFirstAttachLeavesControlToAnotherProgramOfThisMac() async throws {
        let harness = Self.harness(.attach(terminalID: "t1", role: .controller), [Self.controlledWithThisKey])
        let open = try await harness.start()
        #expect(open.role == .observer)
        open.events(.frame(.replayEnd))
        #expect(harness.bridge.persistedRecord?.role == .observer)
        #expect(Self.offer(harness) == .takeControl)
    }

    /// The server still counts the dropped stream of this Tab.
    @Test(arguments: [true, false])
    func aStaleStreamOfThisTabDoesNotKeepItWatching(wasLive: Bool) async throws {
        let harness = Self.harness()
        let first = try await harness.start()
        #expect(first.role == .controller)
        if wasLive { first.events(.frame(.replayEnd)) }
        harness.channel.reply(RemoteTerminalBridgeFixtures.serving([Self.controlledWithThisKey], capabilities: RemoteTerminalBridgeFixtures.offered))
        #expect(try await reopenAfterDrop(harness, first).role == .controller)
    }

    @Test func aStaleStreamFromBeforeARelaunchDoesNotKeepItWatching() async throws {
        let harness = Self.harness(.restore(terminalID: "t1", savedRole: .controller), [Self.controlledWithThisKey])
        _ = try await controlling(harness)
    }

    /// Somebody takes control between the list and the attach.
    @Test func aFirstAttachRefusedAsControlledWatches() async throws {
        let harness = Self.harness()
        let first = try await harness.start()
        #expect(first.role == .controller)
        #expect(first.ifUncontrolled)
        first.events(.ended(.controlled, terminal: nil))
        let second = try await harness.nextOpen()
        #expect(second.role == .observer)
        second.events(.frame(.replayEnd))
        #expect(harness.bridge.persistedRecord?.role == .observer)
    }

    @Test func withoutIfUncontrolledItWatches() async throws {
        let harness = Self.harness(offered: false)
        let open = try await harness.start()
        #expect(open.role == .observer)
        open.events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.connection == .live(.observer))
    }

    @Test func heldByAnotherTabHereItWatches() async throws {
        let controls = RemoteControlRegistry()
        let tabHere = FakeControlHolder(Base.claim("t1"))
        controls.register(tabHere)
        let harness = Self.harness(controls: controls)
        let open = try await harness.start()
        #expect(open.role == .observer)
        #expect(tabHere.yieldCount == 0)
        withExtendedLifetime(tabHere) {}
    }

    /// The new Tab still waits for its first attach while the Tab that had
    /// control reconnects.
    @Test func aTabHereThatReconnectsKeepsItsControl() async throws {
        let controls = RemoteControlRegistry()
        let earlier = Self.harness(controls: controls)
        let live = try await controlling(earlier)
        #expect(earlier.bridge.controlClaim == Base.claim("t1"))
        let later = Self.harness(controls: controls)
        later.channel.setStatus(.unavailable("no helper"))
        later.bridge.start()
        later.bridge.handleResize(RemoteTerminalBridgeFixtures.grid)
        #expect(await later.state { $0 == .reconnecting(attempt: 1) } != nil)
        #expect(later.bridge.controlClaim == Base.claim("t1", restoring: true))
        #expect(try await reopenAfterDrop(earlier, live).role == .controller)
    }

    @Test func anotherKeysTerminalIsOnlyWatched() async throws {
        let harness = Self.harness(.attach(terminalID: "t1", role: .controller), [Self.theirs(creatorKey: "ffee")])
        let open = try await harness.start()
        #expect(open.role == .observer)
        open.events(.frame(.replayEnd))
        await harness.bridge.pendingControlLookup?.value
        #expect(Self.offer(harness) == nil)
    }

    /// Not a Tab from a request: the user's own click takes control at once.
    @Test func withoutTheAgreementTheFirstAttachIsAsBefore() async throws {
        let harness = Self.harness(isAgreed: false)
        let open = try await harness.start()
        #expect(open.role == .controller)
        #expect(!open.ifUncontrolled)
        #expect(harness.channel.calls.buffered.isEmpty)
    }

    // MARK: - Drops and relaunches

    @Test func controlComesBackAfterADrop() async throws {
        let harness = Self.harness()
        let second = try await reopenAfterDrop(harness, try await controlling(harness))
        #expect(second.role == .controller)
        #expect(second.ifUncontrolled)
    }

    @Test func afterSomebodyTookControlADropLeavesItWatching() async throws {
        let harness = Self.harness()
        let first = try await controlling(harness)
        harness.channel.reply(RemoteTerminalBridgeFixtures.serving([Self.theirs(controller: "MacBook Pro")], capabilities: RemoteTerminalBridgeFixtures.offered))
        let second = try await reopenAfterDrop(harness, first)
        #expect(second.role == .observer)
        #expect(harness.bridge.persistedRecord?.role == .observer)
    }

    @Test func controlComesBackAfterARelaunch() async throws {
        let before = Self.harness()
        _ = try await controlling(before)
        let record = try #require(before.bridge.persistedRecord)
        let harness = Self.harness(.restore(terminalID: record.terminalID, savedRole: record.role), isAgreed: record.agreed)
        _ = try await controlling(harness)
        #expect(harness.bridge.persistedRecord?.agreed == true)
    }

    @Test func withoutTheAgreementARelaunchStopsIt() async throws {
        let harness = Self.harness(.restore(terminalID: "t1", savedRole: .controller), isAgreed: false)
        harness.bridge.start()
        harness.bridge.handleResize(RemoteTerminalBridgeFixtures.grid)
        #expect(await harness.state { $0 == .stopped(.notOwn(.device(name: "Mac"))) } != nil)
        #expect(harness.channel.opens.buffered.isEmpty)
    }

    // MARK: - What the Tab offers

    /// Also with a Project's labels copied, which would offer Start My Own.
    @Test(arguments: [TerminalRole.controller, .observer])
    func takeControlIsOfferedInAnAgreedTab(opened: TerminalRole) async throws {
        let held = Self.theirs(controller: "MacBook Pro", labels: Base.slot.labels)
        let harness = Self.harness(.attach(terminalID: "t1", role: opened), [held])
        let first = try await harness.start()
        #expect(first.role == .observer)
        first.events(.frame(.replayEnd))
        await harness.bridge.pendingControlLookup?.value
        #expect(harness.bridge.snapshot.control?.creatorIsMine == false)
        #expect(Self.offer(harness) == .takeControl)
        harness.bridge.takeControl()
        let second = try await harness.nextOpen()
        #expect(second.role == .controller)
        #expect(!second.ifUncontrolled)
        second.events(.frame(.replayEnd))
        #expect(Self.offer(harness) == .observeOnly)
    }

    @Test func takeControlIsNotOfferedWithoutTheAgreement() async throws {
        let harness = Self.harness(.attach(terminalID: "t1", role: .observer), isAgreed: false)
        let open = try await harness.start()
        open.events(.frame(.replayEnd))
        await harness.bridge.pendingControlLookup?.value
        #expect(Self.offer(harness) == nil)
    }

    private static func creatorOnly(creatorKey: String = Base.myKey) -> TerminalInfo {
        var info = theirs(creatorKey: creatorKey)
        info.controllerPolicy = .creatorOnly
        return info
    }

    /// The user agreed to type there, or only to watch.
    @Test(arguments: [true, false])
    func onATerminalOnlyItsCreatorControlsTheAgreementDecides(toControl: Bool) async throws {
        let harness = Self.harness(.attach(terminalID: "t1", role: .observer), [Self.creatorOnly()], toControl: toControl)
        let open = try await harness.start()
        open.events(.frame(.replayEnd))
        await harness.bridge.pendingControlLookup?.value
        #expect(harness.bridge.snapshot.control?.creatorOnlyByOther == true)
        #expect(Self.offer(harness) == (toControl ? .takeControl : nil))
    }

    @Test func afterObserveOnlyControlOfACreatorOnlyTerminalCanBeTakenBack() async throws {
        let harness = Self.harness(.attach(terminalID: "t1", role: .controller), [Self.creatorOnly()], toControl: true)
        _ = try await controlling(harness)
        harness.bridge.observeOnly()
        let watching = try await harness.nextOpen()
        #expect(watching.role == .observer)
        watching.events(.frame(.replayEnd))
        await harness.bridge.pendingControlLookup?.value
        #expect(Self.offer(harness) == .takeControl)
        harness.bridge.takeControl()
        #expect(try await harness.nextOpen().role == .controller)
    }

    /// Without the agreement, or for another key's terminal, the policy stands.
    @Test func anAgreementToControlReachesNothingElse() {
        func offer(_ info: TerminalInfo, agreed: Bool) -> RemoteTabControl.Action? {
            let control = RemoteControlInfo.of(info, myKeyHash: Base.myKey, myClient: "batty", agreed: agreed, toControl: true)
            return RemoteTabControl.available(connection: .live(.observer), observedSlot: nil, control: control, gateOpen: true, canControlOnServer: true)
        }
        #expect(offer(Self.creatorOnly(), agreed: true) == .takeControl)
        #expect(offer(Self.creatorOnly(), agreed: false) == nil)
        #expect(offer(Self.creatorOnly(creatorKey: "ffee"), agreed: true) == nil)
    }

    // MARK: - One Tab, one terminal

    @Test(arguments: [true, false])
    func anotherTerminalIDClearsTheAgreement(created: Bool) async throws {
        let theirs = Self.theirs(creatorKey: "ffee", labels: Base.slot.labels)
        let harness = Self.harness(.restore(terminalID: "t1", savedRole: .observer), [theirs])
        let first = try await harness.start()
        first.events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.observedSlot != nil)
        #expect(harness.bridge.persistedRecord?.agreed == true)
        harness.channel.reply { call in
            switch call {
            case .create: created ? .success(.created(Self.theirs("t2"), usage: nil)) : .failure(.belfry(.http(status: 403, message: "no")))
            case .terminals: .success(.terminals([theirs, Self.theirs("t2")]))
            default: .success(.done)
            }
        }
        harness.bridge.startOwn(Base.slot, onCreated: { _ in })
        let second = try await harness.nextOpen()
        #expect(second.terminalID == (created ? "t2" : "t1"))
        #expect(harness.bridge.persistedRecord?.agreed == false)
        guard created else { return }
        second.events(.frame(.replayEnd))
        #expect(try await reopenAfterDrop(harness, second).role == .observer)
    }

    /// The program that made it can still read its record.
    @Test func closingAnEndedTabLeavesTheRecordToItsProgram() async throws {
        let harness = Self.harness()
        let open = try await controlling(harness)
        open.events(.frame(.exited(code: 0, runtimeMilliseconds: 9)))
        harness.bridge.close()
        #expect(harness.bridge.closeForget == nil)
    }

    @Test func closingAnEndedTabForgetsThisAppsOwn() async throws {
        let harness = Self.harness(.attach(terminalID: "t1", role: .controller), [RemoteTerminalBridgeFixtures.info()])
        let open = try await controlling(harness)
        open.events(.frame(.exited(code: 0, runtimeMilliseconds: 9)))
        harness.bridge.close()
        let forget = try #require(harness.bridge.closeForget)
        await forget.value
    }

    // MARK: - Opened from the Remote Terminals list (#1235)

    /// A terminal that asks, made by a program in one of this Mac's terminals,
    /// observed with a click on its row.
    @MainActor
    private final class FromTheList {
        let fixture: RemoteCreateFixture
        let channel = FakeRemoteChannel()
        let clock = TestClock()
        let bridge: RemoteTerminalBridge
        let open: FakeRemoteChannel.Open

        /// `meanwhile`: what changed on the server since the list was read.
        /// `isOffered` false: the row doesn't offer `action`, and it is performed all the same.
        init(_ action: RemoteTerminalListModel.Action = .observe, isOffered: Bool = true, meanwhile: (inout TerminalInfo) -> Void = { _ in },
             _ change: (inout TerminalInfo) -> Void = { _ in }) async throws {
            fixture = RemoteCreateFixture()
            var info = RemoteAgreedTabTests.theirs(labels: Base.slot.labels)
            info.parent = "t0"
            info.attention = TerminalAttention(level: .question)
            change(&info)
            let (store, channel, clock) = (fixture.store, channel, clock)
            var now = info
            meanwhile(&now)
            channel.reply(RemoteTerminalBridgeFixtures.serving([now], capabilities: RemoteTerminalBridgeFixtures.offered))
            store.remoteTabSpecFactory = { RemoteTabSpec(server: $0, request: $1, channel: channel, clock: clock) }
            let calls = FakeTargetedGatewayCalls()
            store.remoteCalls = calls
            store.remoteTerminalRegistry = store.makeRemoteTerminalRegistry(clock: TestClock(), wakeCenter: nil)
            calls.answer("device", pin: "aa11", with: .success(.device(DeviceInfo(deviceName: "Mac", keyHash: Base.myKey, permissions: ["controlOwn"]))))
            calls.answer("terminals", pin: "aa11", with: .success(.terminals([info])))
            let model = RemoteTerminalListModel.live(store: store, window: fixture.window)
            await model.registry.refresh(pins: ["aa11"])
            #expect(model.registry.summary().tint == .accent)
            let row = try #require(model.content().rows.first)
            #expect(row.needsYou)
            #expect(row.actions.first == .observe)
            #expect(row.actions.contains(action) == isOffered)
            #expect(await model.perform(action, row: row, server: row.server))
            model.registry.stop()
            bridge = try #require(store.remoteTabs().first?.remoteBridge)
            bridge.start()
            bridge.handleResize(RemoteTerminalBridgeFixtures.grid)
            open = try #require(await channel.opens.next())
            await bridge.pendingAttach?.value
            open.events(.frame(.replayEnd))
            await bridge.pendingControlLookup?.value
        }

        var offer: RemoteTabControl.Action? {
            let snapshot = bridge.snapshot
            return RemoteTabControl.available(connection: snapshot.connection, observedSlot: snapshot.observedSlot, control: snapshot.control,
                                              gateOpen: true, canControlOnServer: true)
        }

        func nextOpen() async throws -> FakeRemoteChannel.Open {
            let open = try #require(await channel.opens.next())
            await bridge.pendingAttach?.value
            return open
        }
    }

    @MainActor @Test func aTabOpenedFromTheListWatchesAndOffersTakeControl() async throws {
        let tab = try await FromTheList()
        defer { tab.fixture.tearDown() }
        #expect(tab.open.role == .observer)
        #expect(tab.bridge.snapshot.connection == .live(.observer))
        #expect(tab.offer == .takeControl)
        #expect(tab.bridge.persistedRecord?.agreed == true)
        #expect(tab.bridge.persistedRecord?.agreedToControl == false)
        tab.bridge.close()
    }

    @MainActor @Test func itComesBackWatchingAfterARelaunch() async throws {
        let tab = try await FromTheList()
        defer { tab.fixture.tearDown() }
        let record = try #require(tab.bridge.persistedRecord)
        tab.bridge.close()
        let harness = Self.harness(.restore(terminalID: record.terminalID, savedRole: record.role), isAgreed: record.agreed, toControl: record.agreedToControl)
        let open = try await harness.start()
        #expect(open.role == .observer)
        open.events(.frame(.replayEnd))
        await harness.bridge.pendingControlLookup?.value
        #expect(harness.bridge.snapshot.connection == .live(.observer))
        #expect(Self.offer(harness) == .takeControl)
    }

    @MainActor @Test func afterTakeControlItGetsControlBackAfterADrop() async throws {
        let tab = try await FromTheList()
        defer { tab.fixture.tearDown() }
        tab.bridge.takeControl()
        let controlling = try await tab.nextOpen()
        #expect(controlling.role == .controller)
        controlling.events(.frame(.replayEnd))
        controlling.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        try #require(await tab.clock.waitForSleepers(1))
        #expect(await tab.clock.advance(by: .seconds(1)) == 1)
        let again = try await tab.nextOpen()
        #expect(again.role == .controller)
        #expect(again.ifUncontrolled)
        tab.bridge.close()
    }

    /// That needs the question of `batty terminal show`, which says "Type in it".
    @MainActor @Test func creatorOnlyOffersNoTakeControl() async throws {
        let tab = try await FromTheList { $0.controllerPolicy = .creatorOnly }
        defer { tab.fixture.tearDown() }
        #expect(tab.bridge.snapshot.connection == .live(.observer))
        #expect(tab.offer == nil)
        tab.bridge.close()
    }

    @MainActor @Test func openingItRecordsNoBell() async throws {
        let tab = try await FromTheList()
        defer { tab.fixture.tearDown() }
        #expect(tab.fixture.store.bellFeed.entries.isEmpty)
        #expect(tab.fixture.store.bellDecisionHistory.records.isEmpty)
        tab.bridge.close()
    }

    // MARK: - Control from the row of a named agent (#1311)

    private static func named(_ info: inout TerminalInfo) {
        info.purpose = .agent
        info.labels[RemoteNamedAgent.label] = "AWS"
    }

    @MainActor @Test func controlFromTheListTakesAFreeAgent() async throws {
        let tab = try await FromTheList(.control, Self.named)
        defer { tab.fixture.tearDown() }
        #expect(tab.open.role == .controller)
        #expect(tab.open.ifUncontrolled, "also when somebody takes it at that moment")
        #expect(tab.bridge.snapshot.connection == .live(.controller))
        #expect(tab.bridge.persistedRecord?.agreedToControl == false)
        #expect(tab.offer == .observeOnly)
        tab.bridge.close()
    }

    /// The list can be a minute old.
    @MainActor @Test(arguments: [TerminalCreator.device(name: "MacBook", keyHash: "ffee"), .device(name: "Mac", keyHash: Base.myKey)])
    func takenMeanwhileItWatches(by holder: TerminalCreator) async throws {
        let tab = try await FromTheList(.control, meanwhile: { $0.controller = "MacBook"; $0.controlledBy = holder }, Self.named)
        defer { tab.fixture.tearDown() }
        #expect(tab.open.role == .observer)
        #expect(tab.bridge.persistedRecord?.role == .observer)
        #expect(tab.offer == .takeControl)
        tab.bridge.close()
    }

    @MainActor @Test func itComesBackWithControlAfterARelaunch() async throws {
        let tab = try await FromTheList(.control, Self.named)
        defer { tab.fixture.tearDown() }
        let record = try #require(tab.bridge.persistedRecord)
        #expect(record.role == .controller)
        tab.bridge.close()
        func relaunched(_ info: TerminalInfo) async throws -> TerminalRole {
            let harness = Self.harness(.restore(terminalID: record.terminalID, savedRole: record.role), [info], isAgreed: record.agreed, toControl: record.agreedToControl)
            let open = try await harness.start()
            #expect(open.role == .observer || open.ifUncontrolled)
            return open.role
        }
        #expect(try await relaunched(Self.theirs()) == .controller)
        #expect(try await relaunched(Self.theirs(controller: "MacBook")) == .observer)
    }

    @MainActor @Test func controlFromTheListIsNoAgreementForCreatorOnly() async throws {
        let tab = try await FromTheList(.control, isOffered: false) {
            Self.named(&$0)
            $0.controllerPolicy = .creatorOnly
        }
        defer { tab.fixture.tearDown() }
        #expect(tab.open.role == .observer)
        #expect(tab.offer == nil)
        tab.bridge.close()
    }
}
