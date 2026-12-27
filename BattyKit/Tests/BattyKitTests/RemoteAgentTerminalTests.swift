// RemoteAgentTerminalTests.swift

@testable import BattyKit
import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// Agent terminals (#0854): the labels `remote open --name` writes, and
/// what the Tab, menus, list and End do with them.
nonisolated enum AgentTerminalFixture {
    static let labels = RemoteAgentLabels(name: "ios-build", reason: "Run the iOS build while I keep editing", agent: "claude")

    static func info(_ id: String = "t1", creatorOnly: Bool = false, controller: String? = nil, observers: Int = 0,
                     labels: [String: String] = ["batty.name": "ios-build", "batty.reason": "Run the iOS build while I keep editing", "batty.agent": "claude"]) -> TerminalInfo {
        // Created by this Mac: the fake channel's hello names its key `abc`.
        TerminalInfo(id: id, title: "zsh", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24, controller: controller,
                     observerCount: observers, creator: .device(name: "Batty", keyHash: "abc"), labels: labels,
                     controllerPolicy: creatorOnly ? .creatorOnly : .any)
    }

    static func control(_ agent: RemoteAgentLabels? = labels, controllerName: String? = nil, heldByThisMac: Bool = false) -> RemoteControlInfo {
        RemoteControlInfo(controllerName: controllerName, heldByThisMac: heldByThisMac, creatorIsMine: true, creatorOnlyByOther: false, agent: agent)
    }
}

