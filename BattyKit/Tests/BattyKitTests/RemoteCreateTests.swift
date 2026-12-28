// RemoteCreateTests.swift

@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// One-step remote creates: ⌃⌘T, the File item and its split alternates,
/// the palette, the + menu and Duplicate Tab all go through
/// `AppStateStore.createRemoteTerminal`.
@MainActor
final class RemoteCreateFixture {
    let testDefaults = TestDefaults()
    static let gordon = GatewayPairedServer(pin: "aa11", name: "Gordon's Mac mini", pairedAt: .distantPast, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil, shortName: "gordon")
    static let joe = GatewayPairedServer(pin: "bb22", name: "Joe's Mac", pairedAt: .distantPast, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil, shortName: "joe")
    let folder = NSHomeDirectory() + "/Developer/x"
    let store: AppStateStore
    private(set) var requests: [(RemoteServerRef, RemoteTerminalRequest)] = []

    init(flag: Bool = true, flags explicitFlags: FeatureFlags? = nil, optIn: Bool = true, servers: [GatewayPairedServer] = [gordon],
         remoteViewData: any RemoteDataSubscribing = GatewayRemoteData.shared) {
        let defaults = testDefaults.defaults
        defaults.set(optIn, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        defaults.set(false, forKey: SettingsPreference.systemNotificationsKey)
        let flags = explicitFlags ?? FeatureFlags(sharedProjectImages: false, remoteTerminals: flag)
        let pane = PaneRuntime(tabs: [TabRuntime(workingDirectory: folder, hostBridgeFactory: .disabled)])
        store = AppStateStore(sessions: [SessionRuntime(tree: SplitTree(root: .leaf(pane)))], preferences: defaults, featureFlags: flags, remoteViewData: remoteViewData)
        store.isBattyActiveProvider = { false }
        let directory = RemoteServerDirectory(calls: FakeGatewayCalls(), awaitConnected: { .disabled }, gateOn: { true }, localHostName: "x", defaults: TestDefaults().defaults)
        directory.replace(with: servers)
        store.remoteServerDirectory = directory
        store.remoteTabSpecFactory = { [unowned self] server, request in
            requests.append((server, request))
            return RemoteTabSpec(server: server, request: request, channel: FakeRemoteChannel(), clock: TestClock())
        }
    }

    var defaults: UserDefaults { testDefaults.defaults }
    var window: WindowRuntime { store.windows[0] }
    var tree: SplitTree { store.sessions[0].tree }
    var firstPane: PaneRuntime { tree.allPanes[0] }
    var lastFolder: String? { requests.last.flatMap { if case .create(let folder, _, _, _, _) = $0.1 { folder } else { nil } } }

    func tab(_ outcome: RemoteCreateOutcome) -> TabRuntime? {
        guard case .created(let id) = outcome else { return nil }
        return tree.allPanes.lazy.compactMap { $0.tabs.first { $0.id == id } }.first
    }

    func tearDown() { testDefaults.tearDown() }
}

@MainActor
struct RemoteCreateTests {
    @Test(arguments: [(false, true, true), (true, false, true), (true, true, false)])
    func gateClosedCreatesNothing(flag: Bool, optIn: Bool, paired: Bool) {
        let f = RemoteCreateFixture(flag: flag, optIn: optIn, servers: paired ? [RemoteCreateFixture.gordon] : [])
        defer { f.tearDown() }
        #expect(f.store.createRemoteTerminal(in: f.window) == .gateClosed)
        #expect(f.firstPane.tabs.count == 1)
        #expect(f.requests.isEmpty)
        #expect(RemoteCreateMemory.lastServerPin(f.defaults) == nil)
    }

    @Test func createsARemoteTabInTheFocusedPaneAtOnce() throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let tab = try #require(f.tab(f.store.createRemoteTerminal(in: f.window)))
        #expect(tab.isRemote)
        #expect(tab.remote?.connection == .connecting)
        #expect(f.firstPane.tabs.count == 2)
        #expect(f.firstPane.activeTabID == tab.id)
        #expect(f.requests.first?.0.pin == "aa11")
    }

