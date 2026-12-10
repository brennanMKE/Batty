// RemoteCreateRuleTests.swift

@testable import BattyKit
import BelfryProtocol
import Foundation
import Testing

struct RemoteCreateRuleTests {
    static let gordon = RemoteServerRef(pin: "aa11", name: "gordon")
    static let joe = RemoteServerRef(pin: "bb22", name: "joe")
    static let kim = RemoteServerRef(pin: "cc33", name: "kim")
    static let all = [gordon, joe, kim]
    private let home = "/Users/someone-else"

    private func source(_ pin: String? = nil, _ directory: String? = nil) -> RemoteCreateRule.Source {
        RemoteCreateRule.Source(remotePin: pin, directory: directory)
    }

    @Test func remoteSourceOnThatServerUsesItsFolder() {
        let folder = RemoteCreateRule.folder(serverPin: "bb22", source: source("bb22", "/srv/app"), lastFolder: "/var/last", home: home)
        #expect(folder == "/srv/app")
    }

    @MainActor
    @Test func remoteSourceFallsBackToMetadataFolder() throws {
        let pane = PaneRuntime(tabs: [TabRuntime(hostBridgeFactory: .disabled)])
        let tab = try #require(pane.addRemoteTab(RemoteTabSpec(server: Self.joe, request: .attach(terminalID: "t1", role: .controller), channel: FakeRemoteChannel(), clock: TestClock())))
        #expect(RemoteCreateRule.source(for: tab) == source("bb22", nil))
        tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .connecting, metadata: TerminalMetadata(workingDirectory: "/srv/meta")))
        #expect(RemoteCreateRule.source(for: tab) == source("bb22", "/srv/meta"))
        tab.workingDirectory = "/srv/osc7"
        #expect(RemoteCreateRule.source(for: tab) == source("bb22", "/srv/osc7"))
    }

    @Test func remoteSourceOnAnotherServerSkipsToLastFolder() {
        let folder = RemoteCreateRule.folder(serverPin: "aa11", source: source("bb22", "/srv/app"), lastFolder: "/var/last", home: home)
        #expect(folder == "/var/last")
    }

    @Test func localSourceUsesTildeRelativeFolder() {
        let folder = RemoteCreateRule.folder(serverPin: "aa11", source: source(nil, home + "/Developer/x"), lastFolder: "/var/last", home: home)
        #expect(folder == "~/Developer/x")
    }

    @Test func localSourceOutsideHomeStaysAbsolute() {
        let folder = RemoteCreateRule.folder(serverPin: "aa11", source: source(nil, "/opt/work"), lastFolder: "/var/last", home: home)
        #expect(folder == "/opt/work")
    }

    @Test func lastFolderWhenNoSourceFolder() {
        #expect(RemoteCreateRule.folder(serverPin: "aa11", source: source(), lastFolder: "/var/last", home: home) == "/var/last")
        #expect(RemoteCreateRule.folder(serverPin: "aa11", source: source("aa11", nil), lastFolder: "/var/last", home: home) == "/var/last")
    }

    @Test func homeWhenNothingApplies() {
        #expect(RemoteCreateRule.folder(serverPin: "aa11", source: source(), lastFolder: nil, home: home) == nil)
    }

    @Test func emptyAndWhitespaceFoldersAreSkipped() {
        #expect(RemoteCreateRule.folder(serverPin: "aa11", source: source("aa11", "  "), lastFolder: " \n", home: home) == nil)
        #expect(RemoteCreateRule.folder(serverPin: "aa11", source: source(nil, ""), lastFolder: "  /var/last ", home: home) == "/var/last")
    }

    @Test func serverPrefersExplicitThenSourceThenLastUsedThenFirst() {
        #expect(RemoteCreateRule.server(creatable: Self.all, explicit: Self.kim, source: source("bb22"), lastUsedPin: "bb22") == Self.kim)
        #expect(RemoteCreateRule.server(creatable: Self.all, explicit: nil, source: source("cc33"), lastUsedPin: "bb22") == Self.kim)
        #expect(RemoteCreateRule.server(creatable: Self.all, explicit: nil, source: source(nil, "/x"), lastUsedPin: "bb22") == Self.joe)
        #expect(RemoteCreateRule.server(creatable: [Self.joe, Self.kim], explicit: nil, source: source(), lastUsedPin: "gone") == Self.joe)
    }

    @Test func deniedServersAreNeverPicked() {
        let creatable = [Self.kim]
        #expect(RemoteCreateRule.server(creatable: creatable, explicit: Self.gordon, source: source(), lastUsedPin: nil) == nil)
        #expect(RemoteCreateRule.server(creatable: creatable, explicit: nil, source: source("aa11"), lastUsedPin: "bb22") == Self.kim)
    }

    @Test func noCreatableServerPicksNil() {
        #expect(RemoteCreateRule.server(creatable: [], explicit: nil, source: source("aa11"), lastUsedPin: "aa11") == nil)
    }

    @Test func menuOrderPutsLastUsedFirst() {
        #expect(RemoteCreateRule.menuOrder(Self.all, lastUsedPin: "cc33") == [Self.kim, Self.gordon, Self.joe])
        #expect(RemoteCreateRule.menuOrder(Self.all, lastUsedPin: "gone") == Self.all)
        #expect(RemoteCreateRule.menuOrder(Self.all, lastUsedPin: nil) == Self.all)
    }
}

struct RemoteCreateMemoryTests {
    private let testDefaults = TestDefaults()
    private var defaults: UserDefaults { testDefaults.defaults }

    @Test func recordRoundTripsPerServer() {
        RemoteCreateMemory.record(pin: "aa11", folder: "~/a", defaults: defaults)
        RemoteCreateMemory.record(pin: "bb22", folder: "/srv/b", defaults: defaults)
        #expect(RemoteCreateMemory.lastFolder(forPin: "aa11", defaults: defaults) == "~/a")
        #expect(RemoteCreateMemory.lastFolder(forPin: "bb22", defaults: defaults) == "/srv/b")
        #expect(RemoteCreateMemory.lastFolder(forPin: "cc33", defaults: defaults) == nil)
    }

    @Test func recordingNilFolderRemovesTheEntry() {
        RemoteCreateMemory.record(pin: "aa11", folder: "~/a", defaults: defaults)
        RemoteCreateMemory.record(pin: "bb22", folder: "/srv/b", defaults: defaults)
        RemoteCreateMemory.record(pin: "aa11", folder: nil, defaults: defaults)
        #expect(RemoteCreateMemory.lastFolder(forPin: "aa11", defaults: defaults) == nil)
        RemoteCreateMemory.record(pin: "bb22", folder: "  ", defaults: defaults)
        #expect(RemoteCreateMemory.lastFolder(forPin: "bb22", defaults: defaults) == nil)
    }

    @Test func recordSetsLastServerPin() {
        defaults.set("aa11", forKey: NewRemoteTerminalModel.lastServerPinKey)
        RemoteCreateMemory.record(pin: "bb22", folder: nil, defaults: defaults)
        #expect(RemoteCreateMemory.lastServerPin(defaults) == "bb22")
        #expect(defaults.string(forKey: NewRemoteTerminalModel.lastServerPinKey) == "bb22")
    }
}
