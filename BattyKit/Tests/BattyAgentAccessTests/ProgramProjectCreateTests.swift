// ProgramProjectCreateTests.swift

@testable import BattyChannelCore
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import Testing

/// `project.create` from a program in a remote terminal: saved at once, or not at all.
@MainActor
struct ProgramProjectCreateTests {
    private static let look: [String: ChannelJSON] = [
        "name": .string("FamilyHelpDesk"), "color": .string("orange"), "symbol": .string("server"),
    ]
    private static let blue: [String: ChannelJSON] = ["background-set": .string("abstract"), "background-image": .string("blue waves")]
    private static let onServer: [String: ChannelJSON] = [
        "remote": .string("cameron"), "remote-root": .string("/srv/app"), "opens-on": .string("remote"),
    ]
    private static let unclear = "the folder of this Session on cameron isn't known, so nothing was saved; give it with --path, or ask the user to choose Projects > Save Session as Project\u{2026} in Batty"

    @Test func itSavesAtOnceWithoutAnEditor() async throws {
        let p = try ProgramProjectFixture()
        let answer = try await p.answer(.projectCreate, Self.look)
        #expect(answer.status == .ok && answer.answer.message == nil)
        let saved = try #require(p.projects.first)
        #expect(p.projects.count == 1)
        #expect(saved.name == "FamilyHelpDesk" && saved.color == .orange && saved.symbol == .server && !saved.isShared)
        #expect(saved.theme == ThemePair(dark: "Nord", light: "Nord Light"))
        #expect(saved.layout.panes.flatMap(\.tabs).map(\.title) == ["claude"])
        #expect(saved.rootPath == "/srv/HIDDEN-ROOT/app" && saved.hosts == [ProgramChangeFixture.server.pin: ProjectHostUse()])
        #expect(p.store.windows[0].selectedSessionID == p.other.id && p.other.projectID == nil)
        #expect(ProjectStore(fileURL: p.world.projectsFile).projects.map(\.id) == [saved.id])
    }

    @Test func theOpenSessionIsLinkedBeforeTheAnswer() async throws {
        let p = try ProgramProjectFixture()
        let request = try ChannelRequest.validate(try ChannelRequest(
            verb: "project.create", args: Self.look.merging(["from-session": .bool(true)]) { $1 }).encoded())
        let titles = AsyncMailbox<String>()
        p.store.receiveProgramRequest(.success(request), from: p.tab.id, policy: .allow, mac: "Test MacBook") { [mine = p.mine] _ in
            titles.put(mine.title)
        }
        #expect(await titles.next() == "FamilyHelpDesk")
        #expect(p.mine.projectID == p.projects.first?.id && p.mine.projectID != nil)
        #expect(p.mine.colorIndex == SessionColor.orange.rawValue && p.mine.projectSymbol == .server)
    }