    @Test func createSendsTheRuleFolder() throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        _ = try #require(f.tab(f.store.createRemoteTerminal(in: f.window)))
        #expect(f.requests.last?.1 == .create(workingDirectory: "~/Developer/x", command: nil, labels: [:]))
    }

    @Test func plainCreateSendsNoTags() throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        _ = try #require(f.tab(f.store.createRemoteTerminal(in: f.window)))
        guard case .create(_, _, _, let tags, _)? = f.requests.last?.1 else {
            Issue.record("expected a create")
            return
        }
        #expect(tags.isEmpty)
    }

    @Test func createInTheGivenPaneNotTheFocusedOne() throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let first = f.firstPane
        let second = f.tree.splitFocusedPane(direction: .horizontal)
        #expect(f.tree.focusedPaneID == second.id, "precondition: the first Pane is not focused")
        let tab = try #require(f.tab(f.store.createRemoteTerminal(paneID: first.id)))
        #expect(first.tabs.contains { $0.id == tab.id })
        #expect(!second.tabs.contains { $0.id == tab.id })
    }

    @Test func createRecordsServerAndFolder() throws {
        let f = RemoteCreateFixture(servers: [RemoteCreateFixture.gordon, RemoteCreateFixture.joe])
        defer { f.tearDown() }
        f.defaults.set("aa11", forKey: NewRemoteTerminalModel.lastServerPinKey)
        _ = try #require(f.tab(f.store.createRemoteTerminal(on: RemoteServerRef(pin: "bb22", name: "joe"), in: f.window)))
        #expect(RemoteCreateMemory.lastServerPin(f.defaults) == "bb22")
        #expect(RemoteCreateMemory.lastFolder(forPin: "bb22", defaults: f.defaults) == "~/Developer/x")
    }

    @Test(arguments: [SplitDirection.horizontal, .vertical])
    func splitAddsAPaneHoldingTheRemoteTab(direction: SplitDirection) throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let first = f.firstPane
        let tab = try #require(f.tab(f.store.createRemoteTerminal(placement: .split(direction), in: f.window)))
        #expect(f.tree.allPanes.count == 2)
        #expect(first.tabs.count == 1)
        let newPane = try #require(f.tree.allPanes.first { $0.id != first.id })
        #expect(newPane.tabs.map(\.id) == [tab.id])
        #expect(f.tree.focusedPaneID == newPane.id)
        #expect(f.lastFolder == "~/Developer/x")
        guard case .split(_, let splitDirection, _, _, _) = f.tree.root else {
            Issue.record("expected a split root")
            return
        }
        #expect(splitDirection == direction)
    }

    @Test func unavailableWhenEveryServerDenies() {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        f.store.remoteServerDirectory.noteCreateRefused(pin: "aa11")
        #expect(f.store.createRemoteTerminal(in: f.window) == .unavailable)
        #expect(f.firstPane.tabs.count == 1)
        #expect(f.requests.isEmpty)
    }

    @Test func unavailableForANonTerminalPane() throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let split = f.tree.splitPane(id: f.firstPane.id, direction: .horizontal, kind: .gitStatus, contentFactory: { _ in nil }, isSessionSelected: true)
        let git = try #require(split)
        #expect(f.store.createRemoteTerminal(paneID: git.id) == .unavailable)
        #expect(f.requests.isEmpty)
    }

    @Test func explicitDeniedServerIsUnavailable() {
        let f = RemoteCreateFixture(servers: [RemoteCreateFixture.gordon, RemoteCreateFixture.joe])
        defer { f.tearDown() }
        f.store.remoteServerDirectory.noteCreateRefused(pin: "bb22")
        #expect(f.store.createRemoteTerminal(on: RemoteServerRef(pin: "bb22", name: "joe"), in: f.window) == .unavailable)
        #expect(f.requests.isEmpty)
    }

    @Test func duplicateRemoteTabUsesSameServerAndFolder() throws {
        let f = RemoteCreateFixture(servers: [RemoteCreateFixture.gordon, RemoteCreateFixture.joe])
        defer { f.tearDown() }
        f.defaults.set("aa11", forKey: NewRemoteTerminalModel.lastServerPinKey)
        let source = try #require(f.tab(f.store.createRemoteTerminal(on: RemoteServerRef(pin: "bb22", name: "joe"), in: f.window)))
        source.workingDirectory = "/srv/app"
        f.defaults.set("aa11", forKey: NewRemoteTerminalModel.lastServerPinKey)
        let copy = try #require(f.tab(f.store.duplicateRemoteTab(tabID: source.id)))
        #expect(copy.remote?.server.pin == "bb22")
        #expect(f.requests.last?.1 == .create(workingDirectory: "/srv/app", command: nil, labels: [:]))
        #expect(f.firstPane.tabs.contains { $0.id == copy.id })
    }

    @Test func oneStepCreateUsesTheDefaultServer() throws {
        let f = RemoteCreateFixture(servers: [RemoteCreateFixture.gordon, RemoteCreateFixture.joe])
        defer { f.tearDown() }
        f.defaults.set("aa11", forKey: NewRemoteTerminalModel.lastServerPinKey)
        RemoteCreateMemory.setDefaultServerPin("bb22", defaults: f.defaults)
        let tab = try #require(f.tab(f.store.createRemoteTerminal(in: f.window)))
        #expect(tab.remote?.server.pin == "bb22")
    }

    @Test func remoteSourceTabBeatsTheDefault() throws {
        let f = RemoteCreateFixture(servers: [RemoteCreateFixture.gordon, RemoteCreateFixture.joe])
        defer { f.tearDown() }
        _ = try #require(f.tab(f.store.createRemoteTerminal(on: RemoteServerRef(pin: "aa11", name: "gordon"), in: f.window)))
        RemoteCreateMemory.setDefaultServerPin("bb22", defaults: f.defaults)
        let tab = try #require(f.tab(f.store.createRemoteTerminal(in: f.window)))
        #expect(tab.remote?.server.pin == "aa11")
    }

    @Test func clearingTheDefaultReturnsToLastUsed() throws {
        let f = RemoteCreateFixture(servers: [RemoteCreateFixture.gordon, RemoteCreateFixture.joe])
        defer { f.tearDown() }
        f.defaults.set("aa11", forKey: NewRemoteTerminalModel.lastServerPinKey)
        RemoteCreateMemory.setDefaultServerPin("bb22", defaults: f.defaults)
        RemoteCreateMemory.setDefaultServerPin(nil, defaults: f.defaults)
        let tab = try #require(f.tab(f.store.createRemoteTerminal(in: f.window)))
        #expect(tab.remote?.server.pin == "aa11")
    }

    @Test func deniedDefaultFallsBackToLastUsed() throws {
        let f = RemoteCreateFixture(servers: [RemoteCreateFixture.gordon, RemoteCreateFixture.joe])
        defer { f.tearDown() }
        f.defaults.set("aa11", forKey: NewRemoteTerminalModel.lastServerPinKey)
        RemoteCreateMemory.setDefaultServerPin("bb22", defaults: f.defaults)
        f.store.remoteServerDirectory.noteCreateRefused(pin: "bb22")
        let tab = try #require(f.tab(f.store.createRemoteTerminal(in: f.window)))
        #expect(tab.remote?.server.pin == "aa11")
        #expect(RemoteCreateMemory.defaultServerPin(f.defaults) == "bb22")
    }

    @Test func duplicateIgnoresTheDefault() throws {
        let f = RemoteCreateFixture(servers: [RemoteCreateFixture.gordon, RemoteCreateFixture.joe])
        defer { f.tearDown() }
        let source = try #require(f.tab(f.store.createRemoteTerminal(on: RemoteServerRef(pin: "bb22", name: "joe"), in: f.window)))
        RemoteCreateMemory.setDefaultServerPin("aa11", defaults: f.defaults)
        let copy = try #require(f.tab(f.store.duplicateRemoteTab(tabID: source.id)))
        #expect(copy.remote?.server.pin == "bb22")
    }

    @Test func duplicateIsDisallowedWhenServerDenied() {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        #expect(RemoteTerminalsMenu.canCreate(on: "aa11", state: f.store.remoteMenuState()))
        f.store.remoteServerDirectory.noteCreateRefused(pin: "aa11")
        #expect(!RemoteTerminalsMenu.canCreate(on: "aa11", state: f.store.remoteMenuState()))
    }

    @Test func createdRemoteTabJoinsTheRegistry() throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let tab = try #require(f.tab(f.store.createRemoteTerminal(in: f.window)))
        let split = try #require(f.tab(f.store.createRemoteTerminal(placement: .split(.horizontal), in: f.window)))
        let bridges = try [tab, split].map { try #require($0.remoteBridge) }
        #expect(f.store.remoteControl.holdersForTesting == bridges.map { ObjectIdentifier($0) })
    }
}