nonisolated struct RemoteAgentLabelsTests {
    @Test func ofNeedsAgentAndName() {
        #expect(RemoteAgentLabels.of(AgentTerminalFixture.info()) != nil)
        #expect(RemoteAgentLabels.of(AgentTerminalFixture.info(labels: ["batty.name": "x"])) == nil)
        #expect(RemoteAgentLabels.of(AgentTerminalFixture.info(labels: ["batty.agent": "claude"])) == nil)
        #expect(RemoteAgentLabels.of(AgentTerminalFixture.info(labels: [:])) == nil)
    }

    @Test func ofReadsReasonAndCreatorOnly() throws {
        let plain = try #require(RemoteAgentLabels.of(AgentTerminalFixture.info()))
        #expect(plain == AgentTerminalFixture.labels)
        let guarded = try #require(RemoteAgentLabels.of(AgentTerminalFixture.info(creatorOnly: true)))
        #expect(guarded.creatorOnly)
        let noReason = try #require(RemoteAgentLabels.of(AgentTerminalFixture.info(labels: ["batty.name": "a", "batty.agent": "b", "batty.reason": ""])))
        #expect(noReason.reason == nil)
    }

    @Test func emptyNameIsNotAnAgentTerminal() {
        #expect(RemoteAgentLabels.of(AgentTerminalFixture.info(labels: ["batty.name": "  ", "batty.agent": "claude"])) == nil)
    }

    /// Any program on the server can give the label.
    @Test func anAgentsNameIsMadeSafe() {
        for (given, shown) in [("cla\u{202E}u\nde", "clau de"), ("\u{7}", "agent")] {
            #expect(RemoteAgentLabels.of(AgentTerminalFixture.info(labels: ["batty.name": "a", "batty.agent": given]))?.agent == shown)
        }
    }

    @Test func createLabelsOmitsEmptyReason() {
        #expect(RemoteAgentLabels.createLabels(name: "n", reason: nil, agent: "a") == ["batty.name": "n", "batty.agent": "a"])
        #expect(RemoteAgentLabels.createLabels(name: "n", reason: "", agent: "a") == ["batty.name": "n", "batty.agent": "a"])
        #expect(RemoteAgentLabels.createLabels(name: "n", reason: "r", agent: "a") == ["batty.name": "n", "batty.agent": "a", "batty.reason": "r"])
    }

    @Test func reasonIsFirstLineCutTo256BytesOnACharacterBoundary() throws {
        #expect(RemoteAgentLabels.normalizedReason("first\nsecond") == "first")
        // 255 ASCII bytes, then a 4-byte emoji that would cross 256.
        let long = String(repeating: "a", count: 255) + "\u{1F600}" + "b"
        let cut = try #require(RemoteAgentLabels.normalizedReason(long))
        #expect(cut == String(repeating: "a", count: 255))
        #expect(cut.utf8.count <= 256)
        #expect(RemoteAgentLabels.normalizedReason("\n\nlater") == "later")
        #expect(RemoteAgentLabels.normalizedReason("   ") == nil)
    }

    @MainActor @Test func controlCharactersAreStrippedFromNameAndReason() throws {
        let request = RemoteOpenRequest(server: "gordon", agentTerminal: [
            "name": "ios\u{1B}[31m-\u{202E}build\u{7F}\u{85}",
            "reason": "Run\tthe \u{2066}build\u{2069}\u{1B} now",
        ])
        let labels = try #require(try AppStateStore.remoteOpenAgentLabels(request).get())
        #expect(labels.name == "ios[31m-build")
        #expect(labels.reason == "Run the build now")
        let read = try #require(RemoteAgentLabels.of(
            labels: [RemoteAgentLabels.agentKey: "claude", RemoteAgentLabels.nameKey: "a\u{202E}b", RemoteAgentLabels.reasonKey: "\u{1B}"],
            controllerPolicy: .any))
        #expect(read.name == "ab")
        #expect(read.reason == nil)
    }

    @MainActor @Test func whitespaceOnlyNameReasonOrAgentIsRefused() {
        let cases: [([String: String], String)] = [
            (["name": "   "], "--name must have visible characters"),
            (["name": " \t "], "--name must have visible characters"),
            (["name": "ios-build", "reason": "  "], "--reason must have visible characters"),
            (["name": "ios-build", "agent": " "], "--agent must have visible characters"),
            (["reason": "  "], "--reason must have visible characters"),
            (["agent": "  "], "--agent must have visible characters"),
        ]
        for (options, message) in cases {
            let result = AppStateStore.remoteOpenAgentLabels(RemoteOpenRequest(server: "gordon", agentTerminal: options))
            guard case .failure(let error) = result else {
                Issue.record("expected \(options) to be refused")
                continue
            }
            #expect(error.kind == "invalid-request")
            #expect(error.message == message)
        }
    }

    @MainActor @Test func emptyNameIsTreatedAsAbsent() throws {
        let empty = RemoteOpenRequest(server: "gordon", agentTerminal: ["name": "", "reason": "", "agent": "", "creatorOnly": ""])
        #expect(try AppStateStore.remoteOpenAgentLabels(empty).get() == nil)
        let reasonOnly = RemoteOpenRequest(server: "gordon", agentTerminal: ["name": "", "reason": "why"])
        guard case .failure(let error) = AppStateStore.remoteOpenAgentLabels(reasonOnly) else {
            Issue.record("expected --reason without --name to be refused")
            return
        }
        #expect(error.message == "--reason, --agent and --creator-only need --name")
    }

    @MainActor @Test func nameWithinCharactersButOverBytesIsRefused() {
        let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}"
        let name = String(repeating: family, count: 64)
        #expect(name.count == 64)
        let request = RemoteOpenRequest(server: "gordon", agentTerminal: ["name": name])
        guard case .failure(let refusal) = AppStateStore.remoteOpenAgentLabels(request) else {
            Issue.record("accepted a name over 256 bytes")
            return
        }
        #expect(refusal.kind == "invalid-request")
    }

    @Test func agentNameIsNormalizedOrDefaultsToAgent() {
        #expect(RemoteAgentLabels.normalizedAgent("Claude Code!") == "claudecode")
        #expect(RemoteAgentLabels.normalizedAgent("codex-1.2_x") == "codex-1.2_x")
        #expect(RemoteAgentLabels.normalizedAgent(String(repeating: "z", count: 40)) == String(repeating: "z", count: 32))
        #expect(RemoteAgentLabels.normalizedAgent("!!!") == "agent")
        #expect(RemoteAgentLabels.normalizedAgent(nil) == "agent")
    }
}

extension RemoteTabControlTests {
    @Test func agentTerminalTitlesAreTakeOverAndHandBack() {
        #expect(RemoteTabControl.Action.takeControl.title(agent: AgentTerminalFixture.labels) == "Take Over")
        #expect(RemoteTabControl.Action.observeOnly.title(agent: AgentTerminalFixture.labels) == "Hand Back")
    }

    @Test func creatorOnlyAgentTerminalTitleHasEllipsis() {
        var guarded = AgentTerminalFixture.labels
        guarded.creatorOnly = true
        #expect(RemoteTabControl.Action.takeControl.title(agent: guarded) == "Take Over\u{2026}")
        #expect(RemoteTabControl.Action.observeOnly.title(agent: guarded) == "Hand Back")
    }

