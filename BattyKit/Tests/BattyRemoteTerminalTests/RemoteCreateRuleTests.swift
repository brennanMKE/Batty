// RemoteCreateRuleTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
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

    @Test func serverPrefersExplicitThenSourceThenDefaultThenLastUsedThenFirst() {
        #expect(RemoteCreateRule.server(creatable: Self.all, explicit: Self.kim, source: source("bb22"), defaultPin: "aa11", lastUsedPin: "bb22") == Self.kim)
        #expect(RemoteCreateRule.server(creatable: Self.all, explicit: nil, source: source("cc33"), defaultPin: "aa11", lastUsedPin: "bb22") == Self.kim)
        #expect(RemoteCreateRule.server(creatable: Self.all, explicit: nil, source: source(nil, "/x"), defaultPin: "aa11", lastUsedPin: "bb22") == Self.gordon)
        #expect(RemoteCreateRule.server(creatable: [Self.joe, Self.kim], explicit: nil, source: source(), defaultPin: "gone", lastUsedPin: nil) == Self.joe)
        #expect(RemoteCreateRule.server(creatable: Self.all, explicit: Self.kim, source: source("bb22"), defaultPin: nil, lastUsedPin: "bb22") == Self.kim)
        #expect(RemoteCreateRule.server(creatable: Self.all, explicit: nil, source: source("cc33"), defaultPin: nil, lastUsedPin: "bb22") == Self.kim)
        #expect(RemoteCreateRule.server(creatable: Self.all, explicit: nil, source: source(nil, "/x"), defaultPin: nil, lastUsedPin: "bb22") == Self.joe)
        #expect(RemoteCreateRule.server(creatable: [Self.joe, Self.kim], explicit: nil, source: source(), defaultPin: nil, lastUsedPin: "gone") == Self.joe)
    }

    @Test func sourceRemoteTabBeatsDefault() {
        #expect(RemoteCreateRule.server(creatable: Self.all, explicit: nil, source: source("aa11"), defaultPin: "bb22", lastUsedPin: nil) == Self.gordon)
    }

    @Test func defaultBeatsLastUsed() {
        #expect(RemoteCreateRule.server(creatable: Self.all, explicit: nil, source: source(), defaultPin: "bb22", lastUsedPin: "aa11") == Self.joe)
    }

    @Test func deniedOrUnpairedDefaultIsSkipped() {
        let creatable = [Self.gordon, Self.kim]
        #expect(RemoteCreateRule.server(creatable: creatable, explicit: nil, source: source(), defaultPin: "bb22", lastUsedPin: "cc33") == Self.kim)
        #expect(RemoteCreateRule.server(creatable: creatable, explicit: nil, source: source(), defaultPin: "bb22", lastUsedPin: nil) == Self.gordon)
    }

    @Test func explicitServerIgnoresDefault() {
        #expect(RemoteCreateRule.server(creatable: [Self.gordon], explicit: Self.joe, source: source(), defaultPin: "aa11", lastUsedPin: "aa11") == nil)
    }

    @Test func menuOrderPutsDefaultFirstThenLastUsed() {
        #expect(RemoteCreateRule.menuOrder(Self.all, defaultPin: "bb22", lastUsedPin: "cc33") == [Self.joe, Self.kim, Self.gordon])
        #expect(RemoteCreateRule.menuOrder(Self.all, defaultPin: "cc33", lastUsedPin: "cc33") == [Self.kim, Self.gordon, Self.joe])
        #expect(RemoteCreateRule.menuOrder(Self.all, defaultPin: "gone", lastUsedPin: "cc33") == [Self.kim, Self.gordon, Self.joe])
    }

    @Test func deniedServersAreNeverPicked() {
        let creatable = [Self.kim]
        #expect(RemoteCreateRule.server(creatable: creatable, explicit: Self.gordon, source: source(), defaultPin: nil, lastUsedPin: nil) == nil)
        #expect(RemoteCreateRule.server(creatable: creatable, explicit: nil, source: source("aa11"), defaultPin: nil, lastUsedPin: "bb22") == Self.kim)
    }

    @Test func noCreatableServerPicksNil() {
        #expect(RemoteCreateRule.server(creatable: [], explicit: nil, source: source("aa11"), defaultPin: nil, lastUsedPin: "aa11") == nil)
    }

    @Test func menuOrderPutsLastUsedFirst() {
        #expect(RemoteCreateRule.menuOrder(Self.all, defaultPin: nil, lastUsedPin: "cc33") == [Self.kim, Self.gordon, Self.joe])
        #expect(RemoteCreateRule.menuOrder(Self.all, defaultPin: nil, lastUsedPin: "gone") == Self.all)
        #expect(RemoteCreateRule.menuOrder(Self.all, defaultPin: nil, lastUsedPin: nil) == Self.all)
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

    @Test func defaultServerPinRoundTrips() {
        #expect(RemoteCreateMemory.defaultServerPin(defaults) == nil)
        RemoteCreateMemory.setDefaultServerPin("bb22", defaults: defaults)
        #expect(RemoteCreateMemory.defaultServerPin(defaults) == "bb22")
        #expect(defaults.string(forKey: RemoteCreateMemory.defaultServerPinKey) == "bb22")
    }

    @Test func clearDefaultRemovesTheKey() {
        RemoteCreateMemory.setDefaultServerPin("bb22", defaults: defaults)
        RemoteCreateMemory.setDefaultServerPin(nil, defaults: defaults)
        #expect(defaults.object(forKey: RemoteCreateMemory.defaultServerPinKey) == nil)
    }

    @Test func emptyDefaultReadsAsNil() {
        defaults.set("", forKey: RemoteCreateMemory.defaultServerPinKey)
        #expect(RemoteCreateMemory.defaultServerPin(defaults) == nil)
        RemoteCreateMemory.setDefaultServerPin("", defaults: defaults)
        #expect(defaults.object(forKey: RemoteCreateMemory.defaultServerPinKey) == nil)
    }

    @Test func recordDoesNotChangeTheDefault() {
        RemoteCreateMemory.setDefaultServerPin("aa11", defaults: defaults)
        RemoteCreateMemory.record(pin: "bb22", folder: "/srv", defaults: defaults)
        #expect(RemoteCreateMemory.defaultServerPin(defaults) == "aa11")
    }
}