@MainActor
struct RemoteCreateRefusalTests {
    static let server = RemoteServerRef(pin: "aa11", name: "gordon")
    static let refused = GatewayCallError.belfry(.http(status: 409, message: "not permitted: this device may not create terminals"))

    private func snapshot(_ error: GatewayCallError) -> RemoteTerminalSnapshot {
        RemoteTerminalSnapshot(terminalID: nil, connection: .stopped(.createFailed(error)))
    }

    @Test func cantCreateRefusalCallsTheHook() {
        let model = RemoteTabModel(server: Self.server, clock: TestClock())
        var refused: [RemoteServerRef] = []
        model.onCreateRefused = { refused.append($0) }
        model.apply(snapshot(Self.refused))
        #expect(refused == [Self.server])
    }

    @Test(arguments: [
        GatewayCallError.belfry(.http(status: 404, message: "no such directory")),
        GatewayCallError.transport(domain: NSURLErrorDomain, code: NSURLErrorTimedOut, message: "timed out"),
    ])
    func otherCreateFailuresDoNotCallTheHook(error: GatewayCallError) {
        let model = RemoteTabModel(server: Self.server, clock: TestClock())
        var refused: [RemoteServerRef] = []
        model.onCreateRefused = { refused.append($0) }
        model.apply(snapshot(error))
        #expect(refused.isEmpty)
    }

