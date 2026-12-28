// ProgramProjectCreateTests.swift

@testable import BattyChannelCore
@testable import BattyKit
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
    private static let unclear = "not every terminal of this Session is on cameron, or their folder there isn't known, so nothing was saved; ask the user to choose Projects > Save Session as Project\u{2026} in Batty"

    @Test func itSavesAtOnceWithoutAnEditor() async throws {
        let p = try ProgramProjectFixture()
        let answer = try await p.answer(.projectCreate, Self.look)
        #expect(answer.status == .ok && answer.answer.message == nil)
        let saved = try #require(p.projects.first)
        #expect(p.projects.count == 1)
        #expect(saved.name == "FamilyHelpDesk" && saved.color == .orange && saved.symbol == .server && !saved.isShared)
        #expect(saved.theme == ThemePair(dark: "Nord", light: "Nord Light"))
        #expect(saved.layout.panes.flatMap(\.tabs).map(\.title) == ["claude"])
        #expect(saved.remote == ProjectRemote(serverKeyHash: ProgramChangeFixture.server.pin, serverName: "cameron", rootPath: "/srv/HIDDEN-ROOT/app"))
        #expect(saved.opensOn == .remote)
        #expect(p.store.windows[0].selectedSessionID == p.other.id && p.other.projectID == nil)
        #expect(ProjectStore(fileURL: p.world.projectsFile).projects.map(\.id) == [saved.id])
    }

    @Test func theOpenSessionIsLinkedBeforeTheAnswer() async throws {
        let p = try ProgramProjectFixture()
        let request = try ChannelRequest.validate(try ChannelRequest(
            verb: "project.create", args: Self.look.merging(["from-session": .bool(true)]) { $1 }).encoded())
        let titles = AsyncMailbox<String>()
        p.store.receiveProgramRequest(.success(request), from: p.tab.id, policy: .allow, requester: nil, mac: "Test MacBook") { [mine = p.mine] _ in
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
        p.store.receiveProgramRequest(.success(request), from: p.tab.id, policy: .never, requester: nil) { data in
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

    /// Its remote Tabs would open on this Mac, or its other Tabs on the server.
    @Test func aMixedSessionIsRefused() async throws {
        let p = try ProgramProjectFixture(beside: { [$0.localTab()] })
        for args in [Self.look, ["remote": .string("cameron"), "remote-root": .string("/srv/app")], Self.onServer] {
            let answer = try await p.answer(.projectCreate, args)
            #expect(answer.status == .failed && answer.answer.message == Self.unclear)
        }
        let servers = try ProgramProjectFixture(beside: { [$0.remoteTab(ProgramChangeFixture.otherServer)] })
        for args in [Self.look, Self.onServer] {
            #expect(try await servers.answer(.projectCreate, args).answer.message == Self.unclear)
        }
        #expect(p.projects.isEmpty && servers.projects.isEmpty)
    }

    /// One remote Tab in a Session of a Project on this Mac. If the server could take the Session
    /// over, the user's next Tab would open there, and this Mac's startup commands would be in a
    /// Project that opens there.
    @Test func aSessionOfALocalProjectIsNotTakenOver() async throws {
        var local: TabRuntime?
        let p = try ProgramProjectFixture(beside: { f in
            let tab = f.localTab(folder: "/Users/me/HIDDEN-LOCAL")
            local = tab
            return [tab]
        })
        let own = try p.link([p.mine])
        let here = try #require(local)
        (here.projectStartupCommand, here.startupCommandRecord) = ("deploy --token HIDDEN", .sure)
        #expect(try await p.answer(.projectCreate, Self.onServer).answer.message == Self.unclear)
        #expect(p.projects == [own] && p.mine.projectID == own.id && p.mine.remoteHome == nil)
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
        #expect(p.projects.first?.remote?.rootPath == "~/Desk")
    }

    /// The server reports the folder, so it would choose where the Project opens on this Mac.
    @Test func theServersFolderIsNeverTakenForOneOnThisMac() async throws {
        let here = TestTemporaryDirectory.runRoot.appendingPathComponent("batty-program-root-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: here, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: here) }
        let p = try ProgramProjectFixture(folder: here.path)
        #expect(try await p.answer(.projectCreate, Self.look).status == .ok)
        #expect(p.projects.first?.hasLocalFolder == false && p.projects.first?.remote?.rootPath == here.path)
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
        var old = try p.link([p.mine], opensOnServer: true)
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
        #expect(saved.approvedCommandsHash == nil && saved.approvedHereHash == nil)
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
        for kind in [ProjectWriteFailure.Kind.other, .nameTaken, .unclearFolder, .layoutLoss, .opensElsewhere, .changedMeanwhile, .controlLost] {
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
        #expect(saved.remote?.rootPath == "~/Developer/Desk" && saved.opensOn == .remote)
        #expect(answer.answer.result == .object([
            "created": .bool(true), "changed": .bool(true), "storedOn": .string("this-mac"), "colorHex": .string("#A1B2C3"),
            "symbolName": .string("envelope.badge"), "themeDark": .string("Dracula"), "terminalOpacity": .int(70), "remote": .string("cameron"),
            "remoteRoot": .string("~/Developer/Desk"), "opensOn": .string("remote"),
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
    @Test func onlyTheAskingServerAndSessionCanBeNamed() throws {
        let p = try ProgramProjectFixture()
        for name in ["gordon", "no-such-server", "https://example.com"] {
            let answer = try p.f.answer(.projectCreate, ["from-session": .bool(true), "remote": .string(name)], from: p.tab, to: p.store)
            #expect(answer.status == .invalid && answer.field == "remote" && answer.message == nil)
        }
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
}
