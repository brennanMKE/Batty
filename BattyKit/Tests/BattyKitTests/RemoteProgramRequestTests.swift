// RemoteProgramRequestTests.swift

@testable import BattyChannelCore
@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import Observation
import Testing

private nonisolated final class RequestWriteFlag: @unchecked Sendable {
    var fired = false
}

/// The remote computer is untrusted, so the checks for what must not leave this Mac search the
/// encoded bytes, not the decoded answer.
@MainActor
struct RemoteProgramRequestTests {
    private let testDefaults = TestDefaults()
    private static let server = RemoteServerRef(pin: "PIN-THIS", name: "cameron")
    private static let otherServer = RemoteServerRef(pin: "PIN-HIDDEN", name: "hidden-server")
    private static let mac = "Test MacBook"
    /// The debounce outlasts the run, so the choices these tests record are never written to disk.
    private let nameCache = SessionNameCache(
        fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("batty-program-requests-\(UUID().uuidString).json"),
        debounce: .seconds(3600), homeDirectory: "/Users/me")

    // MARK: - Fixture

    private func remoteTab(
        _ server: RemoteServerRef = Self.server, title: String? = nil, folder: String? = "/srv/app",
        connection: RemoteConnectionState = .live(.controller)
    ) -> TabRuntime {
        let spec = RemoteTabSpec(server: server, request: .attach(terminalID: "t1", role: .controller),
                                 channel: FakeRemoteChannel(), clock: TestClock())
        let tab = TabRuntime(titleOverride: title, hostBridgeFactory: .disabled, remote: spec)
        tab.remote?.apply(RemoteTerminalSnapshot(
            terminalID: "t1", connection: connection, metadata: TerminalMetadata(workingDirectory: folder)))
        return tab
    }

    private func localTab(title: String? = "HIDDEN-LOCAL-TITLE", folder: String = "/Users/me/HIDDEN-FOLDER") -> TabRuntime {
        TabRuntime(titleOverride: title, workingDirectory: folder, hostBridgeFactory: .disabled)
    }

    private func viewPane() -> PaneRuntime {
        PaneRuntime(tabs: [localTab(title: "HIDDEN-PLACEHOLDER")], kind: .gitStatus, contentFactory: { _ in nil })
    }

    private func session(_ panes: [PaneRuntime], title: String = "Session 1", pinned: Bool = false) -> SessionRuntime {
        var root = SplitTreeNode.leaf(panes[0])
        for pane in panes.dropFirst() {
            root = .split(id: UUID(), direction: .horizontal, ratio: SplitRatio(0.5), left: root, right: .leaf(pane))
        }
        return SessionRuntime(title: title, tree: SplitTree(root: root), titleOverride: pinned)
    }

    private func makeStore(_ sessions: [SessionRuntime]) -> AppStateStore {
        let defaults = testDefaults.defaults
        defaults.set(false, forKey: SettingsPreference.systemNotificationsKey)
        let store = AppStateStore(
            sessions: sessions,
            nameCache: nameCache,
            preferences: defaults,
            projectsFileURL: URL(fileURLWithPath: testDefaults.suiteName + "-projects/projects.json")
        )
        store.isBattyActiveProvider = { false }
        store.nameSuggester = nil
        return store
    }

    private func answerData(
        _ body: Data, _ store: AppStateStore, _ tab: TabRuntime, policy: RemoteProgramRequestPolicy = .allow
    ) -> Data? {
        let request = Result { () throws(ChannelRefusal) in try ChannelRequest.validate(body) }
        return store.answerProgramRequest(request, from: tab.id, policy: policy, mac: Self.mac)
    }

    private func ask(
        _ verb: ChannelVerb, _ store: AppStateStore, _ tab: TabRuntime,
        args: [String: ChannelJSON] = [:], policy: RemoteProgramRequestPolicy = .allow
    ) throws -> ChannelAnswer {
        try ChannelAnswer.decode(bytes(verb, store, tab, args: args, policy: policy))
    }

    private func bytes(
        _ verb: ChannelVerb, _ store: AppStateStore, _ tab: TabRuntime,
        args: [String: ChannelJSON] = [:], policy: RemoteProgramRequestPolicy = .allow
    ) throws -> Data {
        try #require(answerData(try ChannelFixture.body(verb, args: args), store, tab, policy: policy))
    }

    private func listed(_ store: AppStateStore, _ tab: TabRuntime, _ verb: ChannelVerb = .list) throws -> ChannelSession {
        let answer = try ask(verb, store, tab)
        #expect(answer.status == .ok)
        return try #require(answer.result(as: ChannelSession.self))
    }