    @Test func plainTerminalKeepsTakeControlTitles() {
        #expect(RemoteTabControl.Action.takeControl.title(agent: nil) == "Take Control")
        #expect(RemoteTabControl.Action.observeOnly.title(agent: nil) == "Observe Only")
        #expect(RemoteTabOffers(control: .takeControl).controlTitle == "Take Control")
    }

    @Test func offersCarryTheControlTitle() {
        let observing = RemoteTabControl.offers(connection: .live(.observer), terminalID: "t1", observedSlot: nil, control: AgentTerminalFixture.control(),
                                                serverName: "gordon", gateOpen: true, canControlOnServer: true)
        #expect(observing.control == .takeControl)
        #expect(observing.controlTitle == "Take Over")
        let controlling = RemoteTabControl.offers(connection: .live(.controller), terminalID: "t1", observedSlot: nil, control: AgentTerminalFixture.control(),
                                                  serverName: "gordon", gateOpen: true, canControlOnServer: true)
        #expect(controlling.controlTitle == "Hand Back")
        let plain = RemoteTabControl.offers(connection: .live(.observer), terminalID: "t1", observedSlot: nil, control: nil,
                                            serverName: "gordon", gateOpen: true, canControlOnServer: true)
        #expect(plain.controlTitle == "Take Control")
        let none = RemoteTabControl.offers(connection: .connecting, terminalID: "t1", observedSlot: nil, control: AgentTerminalFixture.control(),
                                           serverName: "gordon", gateOpen: true, canControlOnServer: true)
        #expect(none.controlTitle == nil)
    }

    @Test func controlInfoOfCarriesAgentLabels() {
        #expect(RemoteControlInfo.of(AgentTerminalFixture.info(), myKeyHash: nil, myClient: "batty").agent == AgentTerminalFixture.labels)
        #expect(RemoteControlInfo.of(AgentTerminalFixture.info(labels: [:]), myKeyHash: nil, myClient: "batty").agent == nil)
    }
}

nonisolated struct RemoteAgentStatusTextTests {
    @Test func agentObserverStatusLineNamesTheAgent() {
        #expect(RemoteTabStatusText.statusLine(.live(.observer), server: "gordon", control: AgentTerminalFixture.control()) == "Observing · claude in control")
        #expect(RemoteTabStatusText.statusSubtitle(control: AgentTerminalFixture.control()) == "Run the iOS build while I keep editing")
        // Another controller, or another Tab here, keeps today's sentences.
        #expect(RemoteTabStatusText.statusLine(.live(.observer), server: "gordon", control: AgentTerminalFixture.control(controllerName: "MacBook Pro"))
            == "Observing · MacBook Pro in control")
        #expect(RemoteTabStatusText.statusLine(.live(.observer), server: "gordon", control: AgentTerminalFixture.control(heldByThisMac: true))
            == "Observing · another Tab here in control")
    }

    @Test func agentControllerStatusLineSaysYouTookOver() {
        #expect(RemoteTabStatusText.statusLine(.live(.controller), server: "gordon", control: AgentTerminalFixture.control()) == "You took over from claude")
        #expect(RemoteTabStatusText.statusLine(.live(.controller), server: "gordon", control: nil) == "On gordon · you control")
    }

    @Test func creatorOnlyStatusLineSaysNotToInterrupt() {
        var guarded = AgentTerminalFixture.labels
        guarded.creatorOnly = true
        #expect(RemoteTabStatusText.statusLine(.live(.observer), server: "gordon", control: AgentTerminalFixture.control(guarded))
            == "Observing · claude asked not to be interrupted")
    }

    @Test func agentChipHelpIncludesReason() {
        #expect(RemoteTabStatusText.chipHelp(title: "ios-build", connection: .live(.observer), server: "gordon", control: AgentTerminalFixture.control())
            == "ios-build, on gordon, observing, claude in control. Reason: Run the iOS build while I keep editing")
        #expect(RemoteTabStatusText.chipHelp(title: "ios-build", connection: .live(.controller), server: "gordon", control: AgentTerminalFixture.control())
            == "ios-build, on gordon, you took over from claude. Reason: Run the iOS build while I keep editing")
        var noReason = AgentTerminalFixture.labels
        noReason.reason = nil
        #expect(RemoteTabStatusText.chipHelp(title: "ios-build", connection: .live(.observer), server: "gordon", control: AgentTerminalFixture.control(noReason))
            == "ios-build, on gordon, observing, claude in control")
    }

    @MainActor
    @Test func agentControllerChipGlyphIsPersonFill() {
        let model = RemoteTabModel(server: RemoteServerRef(pin: "aa", name: "gordon"), clock: TestClock())
        model.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .live(.observer), control: AgentTerminalFixture.control()))
        #expect(model.chipIndicator(title: "ios-build").systemImage == "eye")
        model.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .live(.controller), control: AgentTerminalFixture.control()))
        #expect(model.chipIndicator(title: "ios-build").systemImage == "person.fill")
        model.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .live(.controller), control: nil))
        #expect(model.chipIndicator(title: "zsh").systemImage == "network")
    }
}