    /// The other Project's id, folder and state are for a local `batty` only.
    @Test func aTakenNameSavesNothingAndNamesNothingElse() async throws {
        let p = try ProgramProjectFixture()
        let taken = try p.link([], name: "familyHELPdesk")
        let stored = p.storedBytes
        let answer = try await p.answer(.projectCreate, Self.look)
        #expect(answer.status == .failed && answer.answer.result == nil)
        #expect(answer.answer.message == "a Project with that name exists; nothing was saved")
        #expect(p.projects == [taken] && p.storedBytes == stored && p.mine.projectID == nil && p.mine.title == "Client work")
        for hidden in ["HELPdesk", taken.id.uuidString, "/"] { #expect(!p.text().replacing("Batty/", with: "").contains(hidden), "\(hidden)") }
    }

    @Test func aPictureThatCannotBeHadSavesNothing() async throws {
        let p = try ProgramProjectFixture()
        try await p.world.loadBuiltInPictures(into: p.store.backgroundImages.hosted, downloading: ["Blue Waves"])
        p.world.catalogFetcher.set(.failure(.unreachable), for: ProgramProjectFixture.orbitURL)
        let failed = try await p.answer(.projectCreate, ProgramProjectFixture.orbit)
        #expect(failed.status == .failed && failed.answer.message == AppStateStore.projectPictureNotLoaded)

        // It is here, but it can't be copied into the Projects folder.
        try Data("not a folder".utf8).write(to: p.world.projectFolder)
        let uncopied = try await p.answer(.projectCreate, Self.blue)
        #expect(uncopied.status == .failed && uncopied.answer.message == AppStateStore.projectPictureNotLoaded)
        #expect(p.projects.isEmpty && p.storedBytes == nil && p.mine.projectID == nil)
    }

    /// A program's request never fetches the catalog, and only Batty's own names count.
    @Test func anUnknownPictureIsRefusedBeforeAnyDownload() async throws {
        let p = try ProgramProjectFixture()
        let args = ProgramProjectFixture.orbit.merging(["from-session": .bool(true)]) { $1 }
        let notLoaded = try p.f.answer(.projectCreate, args, from: p.tab, to: p.store)
        #expect(notLoaded.status == .failed && notLoaded.message == ChannelBackgroundList.notLoadedNote)
        #expect(p.world.catalogFetcher.requests.isEmpty && !p.store.backgroundImages.hosted.hasBrowsed)

        try await p.world.loadBuiltInPictures(into: p.store.backgroundImages.hosted, downloading: [])
        let fetches = p.world.catalogFetcher.requests.count
        for (field, value) in [("background-set", "My Pictures"), ("background-image", "Pink Waves")] {
            let answer = try p.f.answer(.projectCreate, args.merging([field: .string(value)]) { $1 }, from: p.tab, to: p.store)
            #expect(answer.status == .invalid && answer.field == field && answer.message == nil)
        }
        #expect(p.world.catalogFetcher.requests.count == fetches && p.projects.isEmpty)
    }

    @Test func neverDuringTheDownloadSavesNothing() async throws {
        let p = try ProgramProjectFixture()
        let answer = try await p.whileDownloading(.projectCreate, Self.look) {
            RemoteHostRequestPolicyStore.setProgramPolicy(.never, pin: ProgramChangeFixture.server.pin, defaults: p.store.preferences)
        }
        #expect(answer.status == .declined && answer.result == nil)
        #expect(p.projects.isEmpty && p.storedBytes == nil && p.mine.title == "Client work")
    }

    @Test func neverSavesNothing() throws {
        let p = try ProgramProjectFixture()
        let request = try ChannelRequest.validate(try ChannelRequest(verb: "project.create", args: ["from-session": .bool(true)]).encoded())
        var answers: [ChannelStatus] = []
        p.store.receiveProgramRequest(.success(request), from: p.tab.id, policy: .never) { data in
            if let answer = try? ChannelAnswer.decode(data) { answers.append(answer.status) }
        }
        #expect(answers == [.off] && p.projects.isEmpty)
        #expect(p.store.recentProgramProjectSaves.isEmpty)
    }

    @Test func aWatchingTabSavesNothing() throws {
        let p = try ProgramProjectFixture()
        p.tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .live(.observer)))
        try p.send(.projectCreate, Self.look)
        #expect(p.f.answers.isEmpty && p.projects.isEmpty && p.store.recentProgramProjectSaves.isEmpty)
    }

    @Test func lostControlDuringTheDownloadSavesNothing() async throws {
        let p = try ProgramProjectFixture()
        let answer = try await p.whileDownloading(.projectCreate, Self.look) {
            p.tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .live(.observer)))
        }
        #expect(answer.status == .failed && answer.message == "Batty stopped controlling this terminal meanwhile, so nothing was saved")
        #expect(p.projects.isEmpty && p.storedBytes == nil && p.mine.projectID == nil)
    }

    @Test func theSessionClosingDuringTheDownloadSavesNothing() async throws {
        let p = try ProgramProjectFixture()
        let answer = try await p.whileDownloading(.projectCreate, Self.look) {
            p.store.windows[0].removeSession(id: p.mine.id)
        }
        #expect(answer.status == .failed && answer.result == nil)
        #expect(p.projects.isEmpty && p.storedBytes == nil)
    }

    private static let oneLeftOut = "1 Tab of this Session isn't on cameron, so it was left out, and the Session doesn't belong to the new Project"
    private static let twoLeftOut = "2 Tabs of this Session aren't on cameron, so they were left out, and the Session doesn't belong to the new Project"

    @Test func aMixedSessionIsSavedWithoutItsOtherTabs() async throws {
        let withServer: [String: ChannelJSON] = ["remote": .string("cameron"), "remote-root": .string("/srv/app")]
        for isLocal in [true, false] {
            for (args, folder) in [(Self.look, "/srv/HIDDEN-ROOT/app"), (withServer, "/srv/app"), (Self.onServer, "/srv/app")] {
                let p = try ProgramProjectFixture(beside: { [isLocal ? $0.localTab() : $0.remoteTab(ProgramChangeFixture.otherServer)] })
                let answer = try await p.answer(.projectCreate, args)
                let ignored = args["remote"] == nil ? [] : ["a Project doesn't store where it opens"]
                #expect(answer.status == .ok && answer.project?.warnings == [Self.oneLeftOut] + ignored)
                let saved = try #require(p.projects.first)
                #expect(p.projects.count == 1 && saved.layout.panes.map { $0.tabs.map(\.title) } == [["claude"]])
                #expect(saved.rootPath == folder && saved.hosts == [ProgramChangeFixture.server.pin: ProjectHostUse()])
                #expect(p.mine.projectID == nil)
            }
        }
    }

    /// Folder, title, startup command, picture and place of the Tabs before and after the asking one.
    @Test func nothingOfAnotherTabIsSaved() async throws {
        var others: [TabRuntime] = []
        let p = try ProgramProjectFixture(beside: { f in
            others = [f.localTab(folder: "/Users/me/HIDDEN-LOCAL"), f.remoteTab(ProgramChangeFixture.otherServer, title: "HIDDEN other")]
            others[1].applyReportedWorkingDirectory("/srv/HIDDEN-ROOT/HIDDEN-GORDON")
            return others
        })
        let pane = p.mine.tree.root.firstLeafPane
        pane.tabs = [others[0], p.tab, others[1]]
        pane.activeTabID = others[1].id
        others[0].titleOverride = "HIDDEN title"
        let picture = try await p.world.copy()
        for tab in others {
            (tab.projectStartupCommand, tab.startupCommandRecord) = ("deploy --token HIDDEN", .sure)
            tab.setBackgroundOverride(secondBackgroundValue(path: picture))
        }
        let answer = try await p.answer(.projectCreate, Self.look)
        #expect(answer.project?.warnings == [Self.twoLeftOut])
        let saved = try #require(p.projects.first)
        #expect(saved.layout.panes.map(\.tabs.count) == [1] && (saved.layout.panes[0].activeTab ?? 0) == 0 && saved.startupCommands.isEmpty)
        #expect(saved.layout.panes[0].tabs[0].background == nil && saved.layout.panes[0].tabs[0].workingDirectory == ".")
        let stored = String(decoding: try #require(p.storedBytes), as: UTF8.self).replacing("HIDDEN-ROOT", with: "")
        for hidden in ["HIDDEN", "PIN-OTHER", "gordon"] {
            #expect(!stored.contains(hidden), "\(hidden)")
            #expect(!p.text().contains(hidden), "\(hidden)")
        }
    }

    @Test func aPaneWithoutTabsOfTheServerIsLeftOut() async throws {
        let p = try ProgramProjectFixture()
        let local = PaneRuntime(tabs: [p.f.localTab(folder: "/Users/me/HIDDEN-LOCAL")])
        let asking = p.mine.tree.root.firstLeafPane
        asking.isHidden = true
        p.mine.tree.root = .split(id: UUID(), direction: .horizontal, ratio: SplitRatio(0.3), left: .leaf(local), right: .leaf(asking))
        #expect(try await p.answer(.projectCreate, Self.look).project?.warnings == [Self.oneLeftOut])
        let layout = try #require(p.projects.first).layout
        // Its only Pane is hidden in the Session, beside the one that is left out.
        #expect(layout.panes.map { $0.tabs.map(\.title) } == [["claude"]] && layout.panes[0].isHidden == false)
        #expect(layout.splitFractions == nil && (layout.focusedSlot ?? 0) == 0)
        #expect(asking.isHidden && p.mine.tree.allPanes.count == 2)
    }

    /// One of the server stays. None counts as a Tab.
    @Test func aViewOfAnotherComputerIsLeftOut() async throws {
        let p = try ProgramProjectFixture()
        let asking = p.mine.tree.root.firstLeafPane
        let views = [PaneSource.thisMac, .server(ProgramChangeFixture.otherServer), .server(ProgramChangeFixture.server)].map { PaneRuntime(kind: .systemMetrics, source: $0) }
        p.mine.tree.root = views.reduce(SplitTreeNode.leaf(asking)) { .split(id: UUID(), direction: .horizontal, ratio: SplitRatio(0.5), left: $0, right: .leaf($1)) }
        #expect(try await p.answer(.projectCreate, Self.look).project?.warnings == ["2 views of this Session don't read cameron, so they were left out"])
        #expect(p.projects.first?.layout.panes.map(\.kind) == [.terminal, .systemMetrics])
        #expect(p.mine.projectID == p.projects.first?.id)
    }

    /// One remote Tab in a Session of a Project on this Mac. If the server could take the Session
    /// over, the user's next Tab would open there. Its name, color and symbol are withheld from the
    /// server, which could read them in `project.list`.
    @Test func aSessionOfALocalProjectIsNotTakenOver() async throws {
        let p = try ProgramProjectFixture(beside: { [$0.localTab(folder: "/Users/me/HIDDEN-LOCAL")] })
        let own = try p.link([p.mine])
        p.tab.projectStartupCommand = "deploy --token HIDDEN"
        p.tab.startupCommandRecord = .sure
        #expect(try await p.answer(.projectCreate, [:]).project?.warnings == [Self.oneLeftOut])
        #expect(p.mine.projectID == own.id && p.mine.remoteHome == nil && p.mine.title == "Help Desk")
        #expect(p.store.projectStore.project(id: own.id) == own)
        let saved = try #require(p.projects.first { $0.id != own.id })
        #expect(saved.name == "app" && saved.color == .blue && saved.symbol == .folder && saved.startupCommands.isEmpty)
    }

    @Test func theOpenSessionIsUnchangedWhenItIsMixed() async throws {
        let p = try ProgramProjectFixture(beside: { [$0.localTab()] })
        let tabs = p.mine.tree.allPanes.flatMap(\.tabs).map(\.id)
        let color = p.mine.colorIndex
        #expect(try await p.answer(.projectCreate, Self.look.merging(["theme": .string("Dracula")]) { $1 }).status == .ok)
        #expect(p.mine.title == "Client work" && p.mine.colorIndex == color && p.mine.projectID == nil && p.mine.remoteHome == nil)
        #expect(p.mine.themeOverride == ThemePair(dark: "Nord", light: "Nord Light") && p.mine.projectSymbol == nil)
        #expect(p.mine.tree.allPanes.flatMap(\.tabs).map(\.id) == tabs)
        #expect(p.projects.first?.color == .orange)
    }

    /// This Mac can't tell that a link leads from one path to the other.
    @Test func foldersThatShareOnlyTheRootGiveTheAskingTerminals() async throws {
        let p = try ProgramProjectFixture(folder: "/Volumes/External/HarborDesk", beside: { f in
            let tab = f.remoteTab(title: "linked")
            tab.applyReportedWorkingDirectory("/Users/me/Developer/HarborDesk")
            return [tab]
        }, named: false)
        p.mine.tree.root.firstLeafPane.tabs.reverse()
        let outside = "1 Tab has a folder that isn't in the Project's by its path, so it opens in the Project's folder; --path chooses another one"
        #expect(try await p.answer(.projectCreate, [:]).project?.warnings == [outside])
        let saved = try #require(p.projects.first)
        #expect(saved.rootPath == "/Volumes/External/HarborDesk" && saved.name == "HarborDesk")
        #expect(saved.layout.panes[0].tabs.map(\.workingDirectory) == [".", "."])
        // A folder that the request names is used as it is.
        let named: [String: ChannelJSON] = ["name": .string("All"), "remote-root": .string("/")]
        #expect(try await p.answer(.projectCreate, named).project?.warnings == nil)
        #expect(p.projects.first { $0.name == "All" }?.rootPath == "/")
    }

    /// `session.info` withholds an automatic name, since it can come from files on this Mac.
    @Test func anAutomaticNameIsNotSaved() async throws {
        let p = try ProgramProjectFixture(named: false)
        p.mine.title = "HIDDEN Client"
        #expect(try await p.answer(.projectCreate, [:]).status == .ok)
        #expect(p.projects.first?.name == "app")
    }

    @Test func aFolderThatIsNotKnownSavesNothing() async throws {
        let p = try ProgramProjectFixture(folder: "")
        #expect(try await p.answer(.projectCreate, Self.look).answer.message == Self.unclear)
        #expect(p.projects.isEmpty)
        #expect(try await p.answer(.projectCreate, Self.look.merging(["remote": .string("cameron"), "remote-root": .string("~/Desk")]) { $1 }).status == .ok)
        #expect(p.projects.first?.rootPath == NSHomeDirectory() + "/Desk")
    }

    /// A program that runs without a shell: nothing else says where it is.
    @Test func theCallersFolderIsUsedWhenNothingElseIsKnown() async throws {
        for beside in [[], [ProgramChangeFixture.otherServer]] {
            let p = try ProgramProjectFixture(folder: "", beside: { f in beside.map { f.remoteTab($0) } })
            #expect(try await p.answer(.projectCreate, Self.look, callerFolder: "/Users/me/Developer/Widget").status == .ok)
            let saved = try #require(p.projects.first)
            #expect(saved.rootPath == NSHomeDirectory() + "/Developer/Widget" && saved.hosts.keys.sorted() == [ProgramChangeFixture.server.pin])
            #expect(saved.layout.panes.flatMap(\.tabs).map(\.workingDirectory) == ["."])
        }
    }

    /// The caller can be in another folder than its terminal, so its own comes last.
    @Test func theCallersFolderNeverReplacesAKnownOne() async throws {
        let reported = try ProgramProjectFixture()
        _ = try await reported.answer(.projectCreate, Self.look, callerFolder: "/tmp/elsewhere")
        #expect(reported.projects.first?.rootPath == "/srv/HIDDEN-ROOT/app")
        let listed = try ProgramProjectFixture(folder: "")
        listed.tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .live(.controller), metadata: TerminalMetadata(workingDirectory: "/srv/listed")))
        _ = try await listed.answer(.projectCreate, Self.look, callerFolder: "/tmp/elsewhere")
        #expect(listed.projects.first?.rootPath == "/srv/listed")
    }

    /// Another Tab whose folder isn't known opens in the Project's folder, as before.
    @Test func theCallersFolderIsOnlyTheAskingTabs() async throws {
        let p = try ProgramProjectFixture(folder: "", beside: { f in
            let known = f.remoteTab()
            known.applyReportedWorkingDirectory("/srv/app/api")
            return [known, f.remoteTab()]
        })
        #expect(try await p.answer(.projectCreate, Self.look, callerFolder: "/srv/app/web").status == .ok)
        #expect(p.projects.first?.rootPath == "/srv/app")
        #expect(p.projects.first?.layout.panes[0].tabs.map(\.workingDirectory) == ["web", "api", "."])
    }

    /// It is for one request: another program in the terminal can be elsewhere.
    @Test func theCallersFolderIsNotKept() async throws {
        let p = try ProgramProjectFixture(folder: "")
        _ = try await p.answer(.projectCreate, Self.look, callerFolder: "/srv/app")
        let again = try await p.answer(.projectCreate, ["name": .string("Second")])
        #expect(again.answer.message == Self.unclear && p.projects.count == 1)
        #expect(SessionTerminalHome.remoteFolder(of: p.tab) == nil)
    }

    /// Whether the folder is on this Mac changes nothing, and tells the server nothing.
    @Test func theServersFolderIsNotLookedForOnThisMac() async throws {
        let here = TestTemporaryDirectory.runRoot.appendingPathComponent("batty-program-root-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: here, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: here) }
        let p = try ProgramProjectFixture(folder: here.path)
        #expect(try await p.answer(.projectCreate, Self.look).status == .ok)
        #expect(p.projects.first?.rootPath == here.path && !p.text().contains(here.lastPathComponent))
    }

    @Test func sharedIsSavedAtOnce() async throws {
        let p = try ProgramProjectFixture()
        let answer = try await p.answer(.projectCreate, ["shared": .bool(true)])
        #expect(p.projects.first?.isShared == true && answer.project?.shared == true)
    }

    /// The Session's Project has approved commands. The copy has the commands without the approval,
    /// so Batty shows them before it runs any.
    @Test func startupCommandsAreNeverApproved() async throws {
        let p = try ProgramProjectFixture()
        var old = try p.link([p.mine], openedOnServer: true)
        old.layout = ProjectLayout(root: .pane(ProjectPane(kind: .terminal, tabs: [ProjectTab(title: "claude", startupCommand: "make run")])))
        old.runStartupCommandsOnOpen = true
        old.approvedCommandsHash = old.startupCommandsHash
        try p.store.projectStore.upsert(old)
        (p.tab.projectStartupCommand, p.tab.startupCommandRecord) = ("make run", .sure)
        old = try #require(p.store.projectStore.project(id: old.id))
        try #require(ProjectStartupTrust.decide(old) == .runWithoutPrompt)

        #expect(try await p.answer(.projectCreate, Self.look).status == .ok)
        let saved = try #require(p.projects.first { $0.id != old.id })
        #expect(saved.startupCommands.map(\.command) == ["make run"])
        #expect(saved.approvedCommandsHash == nil && saved.hosts.values.allSatisfy { $0.approvedHash == nil })
        #expect(ProjectStartupTrust.decide(saved) == .prompt)
        #expect(p.store.projectStore.project(id: old.id) == old && p.mine.projectID == saved.id)
    }

    @Test func tooManySavesAreRefused() async throws {
        let p = try ProgramProjectFixture()
        for number in 1...10 { #expect(try await p.answer(.projectCreate, ["name": .string("Desk \(number)")]).status == .ok) }
        let refused = try await p.answer(.projectCreate, ["name": .string("Desk 11")])
        #expect(refused.status == .failed && refused.answer.message == "too many Projects saved from this server; try again in 60 s")
        #expect(p.projects.count == 10)
        // Another kind of change still has room, and another server too.
        #expect(try p.f.answer(.sessionRename, ["name": .string("Renamed")], from: p.tab, to: p.store).status == .ok)
        #expect(p.store.recentProgramProjectSaves.keys.sorted() == [ProgramChangeFixture.server.pin])
        await p.f.clock.advance(by: .seconds(60))
        #expect(try await p.answer(.projectCreate, ["name": .string("Desk 11")]).status == .ok)
    }

    /// A refused save counts, so names can't be tried out quickly.
    @Test func aTakenNameCountsAgainstTheLimit() async throws {
        let p = try ProgramProjectFixture()
        _ = try p.link([], name: "FamilyHelpDesk")
        for _ in 1...10 { #expect(try await p.answer(.projectCreate, Self.look).status == .failed) }
        #expect(try await p.answer(.projectCreate, Self.look).answer.message?.hasPrefix("too many Projects") == true)
    }

    @Test func noLocalPathReachesTheAnswer() async throws {
        let p = try ProgramProjectFixture()
        try await p.world.loadBuiltInPictures(into: p.store.backgroundImages.hosted, downloading: ["Blue Waves"])
        p.store.setSessionThemePair(ThemePair(dark: "HIDDEN Theme", light: nil), for: p.mine)
        #expect(try await p.answer(.projectCreate, Self.look.merging(Self.blue) { $1 }).status == .ok)
        #expect(p.projects.first?.theme?.dark == "HIDDEN Theme")
        for hidden in ["HIDDEN", "/", "warning", NSUserName()] { #expect(!p.text().replacing("Batty/", with: "").contains(hidden), "\(hidden)") }
        // Nor any local error text.
        for kind in [ProjectWriteFailure.Kind.other, .nameTaken, .unclearFolder, .tabsElsewhere, .layoutLoss, .opensElsewhere, .changedMeanwhile, .controlLost] {
            guard case .failed(let why?) = AppStateStore.programOutcome(of: ProjectWriteFailure(kind, "/Users/me/HIDDEN"), server: ProgramChangeFixture.server) else {
                Issue.record("\(kind) has no text")
                continue
            }
            #expect(!why.contains("HIDDEN") && !why.contains("/"), "\(kind)")
        }
    }

    @Test func theAnswerNamesOnlyWhatWasAsked() async throws {
        let p = try ProgramProjectFixture()
        let answer = try await p.answer(.projectCreate, [:])
        #expect(p.projects.first?.name == "Client work")
        #expect(answer.answer.result == .object(["created": .bool(true), "changed": .bool(true), "storedOn": .string("this-mac")]))
    }

    @Test func withoutANameTheServersFolderNamesIt() async throws {
        let p = try ProgramProjectFixture(named: false)
        p.mine.title = "Session 3"
        try await p.answer(.projectCreate, [:])
        #expect(p.projects.first?.name == "app")
    }

    @Test func aPictureIsDownloadedAndSavedAtOnce() async throws {
        for isRelaunched in [false, true] {
            let p = try ProgramProjectFixture()
            try await p.world.loadBuiltInPictures(into: p.store.backgroundImages.hosted, downloading: ["Blue Waves"])
            if isRelaunched { p.store.backgroundImages = p.world.newBackgroundImages(for: p.store) }
            let fetches = p.world.catalogFetcher.requests.count
            let known = try await p.answer(.projectCreate, Self.blue.merging(["name": .string("Blue")]) { $1 })
            #expect(known.project?.background == .init(set: "Abstract", image: "Blue Waves", opacity: 30))
            #expect(p.world.catalogFetcher.requests.count == fetches)

            let fetched = try await p.answer(.projectCreate, ProgramProjectFixture.orbit.merging(["name": .string("Orbit")]) { $1 })
            #expect(fetched.project?.background == .init(set: "Deep Space", image: "Orbit at Sunrise", opacity: 60) && fetched.project?.warnings == nil)
            #expect(p.world.catalogFetcher.requestedURLs.dropFirst(fetches) == [ProgramProjectFixture.orbitURL])
            let saved = try #require(p.projects.first { $0.name == "Orbit" }?.background)
            #expect(saved.imageOpacity == 0.6 && saved.imagePath?.hasPrefix(p.world.projectFolder.path) == true)
            #expect(p.mine.backgroundOverride?.imagePath == saved.imagePath)
        }
    }

    @Test func everyFieldIsSavedAndAnswered() async throws {
        let p = try ProgramProjectFixture()
        let answer = try await p.answer(.projectCreate, [
            "color-hex": .string("a1b2c3"), "symbol-name": .string("envelope.badge"), "theme-dark": .string("dracula"), "terminal-opacity": .int(70),
            "remote": .string("CAMERON"), "remote-root": .string("~/Developer/Desk"), "opens-on": .string("remote"),
            "session": .string(p.mine.id.uuidString),
        ])
        let saved = try #require(p.projects.first)
        #expect(saved.customColorHex == "#A1B2C3" && saved.customSymbolName == "envelope.badge")
        #expect(saved.theme == ThemePair(dark: "Dracula", light: "Nord Light") && saved.background?.terminalOpacity == 0.7)
        #expect(saved.rootPath == NSHomeDirectory() + "/Developer/Desk")
        #expect(answer.answer.result == .object([
            "created": .bool(true), "changed": .bool(true), "storedOn": .string("this-mac"), "colorHex": .string("#A1B2C3"),
            "symbolName": .string("envelope.badge"), "themeDark": .string("Dracula"), "terminalOpacity": .int(70),
            "remoteRoot": .string("~/Developer/Desk"),
            "warnings": .array([.string("a Project doesn't store where it opens")]),
        ]))
    }

    @Test func anUnknownSymbolOrThemeIsSavedWithAWarning() async throws {
        let p = try ProgramProjectFixture()
        let answer = try #require(try await p.answer(.projectCreate, ["symbol-name": .string("no.such.symbol"), "theme": .string("No Such Theme")]).project)
        #expect(p.projects.first?.customSymbolName == "no.such.symbol" && p.projects.first?.theme == ThemePair(dark: "Nord", light: "Nord Light"))
        #expect(answer.symbolName == "no.such.symbol" && answer.themeDark == nil)
        #expect(answer.warnings == [AppStateStore.unknownThemeWarning("theme"), AppStateStore.unknownSymbolWarning("no.such.symbol")])
    }

    /// Another paired server and one that doesn't exist get equal answers.
    @Test func aServerNamedByAnOlderBattyIsIgnoredWithTheWarning() async throws {
        for name in ["gordon", "no-such-server", "https://example.com"] {
            let p = try ProgramProjectFixture()
            let answer = try await p.answer(.projectCreate, ["remote": .string(name)])
            #expect(answer.status == .ok && answer.project?.warnings == ["a Project doesn't store where it opens"])
            #expect(p.projects.count == 1 && p.projects.first?.remote == nil)
        }
    }

    @Test func onlyTheAskingSessionCanBeNamed() throws {
        let p = try ProgramProjectFixture()
        let session = try p.f.answer(.projectCreate, ["from-session": .bool(true), "session": .string(p.other.id.uuidString)], from: p.tab, to: p.store)
        #expect(session.status == .invalid && session.field == "session")
        #expect(p.projects.isEmpty)
    }

    @Test func noBackgroundAndNoThemeLeaveOutTheSessionsOwn() async throws {
        let p = try ProgramProjectFixture()
        p.mine.setBackgroundOverride(secondBackgroundValue(path: nil))
        #expect(try await p.answer(.projectCreate, ["no-background": .bool(true), "no-theme": .bool(true)]).status == .ok)
        let saved = try #require(p.projects.first)
        #expect(saved.background == nil && saved.theme == nil)
    }

    @Test func aSessionOfAProjectMovesToTheNewOne() async throws {
        let p = try ProgramProjectFixture()
        let old = try p.link([p.mine])
        #expect(try await p.answer(.projectCreate, Self.look).project?.created == true)
        #expect(p.projects.count == 2 && p.mine.projectID != old.id && p.mine.title == "FamilyHelpDesk")
        #expect(p.store.projectStore.project(id: old.id) == old)
    }

    /// The server can read the look of the Session's new Project, so nothing of the old one goes into it.
    @Test(arguments: [false, true])
    func theLookOfAProjectOpenedHereIsNotGivenAway(isOpenedThere: Bool) async throws {
        let p = try ProgramProjectFixture()
        let old = try p.link([p.mine], openedOnServer: isOpenedThere)
        p.tab.projectStartupCommand = "make"
        #expect(try await p.answer(.projectCreate, [:]).project?.created == true)
        let made = try #require(p.projects.first { $0.id != old.id })
        #expect(p.mine.projectID == made.id && old.color == .pink && old.symbol == .chip)
        let info = try #require(try p.f.answer(.sessionInfo, [:], from: p.tab, to: p.store).result(as: ChannelSession.self))
        let commands = made.layout.panes.flatMap(\.tabs).map(\.startupCommand)
        if isOpenedThere {
            #expect(made.color == .pink && commands == ["make"])
            #expect(info.color == "pink")
        } else {
            #expect(made.name == "app" && made.color == .blue && made.symbol == .folder && commands == [nil])
            #expect((info.name, info.project) == ("app", "app") && info.color == "blue" && info.symbol == "folder")
        }
        #expect(p.store.projectStore.project(id: old.id) == old)
    }
}
