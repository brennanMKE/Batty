// NewRemoteTerminalPresentTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import Foundation
import GatewayProtocol
import Testing

/// The Tab bar's Option-click +, ⌥⌘T and File › New Remote Terminal… open the
/// sheet for a Pane, prefilled; with the gate closed they add a local Tab.
@MainActor
struct NewRemoteTerminalPresentTests {
    private let testDefaults = TestDefaults()
    static let gordon = GatewayPairedServer(pin: "aa11", name: "Gordon's Mac mini", pairedAt: .distantPast, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil, shortName: "gordon")
    private let folder = NSHomeDirectory() + "/Developer/x"

    private func makeStore(flag: Bool = true, optIn: Bool = true, paired: Bool = true) -> AppStateStore {
        let defaults = testDefaults.defaults
        defaults.set(optIn, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        defaults.set(false, forKey: SettingsPreference.systemNotificationsKey)
        let flags = FeatureFlags(sharedProjectImages: false, remoteTerminals: flag)
        let pane = PaneRuntime(tabs: [TabRuntime(workingDirectory: folder, hostBridgeFactory: .disabled)])
        let store = AppStateStore(sessions: [SessionRuntime(tree: SplitTree(root: .leaf(pane)))], preferences: defaults, featureFlags: flags)
        store.isBattyActiveProvider = { false }
        let directory = RemoteServerDirectory(calls: FakeGatewayCalls(), awaitConnected: { .disabled }, gateOn: { true }, localHostName: "x", defaults: TestDefaults().defaults)
        if paired { directory.replace(with: [Self.gordon]) }
        store.remoteServerDirectory = directory
        return store
    }

    private func firstPane(_ store: AppStateStore) -> PaneRuntime {
        store.sessions[0].tree.allPanes[0]
    }

    @Test func gateClosedWithFlagOff() {
        defer { testDefaults.tearDown() }
        let store = makeStore(flag: false)
        #expect(store.presentNewRemoteTerminal(paneID: firstPane(store).id) == .gateClosed)
        #expect(store.windows[0].remoteSheet == nil)
    }

    @Test func gateClosedWithOptInOff() {
        defer { testDefaults.tearDown() }
        let store = makeStore(optIn: false)
        #expect(store.presentNewRemoteTerminal(paneID: firstPane(store).id) == .gateClosed)
        #expect(store.windows[0].remoteSheet == nil)
    }

    @Test func gateClosedWithNoPairedServer() {
        defer { testDefaults.tearDown() }
        let store = makeStore(paired: false)
        #expect(store.presentNewRemoteTerminal(paneID: firstPane(store).id) == .gateClosed)
        #expect(store.windows[0].remoteSheet == nil)
    }

    @Test func presentsTheSheetForTheGivenPane() {
        defer { testDefaults.tearDown() }
        let store = makeStore()
        let first = firstPane(store)
        let tree = store.sessions[0].tree
        let second = tree.splitFocusedPane(direction: .horizontal)
        #expect(tree.focusedPaneID == second.id, "precondition: the first Pane is not focused")

        #expect(store.presentNewRemoteTerminal(paneID: first.id) == .presented)
        #expect(store.windows[0].remoteSheet == .newTerminal(preselectedPin: nil, paneID: first.id, folder: "~/Developer/x"))
    }

    @Test func presentsForTheFocusedPaneWithoutAPaneID() {
        defer { testDefaults.tearDown() }
        let store = makeStore()
        let pane = firstPane(store)
        #expect(store.presentNewRemoteTerminal(paneID: nil, in: store.windows[0]) == .presented)
        #expect(store.windows[0].remoteSheet == .newTerminal(preselectedPin: nil, paneID: pane.id, folder: "~/Developer/x"))
    }

    @Test func unavailableWhenEveryServerDeniesCreate() {
        defer { testDefaults.tearDown() }
        let store = makeStore()
        store.remoteServerDirectory.noteCreateRefused(pin: Self.gordon.pin)
        #expect(store.presentNewRemoteTerminal(paneID: firstPane(store).id) == .unavailable)
        #expect(store.windows[0].remoteSheet == nil)
    }

    @Test func unavailableForANonTerminalPane() throws {
        defer { testDefaults.tearDown() }
        let store = makeStore()
        let tree = store.sessions[0].tree
        let split = tree.splitPane(id: firstPane(store).id, direction: .horizontal, kind: .gitStatus, contentFactory: { _ in nil }, isSessionSelected: true)
        let git = try #require(split)
        #expect(store.presentNewRemoteTerminal(paneID: git.id) == .unavailable)
        #expect(store.windows[0].remoteSheet == nil)
    }

    @Test(arguments: [true, false])
    func optionPlusAddsALocalTabWhenTheGateIsClosed(optionHeld: Bool) {
        defer { testDefaults.tearDown() }
        let store = makeStore(optIn: false)
        let pane = firstPane(store)
        #expect(store.addTabFromTabBarPlus(paneID: pane.id, optionHeld: optionHeld) == nil)
        #expect(pane.tabs.count == 2)
        #expect(pane.activeTab?.terminal.configuration.workingDirectory == folder)
        #expect(store.windows[0].remoteSheet == nil)
    }

    @Test func plainPlusNeverPresentsWithTheGateOpen() {
        defer { testDefaults.tearDown() }
        let store = makeStore()
        let pane = firstPane(store)
        #expect(store.addTabFromTabBarPlus(paneID: pane.id, optionHeld: false) == nil)
        #expect(pane.tabs.count == 2)
        #expect(store.windows[0].remoteSheet == nil)
    }

    @Test func optionPlusPresentsAndAddsNoTabWithTheGateOpen() {
        defer { testDefaults.tearDown() }
        let store = makeStore()
        let pane = firstPane(store)
        #expect(store.addTabFromTabBarPlus(paneID: pane.id, optionHeld: true) == .presented)
        #expect(pane.tabs.count == 1)
        #expect(store.windows[0].remoteSheet == .newTerminal(preselectedPin: nil, paneID: pane.id, folder: "~/Developer/x"))
    }

    // MARK: - ⌥⌘T through BattyShortcuts

    @Test func optionCmdTActsAsNewTabWhileGateClosed() {
        defer { testDefaults.tearDown() }
        let store = makeStore(flag: false)
        let pane = firstPane(store)
        BattyShortcuts.perform(.newRemoteTerminal, in: store.windows[0], appStore: store)
        #expect(pane.tabs.count == 2)
        #expect(store.windows[0].remoteSheet == nil)
    }

    @Test func optionCmdTPresentsTheSheetWhileGateOpen() {
        defer { testDefaults.tearDown() }
        let store = makeStore()
        let pane = firstPane(store)
        BattyShortcuts.perform(.newRemoteTerminal, in: store.windows[0], appStore: store)
        #expect(pane.tabs.count == 1)
        #expect(store.windows[0].remoteSheet == .newTerminal(preselectedPin: nil, paneID: pane.id, folder: "~/Developer/x"))
    }
}