@MainActor
struct RemoteAgentTabTitleTests {
    private func agentTab() -> TabRuntime {
        var spec = RemoteTabSpec(server: RemoteServerRef(pin: "aa", name: "gordon"), request: .attach(terminalID: "t1", role: .observer))
        spec.channel = FakeRemoteChannel()
        spec.clock = TestClock()
        let tab = TabRuntime(hostBridgeFactory: .disabled, remote: spec)
        tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .live(.observer), control: AgentTerminalFixture.control()))
        return tab
    }

    @Test func remoteAgentNameIsTheChipTitle() {
        #expect(TabTitleFormatter.chipTitle(for: agentTab()) == "ios-build")
    }

    @Test func renameWinsOverAgentName() {
        let tab = agentTab()
        tab.titleOverride = "mine"
        #expect(TabTitleFormatter.chipTitle(for: tab) == "mine")
    }

    @Test func resetTitleReturnsToAgentName() {
        let tab = agentTab()
        tab.titleOverride = "mine"
        tab.titleOverride = nil
        #expect(TabTitleFormatter.chipTitle(for: tab) == "ios-build")
    }

    @Test func agentTabResultCarriesTheReasonAsSubtitle() {
        let window = WindowRuntime(bellFeed: BellFeedStore(), nameCache: SessionNameCache())
        let tab = agentTab()
        window.sessions[0].focusedPaneAnyKind.tabs.append(tab)
        let results = OpenQuicklyFilter.allResults(for: window)
        let result = results.first { $0.tabID == tab.id }
        #expect(result?.tabTitle == "ios-build")
        #expect(result?.subtitle == "Run the iOS build while I keep editing")
        #expect(results.filter { $0.tabID != tab.id }.allSatisfy { $0.subtitle == nil })
    }
}

extension RemoteTerminalsMenuTests {
    @Test func paletteTitlesFollowTheAgentTerminal() throws {
        let observing = RemoteTabControl.offers(connection: .live(.observer), terminalID: "t1", observedSlot: nil, control: AgentTerminalFixture.control(),
                                                serverName: "gordon", gateOpen: true, canControlOnServer: true)
        let entry = try #require(RemoteTerminalsMenu.tabEntries(observing).first)
        #expect(entry.1 == "remote.takeControl")
        #expect(entry.2 == "Take Over")
        let controlling = RemoteTabControl.offers(connection: .live(.controller), terminalID: "t1", observedSlot: nil, control: AgentTerminalFixture.control(),
                                                  serverName: "gordon", gateOpen: true, canControlOnServer: true)
        let handBack = try #require(RemoteTerminalsMenu.tabEntries(controlling).first)
        #expect(handBack.1 == "remote.observeOnly")
        #expect(handBack.2 == "Hand Back")
    }
}

extension RemoteTerminalListModelTests {
    private static let agentLabels = ["batty.name": "ios-build", "batty.reason": "Run the build", "batty.agent": "claude"]

    private func ownAccess() -> RemoteServerAccess {
        RemoteServerAccess(server: nil, device: DeviceInfo(deviceName: "Batty", keyHash: Self.me, permissions: ["controlOwn"]))
    }

    @Test func agentRowShowsReasonAndAgentInControl() {
        let row = RemoteTerminalListModel.row(Self.terminal("t", labels: Self.agentLabels), server: Self.gordon, access: ownAccess(), open: [], now: Self.now)
        #expect(row.name == "ios-build")
        #expect(row.detail == "Run the build")
        #expect(row.status.hasPrefix("claude in control · started "))
        #expect(row.agent?.agent == "claude")
    }