extension RemoteCreateRuleTests {
    @Test func projectServerComesBetweenSourceAndDefault() {
        let fromProject = RemoteCreateRule.server(creatable: Self.all, explicit: nil, source: source(), projectPin: "cc33", defaultPin: "bb22", lastUsedPin: "aa11")
        #expect(fromProject == Self.kim)
        let fromSource = RemoteCreateRule.server(creatable: Self.all, explicit: nil, source: source("aa11", "/x"), projectPin: "cc33", defaultPin: "bb22", lastUsedPin: nil)
        #expect(fromSource == Self.gordon)
        let projectCantCreate = RemoteCreateRule.server(creatable: [Self.gordon, Self.joe], explicit: nil, source: source(), projectPin: "cc33", defaultPin: "bb22", lastUsedPin: nil)
        #expect(projectCantCreate == Self.joe)
    }

    @Test func projectFolderComesAfterSourceFolderAndBeforeLastFolder() {
        let project = RemoteCreateRule.ProjectHome(pin: "bb22", folder: "~/Developer/Batty")
        #expect(RemoteCreateRule.folder(serverPin: "bb22", source: source("bb22", "/srv/app"), project: project, lastFolder: "/var/last", home: home) == "/srv/app")
        #expect(RemoteCreateRule.folder(serverPin: "bb22", source: source(), project: project, lastFolder: "/var/last", home: home) == "~/Developer/Batty")
        #expect(RemoteCreateRule.folder(serverPin: "bb22", source: source(nil, home + "/local"), project: project, lastFolder: "/var/last", home: home) == "~/Developer/Batty",
                "a local Tab's folder doesn't name a folder on the Project's server")
    }

    @Test func projectFolderIgnoredForAnotherServer() {
        let project = RemoteCreateRule.ProjectHome(pin: "bb22", folder: "~/Developer/Batty")
        #expect(RemoteCreateRule.folder(serverPin: "aa11", source: source(), project: project, lastFolder: "/var/last", home: home) == "/var/last")
    }
}