    private func expectHidden(_ markers: [String], in data: Data) {
        let text = String(decoding: data, as: UTF8.self)
        for marker in markers { #expect(!text.contains(marker), "\(marker)") }
    }

    // MARK: - Target and control

    @Test func theTargetIsTheRequestingTabsSessionWhileAnotherIsSelected() throws {
        let tab = remoteTab()
        let mine = session([PaneRuntime(tabs: [tab])], title: "Mine", pinned: true)
        let other = session([PaneRuntime(tabs: [localTab()])], title: "HIDDEN-SESSION", pinned: true)
        let store = makeStore([other, mine])
        store.windows[0].selectedSessionID = other.id

        let data = try bytes(.list, store, tab)
        #expect(try listed(store, tab).id == mine.id)
        expectHidden(["HIDDEN", other.id.uuidString], in: data)
        #expect(store.windows[0].selectedSessionID == other.id)

        let far = remoteTab()
        let second = store.openWindowRuntime(for: WindowID())
        let farSession = second.addSession(title: "Far")
        farSession.tree.allPanes[0].tabs.append(far)
        second.selectedSessionID = second.sessions[0].id
        #expect(second.selectedSessionID != farSession.id)
        #expect(try listed(store, far).id == farSession.id)
        #expect(try listed(store, far).name == "Far")
    }

    @Test func aMovedTabAnswersForItsNewSession() throws {
        let tab = remoteTab()
        let from = PaneRuntime(tabs: [localTab(), tab])
        let to = PaneRuntime(tabs: [localTab()])
        let first = session([from])
        let second = session([to], title: "Session 2")
        let store = makeStore([first, second])
        #expect(try listed(store, tab).id == first.id)

        from.tabs.removeAll { $0.id == tab.id }
        to.tabs.append(tab)
        #expect(try listed(store, tab).id == second.id)
        let old = try ask(.list, store, tab, args: ["session": .string(first.id.uuidString)])
        #expect(old.status == .invalid)
    }

    @Test func aWatchingTabAnswersNothing() throws {
        let tab = remoteTab(connection: .live(.observer))
        let store = makeStore([session([PaneRuntime(tabs: [tab])])])
        for policy in RemoteProgramRequestPolicy.allCases {
            for verb in ChannelVerb.allCases {
                #expect(answerData(try ChannelFixture.body(verb, args: ChannelFixture.fullArgs(verb)), store, tab, policy: policy) == nil)
            }
        }
    }

    @Test(arguments: [
        RemoteConnectionState.connecting, .reconnecting(attempt: 1), .unreachable, .stopped(.gone), .ended(exitCode: 0),
    ])
    func aTabThatIsNotLiveAnswersNothing(_ connection: RemoteConnectionState) {
        let tab = remoteTab(connection: connection)
        let store = makeStore([session([PaneRuntime(tabs: [tab])])])
        #expect(answerData(ChannelFixture.body(verb: "id"), store, tab) == nil)
        #expect(answerData(Data("junk".utf8), store, tab) == nil)
    }

    @Test func aLocalOrClosedTabAnswersNothing() {
        let local = localTab()
        let closed = remoteTab()
        let store = makeStore([session([PaneRuntime(tabs: [local])])])
        #expect(answerData(ChannelFixture.body(verb: "id"), store, local) == nil)
        #expect(answerData(ChannelFixture.body(verb: "id"), store, closed) == nil)
    }

    // MARK: - Ids

    @Test func anIDFromAnotherSessionIsInvalid() throws {
        let tab = remoteTab()
        let other = session([PaneRuntime(tabs: [localTab()])], title: "HIDDEN-SESSION", pinned: true)
        let store = makeStore([session([PaneRuntime(tabs: [tab])]), other])
        for verb in [ChannelVerb.list, .sessionInfo] {
            // The fixture's bodies share one request id, so the answers must be equal whole.
            let foreign = try bytes(verb, store, tab, args: ["session": .string(other.id.uuidString)])
            let missing = try bytes(verb, store, tab, args: ["session": .string(UUID().uuidString)])
            #expect(foreign == missing)
            let answer = try ChannelAnswer.decode(foreign)
            #expect(answer.status == .invalid)
            #expect(answer.field == "session")
            #expect(answer.result == nil)
        }
    }

    @Test func itsOwnSessionIDIsAccepted() throws {
        let tab = remoteTab()
        let mine = session([PaneRuntime(tabs: [tab])])
        let store = makeStore([mine])
        for verb in [ChannelVerb.list, .sessionInfo] {
            let answer = try ask(verb, store, tab, args: ["session": .string(mine.id.uuidString)])
            #expect(answer.status == .ok)
            #expect(answer.result(as: ChannelSession.self)?.id == mine.id)
        }
    }

    // MARK: - Contents

    @Test func listShowsOnlyTabsOnTheSameServer() throws {
        let tab = remoteTab(title: "deploy")
        let sibling = remoteTab(title: nil, folder: "/srv/site")
        let local = localTab()
        let elsewhere = remoteTab(Self.otherServer, title: "HIDDEN-REMOTE", folder: "/srv/HIDDEN-REMOTE-FOLDER")
        let pane = PaneRuntime(tabs: [local, tab, elsewhere, sibling])
        pane.activeTabID = tab.id
        let store = makeStore([session([pane])])

        for verb in [ChannelVerb.list, .sessionInfo] {
            let listed = try listed(store, tab, verb)
            let shown = try #require(listed.panes.first)
            #expect(shown.tabs == [
                ChannelSession.Tab(id: tab.id, title: "deploy", workingDirectory: "/srv/app", isActive: true),
                ChannelSession.Tab(id: sibling.id, title: "site", workingDirectory: "/srv/site", isActive: false),
            ])
            #expect(shown.otherTabs == 2)
            expectHidden(["HIDDEN", "hidden-server", "PIN-", local.id.uuidString, elsewhere.id.uuidString],
                         in: try bytes(verb, store, tab))
        }
    }

    @Test(arguments: [ChannelVerb.list, .sessionInfo])
    func theCallersFolderIsShownForItsOwnTabWithoutOne(_ verb: ChannelVerb) throws {
        func folders(_ folder: String?) throws -> [String?] {
            let (tab, other) = (remoteTab(folder: folder), remoteTab(folder: nil))
            let store = makeStore([session([PaneRuntime(tabs: [tab, other])])])
            let body = try ChannelRequest(verb: verb.rawValue, callerFolder: "/srv/caller").encoded()
            let answer = try ChannelAnswer.decode(try #require(answerData(body, store, tab)))
            return try #require(answer.result(as: ChannelSession.self)).panes[0].tabs.map(\.workingDirectory)
        }
        #expect(try folders(nil) == ["/srv/caller", nil])
        #expect(try folders("/srv/app") == ["/srv/app", nil])
    }

    @Test func aServerWithTheSameNameButAnotherPinIsHidden() throws {
        let tab = remoteTab()
        let twin = remoteTab(RemoteServerRef(pin: "PIN-TWIN", name: Self.server.name), title: "HIDDEN-TWIN")
        let store = makeStore([session([PaneRuntime(tabs: [tab, twin])])])
        let pane = try #require(try listed(store, tab).panes.first)
        #expect(pane.tabs.map(\.id) == [tab.id])
        #expect(pane.otherTabs == 1)
        expectHidden(["HIDDEN", twin.id.uuidString], in: try bytes(.list, store, tab))
    }

    @Test func anActiveHiddenTabIsNotNamed() throws {
        let tab = remoteTab()
        let local = localTab()
        let pane = PaneRuntime(tabs: [tab, local])
        pane.activeTabID = local.id
        let store = makeStore([session([pane])])
        #expect(try listed(store, tab).panes.first?.tabs.map(\.isActive) == [false])
        expectHidden([local.id.uuidString], in: try bytes(.list, store, tab))
    }

    @Test func viewAndHiddenPanesAreListedWithoutPlaceholderTabs() throws {
        let tab = remoteTab()
        let view = viewPane()
        let hidden = PaneRuntime(tabs: [localTab()])
        hidden.isHidden = true
        let pane = PaneRuntime(tabs: [tab])
        let store = makeStore([session([pane, view, hidden])])
        let panes = try listed(store, tab).panes
        #expect(panes.map(\.id) == [pane.id, view.id, hidden.id])
        #expect(panes.map(\.kind) == ["terminal", "git-status", "terminal"])
        #expect(panes.map(\.isHidden) == [false, false, true])
        #expect(panes.map(\.otherTabs) == [0, 0, 1])
        #expect(panes.map(\.tabs.count) == [1, 0, 0])
        expectHidden(["HIDDEN", view.tabs[0].id.uuidString], in: try bytes(.list, store, tab))
    }

    /// A Project that opens on `server`, or on this Mac.
    private func project(in store: AppStateStore, linkedTo session: SessionRuntime, on server: RemoteServerRef? = Self.server) throws -> Project {
        var project = Project(name: "Family Help Desk", rootPath: "/Users/me/HIDDEN-ROOT", color: .teal,
                              layout: ProjectLayout(root: .pane(.terminal(tabs: [ProjectTab()]))))
        project.symbol = .hammer
        project.remote = server.map { ProjectRemote(serverKeyHash: $0.pin, serverName: $0.name, rootPath: "~/HIDDEN-REMOTE-ROOT") }
        project.opensOn = server == nil ? .thisMac : .remote
        try store.projectStore.upsert(project)
        store.windows[0].applyProjectIdentity(project, to: session)
        return project
    }

    @Test func sessionInfoGivesNameColorSymbolAndProject() throws {
        let tab = remoteTab()
        let mine = session([PaneRuntime(tabs: [tab])])
        let store = makeStore([mine])
        _ = try project(in: store, linkedTo: mine)
        for verb in [ChannelVerb.sessionInfo, .list] {
            let info = try listed(store, tab, verb)
            #expect(info.name == "Family Help Desk")
            #expect(info.color == "teal")
            #expect(info.symbol == "hammer")
            #expect(info.project == "Family Help Desk")
        }
    }

    @Test func aProjectOnItsOwnServerIsNamed() throws {
        let tab = remoteTab()
        let mine = session([PaneRuntime(tabs: [localTab(), tab])])
        let store = makeStore([mine])
        _ = try project(in: store, linkedTo: mine)
        #expect(try listed(store, tab).project == "Family Help Desk")
        #expect(try listed(store, tab).name == "Family Help Desk")
    }

    /// Every answer about the Session is the one for a Session without a Project.
    private func expectWithheld(_ store: AppStateStore, _ tab: TabRuntime) throws {
        for verb in [ChannelVerb.list, .sessionInfo] {
            let info = try listed(store, tab, verb)
            #expect(info.name == "Session")
            #expect(info.color == nil && info.symbol == nil && info.project == nil)
            expectHidden(["Family Help Desk", "teal", "hammer", "HIDDEN"], in: try bytes(verb, store, tab))
        }
    }

    @Test func aProjectOnThisMacIsWithheld() throws {
        let tab = remoteTab()
        let mine = session([PaneRuntime(tabs: [localTab(), tab])])
        let store = makeStore([mine])
        _ = try project(in: store, linkedTo: mine, on: nil)
        try expectWithheld(store, tab)
        // Nothing tells whether the name is the user's own, so theirs is withheld too.
        store.windows[0].renameSession(id: mine.id, to: "HIDDEN-OWN-NAME")
        try expectWithheld(store, tab)
    }

    @Test func aProjectOnAnotherServerIsWithheld() throws {
        let tab = remoteTab()
        let theirs = remoteTab(Self.otherServer)
        let mine = session([PaneRuntime(tabs: [theirs, tab])])
        let store = makeStore([mine])
        _ = try project(in: store, linkedTo: mine, on: Self.otherServer)
        try expectWithheld(store, tab)
        #expect(try listed(store, theirs).name == "Family Help Desk")
    }

    /// The server is saved, but the Project is set to open on this Mac.
    @Test func aProjectThatOnlyRemembersTheServerIsWithheld() throws {
        let tab = remoteTab()
        let mine = session([PaneRuntime(tabs: [localTab(), tab])])
        let store = makeStore([mine])
        var project = try project(in: store, linkedTo: mine)
        project.opensOn = .thisMac
        try store.projectStore.upsert(project)
        try expectWithheld(store, tab)
    }

    @Test func aOneOffServerIsNamed() throws {
        let tab = remoteTab()
        let mine = session([PaneRuntime(tabs: [tab])])
        let store = makeStore([mine])
        _ = try project(in: store, linkedTo: mine, on: nil)
        mine.remoteOverride = ProjectRemote(serverKeyHash: Self.server.pin, serverName: Self.server.name, rootPath: "~")
        #expect(try listed(store, tab).project == "Family Help Desk")
        mine.remoteOverride = ProjectRemote(serverKeyHash: Self.otherServer.pin, serverName: Self.otherServer.name, rootPath: "~")
        try expectWithheld(store, tab)
    }

    @Test func aFormerProjectsLookIsWithheldUntilTheUserSetsIt() throws {
        let tab = remoteTab()
        let mine = session([PaneRuntime(tabs: [tab])])
        let store = makeStore([mine])
        _ = try project(in: store, linkedTo: mine)
        mine.unlinkProject()
        try #require(mine.titleOverride && mine.colorOverride)
        try expectWithheld(store, tab)
        store.renameSession(id: mine.id, to: "Help Desk")
        #expect(try listed(store, tab).name == "Help Desk")
        #expect(try listed(store, tab).color == nil)
        // The same color again is the user's choice too.
        store.windows[0].setSessionColor(id: mine.id, to: mine.colorIndex)
        #expect(try listed(store, tab).color == "teal")
        #expect(store.windows[0].setSessionSymbol(id: mine.id, to: "sailboat"))
        #expect(try listed(store, tab).symbol == "sailboat")
    }

    /// `changed` false would tell the program that it guessed right.
    @Test func aWithheldNameTellsNothingAlthoughItIsEqual() throws {
        let fixture = ProgramChangeFixture()
        let tab = fixture.remoteTab()
        let mine = fixture.session([fixture.localTab(), tab], title: "Family Help Desk")
        let store = fixture.store([mine])
        var project = try project(in: store, linkedTo: mine, on: nil)
        for (verb, args) in [(ChannelVerb.sessionRename, ["name": ChannelJSON.string("Family Help Desk")]),
                             (.sessionRename, ["name": .string("Another")]), (.sessionSet, ["color": .string("teal")])] {
            #expect(try fixture.answer(verb, args, from: tab, to: store).result(as: ChannelSessionEdit.self)?.changed == true, "\(args)")
        }

        // The Project's own server knows the name.
        let server = ProgramChangeFixture.server
        project.remote = ProjectRemote(serverKeyHash: server.pin, serverName: server.name, rootPath: "~")
        project.opensOn = .remote
        try store.projectStore.upsert(project)
        #expect(try fixture.answer(.sessionRename, ["name": .string("Another")], from: tab, to: store)
            .result(as: ChannelSessionEdit.self)?.changed == false)
    }

    @Test func aColorAndSymbolTheUserPickedAreGiven() throws {
        let tab = remoteTab()
        let mine = session([PaneRuntime(tabs: [tab])])
        let store = makeStore([mine])
        store.windows[0].setSessionColor(id: mine.id, to: SessionColor.teal.rawValue)
        #expect(try listed(store, tab).color == "teal")
        #expect(try listed(store, tab).symbol == nil)
        #expect(store.windows[0].setSessionSymbol(id: mine.id, to: "sailboat"))
        for verb in [ChannelVerb.list, .sessionInfo] {
            let info = try listed(store, tab, verb)
            #expect(info.color == "teal")
            #expect(info.symbol == "sailboat")
            #expect(info.name == "Session")
            #expect(info.project == nil)
        }

        store.windows[0].resetSessionColor(id: mine.id)
        #expect(mine.colorIndex == SessionColor.teal.rawValue)
        #expect(try listed(store, tab).color == nil)
    }

    @Test func anAutomaticColorAndSymbolAreWithheld() throws {
        let tab = remoteTab()
        let mine = session([PaneRuntime(tabs: [tab])])
        let store = makeStore([mine])
        mine.colorIndex = SessionColor.teal.rawValue
        mine.sessionSymbolName = "sailboat"
        try #require(AppStateStore.drawnSymbolName(of: mine) == "sailboat")
        for verb in [ChannelVerb.list, .sessionInfo] {
            #expect(try listed(store, tab, verb).color == nil)
            #expect(try listed(store, tab, verb).symbol == nil)
            expectHidden(["teal", "sailboat"], in: try bytes(verb, store, tab))
        }
    }

    /// The server picks the folder its terminal reports, and Batty looks that path up on this Mac
    /// for the Session's name and look. No answer may show what it found.
    @Test func aReportedFolderTellsNothingAboutThisMac() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("batty-probe-\(UUID().uuidString)")
        let real = root.appendingPathComponent("HIDDEN-PACKAGE")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("// swift-tools-version: 6.0\nimport PackageDescription\nlet package = Package(name: \"HIDDEN-PACKAGE\")\n".utf8)
            .write(to: real.appendingPathComponent("Package.swift"))

        let missing = "/Users/me/none/missing"
        let named = "/Users/me/none/named"
        let colored = "/Users/me/none/colored"
        let symboled = "/Users/me/none/symboled"
        nameCache.record(path: named, name: "HIDDEN-NAME")
        nameCache.recordColor(path: colored, colorIndex: SessionColor.teal.rawValue)
        nameCache.recordSymbol(path: symboled, symbolName: "sailboat")

        // A local first Tab takes this Mac's names and looks for its folder. The remote Tab beside it must not learn them.
        let first = localTab()
        let tab = remoteTab(title: "deploy")
        let mine = session([PaneRuntime(tabs: [first, tab])])
        let store = makeStore([mine])
        func answers(afterReporting path: String, on reporter: TabRuntime) async throws -> [Data] {
            await store.applyReportedWorkingDirectory(path, to: reporter)?.value
            // The remote Tab's own folder is the server's to know, so it is held the same.
            tab.workingDirectory = "/srv/app"
            return [try bytes(.list, store, tab), try bytes(.sessionInfo, store, tab)]
        }

        // Each `require` shows that the probe did reach this Mac's own state.
        let baseline = try await answers(afterReporting: missing, on: first)
        try #require(AppStateStore.isDefaultSessionTitle(mine.title))
        let plainColor = mine.colorIndex
        try #require(plainColor != SessionColor.teal.rawValue)

        #expect(try await answers(afterReporting: real.path, on: first) == baseline, "a project folder")
        try #require(mine.title == "HIDDEN-PACKAGE")
        #expect(try await answers(afterReporting: named, on: first) == baseline, "a remembered name")
        try #require(mine.title == "HIDDEN-NAME")
        #expect(try await answers(afterReporting: symboled, on: first) == baseline, "a remembered symbol")
        try #require(mine.sessionSymbolName == "sailboat")
        #expect(try await answers(afterReporting: colored, on: first) == baseline, "a remembered color")
        try #require(mine.colorIndex == SessionColor.teal.rawValue)
        #expect(try await answers(afterReporting: missing, on: first) == baseline, "a missing folder again")

        // The server's own reports reach none of it.
        let alone = remoteTab(title: "deploy")
        let theirs = session([PaneRuntime(tabs: [alone])])
        let remoteStore = makeStore([theirs])
        let color = theirs.colorIndex
        try #require(color != SessionColor.teal.rawValue)
        for path in [missing, real.path, named, symboled, colored] {
            remoteStore.applyReportedWorkingDirectory(path, to: alone)
            #expect(theirs.title == "Session 1", "\(path)")
            #expect(theirs.colorIndex == color, "\(path)")
            #expect(theirs.sessionSymbolName == nil, "\(path)")
        }
    }

    @Test func aDeletedProjectIsLeftOut() throws {
        let tab = remoteTab()
        let mine = session([PaneRuntime(tabs: [tab])])
        let store = makeStore([mine])
        let project = try project(in: store, linkedTo: mine)
        try store.projectStore.delete(id: project.id)
        #expect(mine.projectID == project.id)
        #expect(try listed(store, tab, .sessionInfo).project == nil)
    }

    @Test func noPathOnThisMacAppears() throws {
        let tab = remoteTab()
        let mine = session([PaneRuntime(tabs: [localTab(), tab])])
        let store = makeStore([mine])
        _ = try project(in: store, linkedTo: mine)
        mine.setBackgroundOverride(TerminalBackgroundSettings(imagePath: "/Users/me/HIDDEN-PICTURE.png", terminalOpacity: 0.4))
        #expect(store.setReminder(.after(minutes: 30), note: "HIDDEN-NOTE", forSessionID: mine.id) != nil)
        for verb in AppStateStore.programRequestVerbs {
            expectHidden(["HIDDEN", "/Users", NSHomeDirectory(), "PIN-"], in: try bytes(verb, store, tab))
        }
    }

    @Test func anAutomaticNameFromALocalFolderIsWithheld() throws {
        let tab = remoteTab()
        let local = localTab()
        let pane = PaneRuntime(tabs: [local, tab])
        let store = makeStore([session([pane], title: "HIDDEN-FOLDER")])
        #expect(try listed(store, tab).name == "Session")
        expectHidden(["HIDDEN"], in: try bytes(.sessionInfo, store, tab))

        pane.activeTabID = tab.id
        pane.tabs.removeAll { $0.id == local.id }
        #expect(try listed(store, tab).name == "Session")
        expectHidden(["HIDDEN"], in: try bytes(.sessionInfo, store, tab))
    }

    @Test func aChosenNameIsShown() throws {
        let tab = remoteTab()
        let store = makeStore([session([PaneRuntime(tabs: [localTab(), tab])], title: "Help Desk", pinned: true)])
        #expect(try listed(store, tab).name == "Help Desk")
    }

    @Test func anAutomaticNameThatMatchesAVisibleTabIsWithheld() throws {
        let tab = remoteTab(title: "deploy", folder: "/srv/app")
        for title in ["app", "deploy", "srv"] {
            #expect(try listed(makeStore([session([PaneRuntime(tabs: [tab])], title: title)]), tab).name == "Session", "\(title)")
        }
    }

    @Test func theDefaultNameIsWithheld() throws {
        let tab = remoteTab()
        #expect(try listed(makeStore([session([PaneRuntime(tabs: [tab])], title: "Session 7")]), tab).name == "Session")
    }

    @Test func aRenamedSessionIsNamedUntilItsNameIsCleared() throws {
        let tab = remoteTab()
        let mine = session([PaneRuntime(tabs: [tab])])
        let store = makeStore([mine])
        store.windows[0].renameSession(id: mine.id, to: "Help Desk")
        #expect(try listed(store, tab).name == "Help Desk")
        store.windows[0].clearSessionName(id: mine.id)
        #expect(try listed(store, tab).name == "Session")
    }

    /// The AI name is made by reading the folder of that path on this Mac, and the server picks the path.
    @Test func anAINameMadeOnThisMacIsWithheld() throws {
        let tab = remoteTab(folder: "/srv/app")
        tab.aiSuggestedName = "HIDDEN-AI-NAME"
        #expect(TabTitleFormatter.chipTitle(for: tab) == "HIDDEN-AI-NAME")
        let store = makeStore([session([PaneRuntime(tabs: [tab])], title: "HIDDEN-AI-NAME")])
        let shown = try listed(store, tab)
        #expect(shown.name == "Session")
        #expect(shown.panes.first?.tabs.first?.title == "app")
        expectHidden(["HIDDEN"], in: try bytes(.list, store, tab))
    }

    @Test func idGivesTheTabsIDsAndTheServersName() throws {
        let tab = remoteTab()
        let pane = PaneRuntime(tabs: [localTab(), tab])
        let mine = session([PaneRuntime(tabs: [localTab()]), pane])
        let store = makeStore([mine])
        let answer = try ask(.id, store, tab)
        #expect(answer.result(as: ChannelIdentity.self)
            == ChannelIdentity(sessionID: mine.id, paneID: pane.id, tabID: tab.id, server: "cameron"))
        #expect(answer.id == ChannelFixture.id)
        #expect(answer.mac == Self.mac)
        #expect(answer.app == RemoteTerminalBridge.appName)
        #expect(answer.app?.hasPrefix("Batty/") == true)
    }

    // MARK: - Policy and refusals

    /// `project.list` is answered only for a server that this Mac knows.
    private func pairServer(in store: AppStateStore) {
        let directory = RemoteServerDirectory(
            calls: FakeGatewayCalls(), awaitConnected: { .disabled }, gateOn: { true }, localHostName: "x", defaults: testDefaults.defaults, localKeyHashes: { [] })
        directory.replace(with: [GatewayPairedServer(
            pin: Self.server.pin, name: Self.server.name, pairedAt: .distantPast, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil, shortName: nil)])
        store.remoteServerDirectory = directory
    }

    @Test func helloListsExactlyTheVerbsThatAreAnswered() throws {
        let tab = remoteTab()
        let store = makeStore([session([PaneRuntime(tabs: [tab])])])
        pairServer(in: store)
        let hello = try #require(try ask(.hello, store, tab).result(as: ChannelHello.self))
        #expect(hello.verbs.map(\.verb) == [
            "hello", "id", "list", "session.info", "notify", "project.create", "project.edit", "project.list", "project.open", "session.rename", "session.set", "tab.rename", "background.apply", "background.list",
            "session.remind", "reminder.list", "reminder.cancel", "session.mute", "session.unmute", "terminal.show", "tab.new", "session.new", "pane.close", "pane.split",
            "pane.focus", "tab.focus", "session.focus", "pane.hide", "pane.show", "bell.list", "bell.clear", "bell.jump", "tab.close", "session.close",
        ])
        #expect(hello.verbs.allSatisfy { !$0.asks })
        for verb in ChannelVerb.allCases {
            var args = ChannelFixture.fullArgs(verb)
            args["session"] = nil
            args["tab"] = nil
            let status = try ask(verb, store, tab, args: args).status
            #expect(status == (hello.verbs.contains { $0.verb == verb.rawValue } && verb.kind == .tell ? .ok : .unsupported), "\(verb)")
        }
    }

    @Test func neverAnswersOffToEverything() throws {
        let tab = remoteTab()
        let store = makeStore([session([PaneRuntime(tabs: [tab])])])
        var bodies = [
            Data("junk".utf8),
            ChannelFixture.body(verb: "window.close"),
            ChannelFixture.body(verb: "list", args: #"{"path":"/x"}"#),
            ChannelFixture.body(verb: "list", args: #"{"session":"\#(UUID())"}"#),
        ]
        for verb in ChannelVerb.allCases { bodies.append(try ChannelFixture.body(verb, args: ChannelFixture.fullArgs(verb))) }
        for (index, body) in bodies.enumerated() {
            let data = try #require(answerData(body, store, tab, policy: .never))
            #expect(try ChannelAnswer.decode(data) == ChannelAnswer(id: index == 0 ? nil : ChannelFixture.id, status: .off))
        }
    }

    /// They all go through `receiveProgramRequest`.
    @Test func aVerbThatChangesOrShowsIsUnsupportedHere() throws {
        let tab = remoteTab()
        let store = makeStore([session([PaneRuntime(tabs: [tab])])])
        let mine = store.windows[0].sessions[0]
        let (title, color) = (mine.title, mine.colorIndex)
        for verb in ChannelVerb.allCases.filter({ $0.kind != .tell }) {
            var args = ChannelFixture.fullArgs(verb)
            args["tab"] = nil
            args["session"] = nil
            let answer = try ask(verb, store, tab, args: args)
            #expect(answer.status == .unsupported)
            #expect(answer.result == nil)
        }
        #expect(store.projectStore.projects.isEmpty)
        #expect(store.bellFeed.entries.isEmpty)
        #expect(mine.title == title && mine.colorIndex == color && mine.themeOverride == nil && mine.sessionSymbolName == nil)
        #expect(tab.titleOverride == nil)
    }

    @Test func aRefusalKeepsItsIDAndField() throws {
        let tab = remoteTab()
        let store = makeStore([session([PaneRuntime(tabs: [tab])])])
        func answer(_ body: Data) throws -> ChannelAnswer {
            try ChannelAnswer.decode(try #require(answerData(body, store, tab)))
        }
        let app = RemoteTerminalBridge.appName
        #expect(try answer(ChannelFixture.body(verb: "list", args: #"{"path":"/x"}"#))
            == ChannelAnswer(id: ChannelFixture.id, status: .invalid, field: "path", app: app, mac: Self.mac))
        #expect(try answer(ChannelFixture.body(verb: "window.close"))
            == ChannelAnswer(id: ChannelFixture.id, status: .unsupported, app: app, mac: Self.mac))
        #expect(try answer(Data("junk".utf8))
            == ChannelAnswer(id: nil, status: .invalid, field: "body", app: app, mac: Self.mac))
    }

    @Test func ignoredNamesComeBack() throws {
        let tab = remoteTab()
        let store = makeStore([session([PaneRuntime(tabs: [tab])])])
        #expect(try ask(.id, store, tab, args: ["verbose": .bool(true)]).ignored == ["verbose"])
        #expect(try ask(.id, store, tab).ignored == nil)
    }

    // MARK: - Size and observation

    @Test func anAnswerWith50TabsFits() throws {
        let longTitle = String(repeating: "\u{1F600}", count: 200)
        let tabs = (0..<50).map { remoteTab(title: "\($0) " + longTitle, folder: "/srv/\($0)/" + String(repeating: "x", count: 300)) }
        let tab = tabs[49]
        let store = makeStore([session([PaneRuntime(tabs: tabs)])])
        for verb in [ChannelVerb.list, .sessionInfo] {
            #expect(try bytes(verb, store, tab).count <= ChannelLimits.maxBytes)
            let shown = try listed(store, tab, verb)
            #expect(shown.trimmed == true)
            let ids = shown.panes.flatMap(\.tabs).map(\.id)
            #expect(ids.contains(tab.id))
            #expect(ids.count + (shown.omittedTabs ?? 0) == 50)
        }
    }

    @Test func anAnswerThatCannotFitIsFailed() throws {
        let tab = remoteTab()
        let panes = [PaneRuntime(tabs: [tab])] + (0..<200).map { _ in viewPane() }
        let store = makeStore([session(panes)])
        let answer = try ask(.list, store, tab)
        #expect(answer.status == .failed)
        #expect(answer.id == ChannelFixture.id)
        #expect(answer.result == nil)
    }

    /// These two are meant to write: `RemoteProgramNotifyTests`, `ProgramCloseTests`.
    @Test(arguments: AppStateStore.programRequestVerbs.filter { $0.kind == .tell && $0 != .notify && $0 != .paneClose })
    func answeringWritesNoObservedState(_ verb: ChannelVerb) throws {
        let tab = remoteTab()
        let mine = session([PaneRuntime(tabs: [localTab(), tab]), viewPane()])
        let other = session([PaneRuntime(tabs: [localTab()])], title: "Session 2")
        let store = makeStore([mine, other])
        _ = try project(in: store, linkedTo: mine)
        store.windows[0].selectedSessionID = other.id
        pairServer(in: store)

        let flag = RequestWriteFlag()
        withObservationTracking {
            _ = store.projectStore.projects
            _ = store.bellFeed.entries
            for window in store.windows {
                _ = window.selectedSessionID
                for session in window.sessions {
                    _ = (session.title, session.titleOverride, session.colorIndex, session.isSelected, session.projectID)
                    _ = (session.projectSymbol, session.sessionSymbolName, session.reminder, session.unseenBellCount)
                    _ = (session.tree.focusedPaneID, session.tree.root)
                    for pane in session.tree.allPanes {
                        _ = (pane.tabs, pane.activeTabID, pane.isHidden, pane.unseenBellCount)
                        for tab in pane.tabs {
                            _ = (tab.titleOverride, tab.workingDirectory, tab.terminalTitle, tab.aiSuggestedName, tab.bellCount)
                            _ = (tab.remote?.connection, tab.remote?.metadata, tab.remote?.server, tab.remote?.pendingLinkOffer)
                        }
                    }
                }
            }
        } onChange: { flag.fired = true }

        #expect(try ask(verb, store, tab).status == .ok)
        #expect(!flag.fired)
        // The tracking does see a write.
        mine.title = "Renamed"
        #expect(flag.fired)
    }
}