    @Test func agentRowPrimaryIsObserveThenTakeOver() {
        let row = RemoteTerminalListModel.row(Self.terminal("t", labels: Self.agentLabels), server: Self.gordon, access: ownAccess(), open: [], now: Self.now)
        #expect(row.actions == [.observe, .control, .openInSplit, .endRemoteTerminal])
        #expect(row.title(for: .control) == "Take Over")
    }

    @Test func creatorOnlyAgentRowOffersNoTakeOver() {
        var terminal = Self.terminal("t", labels: Self.agentLabels)
        terminal.controllerPolicy = .creatorOnly
        let row = RemoteTerminalListModel.row(terminal, server: Self.gordon, access: ownAccess(), open: [], now: Self.now)
        #expect(!row.actions.contains(.control))
        #expect(row.actions.first == .observe)
        #expect(row.status.hasPrefix("claude asked not to be interrupted · started "))
    }

    @Test func agentRowOpenAsControllerSaysYouTookOver() {
        let open = OpenRemoteTab(pin: Self.gordon.pin, terminalID: "t", tabID: UUID(), isController: true)
        let row = RemoteTerminalListModel.row(Self.terminal("t", labels: Self.agentLabels), server: Self.gordon, access: ownAccess(), open: [open],
                                              tabOffers: RemoteTabOffers(control: .observeOnly), now: Self.now)
        #expect(row.status == "You took over from claude")
        #expect(row.title(for: .observeOnly) == "Hand Back")
    }
}

/// Opens a live observer Tab on an agent terminal and lets it learn the labels.
@MainActor
enum AgentTerminalTabs {
    static func openObserving(_ f: RemoteCreateFixture, channel: FakeRemoteChannel = FakeRemoteChannel(), creatorOnly: Bool = false,
                              observers: Int = 1) async throws -> TabRuntime {
        channel.reply(RemoteFinishing.listing(AgentTerminalFixture.info(creatorOnly: creatorOnly, observers: observers)))
        let tab = try await RemoteFinishing.openLive(f, channel: channel, role: .observer)
        let bridge = try #require(tab.remoteBridge)
        await bridge.pendingControlLookup?.value
        tab.remote?.apply(bridge.snapshot)
        #expect(tab.remote?.agent?.name == "ios-build")
        return tab
    }

    /// Take Over through the store, then the controller stream's replay.
    static func takeOver(_ f: RemoteCreateFixture, tab: TabRuntime, channel: FakeRemoteChannel) async throws {
        #expect(f.store.performRemoteControl(.takeControl, tabID: tab.id))
        let open = try #require(await channel.opens.next())
        #expect(open.role == .controller)
        open.events(.frame(.replayEnd))
        tab.remote?.apply(try #require(tab.remoteBridge).snapshot)
        #expect(tab.remote?.connection == .live(.controller))
    }

    static func owner(_ f: RemoteCreateFixture) -> RemoteInputOwner {
        f.store.remoteInputOwner(pin: RemoteFinishing.server.pin, terminalID: "t1")
    }
}

@MainActor
struct RemoteInputOwnerTests {
    @Test func startsAsAgent() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        _ = try await AgentTerminalTabs.openObserving(f)
        #expect(AgentTerminalTabs.owner(f) == .agent)
    }