    @Test func storeCreateRefusalMarksServerDenied() throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let tab = try #require(f.tab(f.store.createRemoteTerminal(in: f.window)))
        tab.remote?.apply(snapshot(Self.refused))
        #expect(f.store.remoteServerDirectory.createDenied == ["aa11"])
        let commands = RemoteTerminalsMenu.paletteCommands(state: f.store.remoteMenuState(), hasTerminalPane: true, create: { _ in }, showSheet: {}, showList: {})
        #expect(!commands.contains { $0.id == "remote.new.aa11" })
    }

    @Test func sheetCreateRefusalAlsoMarksServerDenied() throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let spec = RemoteTabSpec(server: Self.server, request: .create(workingDirectory: nil, command: nil, labels: [:]), channel: FakeRemoteChannel(), clock: TestClock())
        let tab = try #require(f.store.openRemoteTerminal(spec, inPaneID: f.firstPane.id))
        tab.remote?.apply(snapshot(Self.refused))
        #expect(f.store.remoteServerDirectory.createDenied == ["aa11"])
    }
}

@MainActor
struct CreateRemoteTerminalShortcutTests {
    @Test func ctrlCmdTCreatesARemoteTabWhileGateOpen() {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        BattyShortcuts.perform(.createRemoteTerminal, in: f.window, appStore: f.store)
        #expect(f.firstPane.tabs.count == 2)
        #expect(f.firstPane.activeTab?.isRemote == true)
    }

    @Test func ctrlCmdTBeepsAndAddsNothingWhenAllDenied() {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        f.store.remoteServerDirectory.noteCreateRefused(pin: "aa11")
        BattyShortcuts.perform(.createRemoteTerminal, in: f.window, appStore: f.store)
        #expect(f.firstPane.tabs.count == 1)
        #expect(f.store.windows[0].remoteSheet == nil)
    }

    @Test func gateOpenReadsTheRemoteGate() {
        let open = RemoteCreateFixture()
        defer { open.tearDown() }
        #expect(open.store.isShortcutGateOpen(.remoteTerminals))
        let closed = RemoteCreateFixture(optIn: false)
        defer { closed.tearDown() }
        #expect(!closed.store.isShortcutGateOpen(.remoteTerminals))
    }
}