    @Test func takeOverMakesPerson() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let channel = FakeRemoteChannel()
        let tab = try await AgentTerminalTabs.openObserving(f, channel: channel)
        try await AgentTerminalTabs.takeOver(f, tab: tab, channel: channel)
        #expect(AgentTerminalTabs.owner(f) == .person)
        #expect(tab.remote?.statusLine == "You took over from claude")
    }

    @Test func handBackReturnsToAgent() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let channel = FakeRemoteChannel()
        let tab = try await AgentTerminalTabs.openObserving(f, channel: channel)
        try await AgentTerminalTabs.takeOver(f, tab: tab, channel: channel)
        #expect(f.store.remoteTabOffers(for: tab).controlTitle == "Hand Back")
        #expect(f.store.performRemoteControl(.observeOnly, tabID: tab.id))
        let open = try #require(await channel.opens.next())
        #expect(open.role == .observer)
        #expect(AgentTerminalTabs.owner(f) == .agent)
    }

    @Test func closingTheTabReturnsToAgent() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let channel = FakeRemoteChannel()
        let tab = try await AgentTerminalTabs.openObserving(f, channel: channel)
        try await AgentTerminalTabs.takeOver(f, tab: tab, channel: channel)
        f.store.closeTab(id: tab.id)
        #expect(AgentTerminalTabs.owner(f) == .agent)
    }

    enum Closer: CaseIterable { case pane, session, window }

    @Test(arguments: Closer.allCases)
    func closingThePaneSessionAndWindowReturnToAgent(closer: Closer) async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let channel = FakeRemoteChannel()
        let tab = try await AgentTerminalTabs.openObserving(f, channel: channel)
        try await AgentTerminalTabs.takeOver(f, tab: tab, channel: channel)
        #expect(AgentTerminalTabs.owner(f) == .person)
        switch closer {
        case .pane:
            // The app's last Pane can't close.
            _ = f.window.addSession()
            let pane = try #require(f.tree.allPanes.first { $0.tabs.contains { $0.id == tab.id } })
            _ = f.store.closePane(id: pane.id, force: true)
        case .session:
            f.store.removeSession(id: f.store.sessions[0].id)
        case .window:
            f.store.removeWindow(id: f.window.id)
        }
        #expect(AgentTerminalTabs.owner(f) == .agent)
    }

    @Test func anotherTerminalsClaimDoesNotCount() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let channel = FakeRemoteChannel()
        let tab = try await AgentTerminalTabs.openObserving(f, channel: channel)
        try await AgentTerminalTabs.takeOver(f, tab: tab, channel: channel)
        #expect(f.store.remoteInputOwner(pin: RemoteFinishing.server.pin, terminalID: "t2") == .agent)
        #expect(f.store.remoteInputOwner(pin: "other", terminalID: "t1") == .agent)
    }
}

@MainActor
struct RemoteTakeOverConfirmTests {
    @Test func creatorOnlyTakeOverAsksFirst() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let channel = FakeRemoteChannel()
        let tab = try await AgentTerminalTabs.openObserving(f, channel: channel, creatorOnly: true)
        #expect(f.store.remoteTabOffers(for: tab).controlTitle == "Take Over\u{2026}")
        #expect(f.store.performRemoteControl(.takeControl, tabID: tab.id))
        let pending = try #require(f.window.pendingTakeOver)
        #expect(pending.tabID == tab.id)
        #expect(pending.title == "Take over \u{201C}ios-build\u{201D} anyway?")
        #expect(pending.message == "claude asked not to be interrupted. You can hand it back from the Tab\u{2019}s menu.")
        #expect(channel.opens.buffered.isEmpty)
        #expect(AgentTerminalTabs.owner(f) == .agent)
    }

    @Test func confirmTakesControl() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let channel = FakeRemoteChannel()
        let tab = try await AgentTerminalTabs.openObserving(f, channel: channel, creatorOnly: true)
        #expect(f.store.performRemoteControl(.takeControl, tabID: tab.id))
        f.window.confirmPendingTakeOver()
        #expect(f.window.pendingTakeOver == nil)
        let open = try #require(await channel.opens.next())
        #expect(open.role == .controller)
        #expect(AgentTerminalTabs.owner(f) == .person)
    }

    @Test func cancelLeavesTheTabObserving() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let channel = FakeRemoteChannel()
        let tab = try await AgentTerminalTabs.openObserving(f, channel: channel, creatorOnly: true)
        #expect(f.store.performRemoteControl(.takeControl, tabID: tab.id))
        f.window.cancelPendingTakeOver()
        #expect(f.window.pendingTakeOver == nil)
        #expect(channel.opens.buffered.isEmpty)
        #expect(tab.remote?.connection == .live(.observer))
        #expect(AgentTerminalTabs.owner(f) == .agent)
    }

    @Test func confirmAfterTheTabChangedDoesNothing() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let channel = FakeRemoteChannel()
        let tab = try await AgentTerminalTabs.openObserving(f, channel: channel, creatorOnly: true)
        #expect(f.store.performRemoteControl(.takeControl, tabID: tab.id))
        let pending = try #require(f.window.pendingTakeOver)
        f.store.closeTab(id: tab.id)
        #expect(f.window.pendingTakeOver == nil)
        f.store.confirmTakeOver(pending)
        #expect(channel.opens.buffered.isEmpty)
        #expect(AgentTerminalTabs.owner(f) == .agent)
    }

    @Test func plainAgentTakeOverDoesNotAsk() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let channel = FakeRemoteChannel()
        let tab = try await AgentTerminalTabs.openObserving(f, channel: channel)
        #expect(f.store.remoteTabOffers(for: tab).controlTitle == "Take Over")
        #expect(f.store.performRemoteControl(.takeControl, tabID: tab.id))
        #expect(f.window.pendingTakeOver == nil)
        let open = try #require(await channel.opens.next())
        #expect(open.role == .controller)
    }
}

extension RemoteTabEndTests {
    @Test func endAsksWhenAnAgentIsInControlWithNoOtherClient() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        // The observer Tab is the only client: the agent holds no stream.
        let tab = try await AgentTerminalTabs.openObserving(f, observers: 1)
        #expect(f.store.endRemoteTerminalTitle(for: tab) == "End Remote Terminal\u{2026}")
        let task = try #require(f.store.requestEndRemoteTerminal(tabID: tab.id))
        await task.value
        let pending = try #require(f.window.pendingRemoteEnd)
        #expect(pending.others == 0)
        #expect(pending.agent == "claude")
    }

    @Test func endDoesNotAskAfterTakeOverWithNoOtherClient() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let channel = FakeRemoteChannel()
        let tab = try await AgentTerminalTabs.openObserving(f, channel: channel, observers: 0)
        try await AgentTerminalTabs.takeOver(f, tab: tab, channel: channel)
        #expect(f.store.endRemoteTerminalTitle(for: tab) == "End Remote Terminal")
        let task = try #require(f.store.requestEndRemoteTerminal(tabID: tab.id))
        await task.value
        #expect(f.window.pendingRemoteEnd == nil)
        #expect(await channel.calls.next(where: RemoteFinishing.isTerminate) == .terminate(RemoteFinishing.server.target, id: "t1"))
    }

    @Test func pendingRemoteEndMessageNamesTheAgent() {
        let alone = PendingRemoteEnd(tabID: UUID(), terminalTitle: "ios-build", server: "gordon", others: 0, agent: "claude")
        #expect(alone.message == "claude is working in it. Anything running in it will stop.")
        let watched = PendingRemoteEnd(tabID: UUID(), terminalTitle: "ios-build", server: "gordon", others: 1, agent: "claude")
        #expect(watched.message == "claude is working in it. 1 other viewer will be disconnected, and anything running in it will stop.")
        #expect(PendingRemoteEnd(tabID: UUID(), terminalTitle: "x", server: "gordon", others: 1).message
            == "1 other viewer will be disconnected, and anything running in it will stop.")
    }
}

extension RemoteTerminalBridgeTests {
    static func agentInfo() -> TerminalInfo {
        AgentTerminalFixture.info()
    }

    @Test func restoredAgentTerminalSavedAsControllerComesBackObserving() async throws {
        let harness = Harness(request: .restore(terminalID: "t1", savedRole: .controller))
        harness.channel.reply(Self.listing([Self.agentInfo()]))
        let open = try await harness.start()
        #expect(open.role == .observer)
        #expect(!open.ifUncontrolled)
        open.events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.connection == .live(.observer))
        #expect(harness.bridge.snapshot.control?.agent?.name == "ios-build")
        #expect(harness.bridge.persistedRecord?.role == .observer)
    }

    @Test func reconnectAfterNetworkDropKeepsThePersonsControl() async throws {
        let harness = Harness(request: .attach(terminalID: "t1", role: .controller))
        harness.channel.reply(Self.listing([Self.agentInfo()]))
        let first = try await harness.start()
        #expect(first.role == .controller)
        first.events(.frame(.replayEnd))
        first.events(.ended(.failed(.transport(domain: NSURLErrorDomain, code: -1005, message: "lost")), terminal: nil))
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        let second = try await harness.nextOpen()
        #expect(second.role == .controller)
    }

    @Test func restoredPlainTerminalKeepsController() async throws {
        let harness = Harness(request: .restore(terminalID: "t1", savedRole: .controller))
        harness.channel.reply(Self.listing([Self.info()]))
        let open = try await harness.start()
        #expect(open.role == .controller)
        #expect(harness.bridge.persistedRecord?.role == .controller)
    }
}
