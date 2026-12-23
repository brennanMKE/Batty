// ProgramProjectCreateTests.swift

@testable import BattyChannelCore
@testable import BattyKit
import Foundation
import Testing

/// `project.create` from a program in a remote terminal.
@MainActor
struct ProgramProjectCreateTests {
    typealias Row = RemoteRequestQuestion.Row

    private static let look: [String: ChannelJSON] = [
        "name": .string("FamilyHelpDesk"), "color": .string("orange"), "symbol": .string("server"),
    ]
    private static let blue: [String: ChannelJSON] = ["background-set": .string("abstract"), "background-image": .string("blue waves")]

    @Test func theDraftComesFromTheRequestingTabsSessionWhileAnotherIsSelected() async throws {
        let p = try ProgramProjectFixture()
        try p.send(.projectCreate, Self.look)
        #expect(try p.question().sessionID == p.mine.id)
        let draft = try await p.review()
        #expect(draft.sessionSource?.sessionID == p.mine.id)
        #expect(draft.layout.panes.flatMap(\.tabs).map(\.title) == ["claude"])
        #expect(p.store.windows[0].selectedSessionID == p.other.id)
    }

    @Test func theDraftHasTheServerFilledInAndTheSuggestedLook() async throws {
        let p = try ProgramProjectFixture()
        try p.send(.projectCreate, Self.look)
        let question = try p.question()
        #expect(question.title == "A program on cameron wants to save this Session as a Project")
        #expect(question.action == .review)
        #expect(question.rows == [Row(label: "Name", before: nil, after: "FamilyHelpDesk"), Row(label: "Color", before: nil, after: "Orange"),
                                  Row(label: "Symbol", before: nil, after: "Server Rack")])
        let draft = try await p.review()
        #expect(draft.remote?.serverKeyHash == ProgramChangeFixture.server.pin && draft.remote?.rootPath == "/srv/HIDDEN-ROOT/app")
        #expect(draft.opensOn == .remote)
        #expect(draft.name == "FamilyHelpDesk" && draft.color == .orange && draft.symbol == .server)
        #expect(draft.theme == ThemePair(dark: "Nord", light: "Nord Light"))
        #expect(p.model.canSave)
    }

    @Test func nothingIsStoredBeforeSave() async throws {
        let p = try ProgramProjectFixture()
        try p.send(.projectCreate, Self.look)
        let look = (p.mine.title, p.mine.colorIndex)
        for _ in 0..<2 {
            #expect(p.projects.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: p.world.projectsFile.path))
            #expect((p.mine.title, p.mine.colorIndex) == look && p.mine.projectID == nil)
            #expect(p.f.answers.isEmpty)
            if p.shownCount == 0 { try await p.review() }
        }
        #expect(p.shownCount == 1)
    }

    @Test func saveChangesTheOpenSessionBeforeTheAnswerIsSent() async throws {
        let p = try ProgramProjectFixture()
        var titleAtAnswer: String?
        let request = try ChannelRequest.validate(try ChannelRequest(
            verb: "project.create", args: Self.look.merging(["from-session": .bool(true)]) { $1 }).encoded())
        p.store.receiveProgramRequest(.success(request), from: p.tab.id, policy: .ask, requester: nil, mac: "Test MacBook") { [mine = p.mine] _ in
            titleAtAnswer = mine.title
        }
        try await p.review()
        let saved = try #require(p.model.save())
        #expect(titleAtAnswer == "FamilyHelpDesk")
        #expect(p.projects.map(\.id) == [saved.id])
        #expect(p.mine.projectID == saved.id && p.mine.colorIndex == SessionColor.orange.rawValue && p.mine.projectSymbol == .server)
        #expect(p.other.projectID == nil)
    }

    @Test func closingTheEditorAnswersDeclined() async throws {
        let p = try ProgramProjectFixture()
        try p.send(.projectCreate, Self.look)
        try await p.review()
        p.model.abandonReviews()
        #expect(try p.answer().status == .declined)
        #expect(p.projects.isEmpty)
        #expect(try !p.f.offers(p.tab).isBusy)
    }

    @Test func stillEditingAt100SecondsAnswersWaitingAndSaveStillWorks() async throws {
        let p = try ProgramProjectFixture()
        try p.send(.projectCreate, Self.look)
        let timer = try p.f.offers(p.tab).answerTask
        #expect(await p.f.clock.waitForSleepers(1))
        try await p.review()
        await p.f.clock.advance(by: RemoteRequestOffers.answerLimit)
        await timer?.value
        #expect(try p.answer().status == .waiting)
        #expect(p.model.draft?.name == "FamilyHelpDesk")
        #expect(p.model.save() != nil)
        #expect(p.mine.title == "FamilyHelpDesk")
        #expect(p.f.answers.count == 1)
        #expect(try !p.f.offers(p.tab).isBusy)
    }

    @Test func aTakenNameStaysAsRequestedAndOnlyTheEditorSaysSo() async throws {
        let p = try ProgramProjectFixture()
        _ = try p.link([], name: "familyhelpdesk")
        try p.send(.projectCreate, Self.look)
        #expect(try p.question().rows.first == Row(label: "Name", before: nil, after: "FamilyHelpDesk"))
        let draft = try await p.review()
        #expect(draft.name == "FamilyHelpDesk")
        #expect(p.model.validate().errors[.name] != nil)
        #expect(p.model.save() == nil)
        #expect(p.f.answers.isEmpty)
        p.model.setName("Desk 2")
        #expect(p.model.save() != nil)
        #expect(try p.answer().project?.name == "Desk 2")
        #expect(try p.answer().project?.warnings == nil)
    }

    @Test func withoutANameAMixedSessionStartsUntitled() async throws {
        let p = try ProgramProjectFixture(beside: { [$0.localTab()] }, named: false)
        _ = try p.link([], name: "Untitled Project")
        try p.send(.projectCreate, [:])
        #expect(try p.question().rows == [Row(label: "Name", before: nil, after: "", isAutomatic: true)])
        #expect(try await p.review().name == "Untitled Project 2")
        #expect(p.model.draft?.rootNeedsChoosing == false)
        p.model.setRootPath(p.world.root.path)
        #expect(p.model.save() != nil)
        #expect(try p.answer().status == .ok)
        #expect(!p.text().contains("Untitled"))
    }

    @Test func withoutANameTheServersFolderNamesIt() async throws {
        let p = try ProgramProjectFixture(named: false)
        p.mine.title = "Session 3"
        try p.send(.projectCreate, [:])
        #expect(try await p.review().name == "app")
    }

    @Test func aNameTheUserGaveTheSessionIsKeptInAMixedOne() async throws {
        let p = try ProgramProjectFixture(beside: { [$0.localTab()] })
        try p.send(.projectCreate, [:])
        #expect(try await p.review().name == "Client work")
    }

    @Test func theAnswerNamesOnlyWhatWasAskedOrTyped() async throws {
        let p = try ProgramProjectFixture()
        try p.send(.projectCreate, [:])
        try await p.review()
        #expect(p.model.save() != nil)
        #expect(p.f.answers.first?.result == .object(["created": .bool(true), "changed": .bool(true), "storedOn": .string("this-mac")]))

        let typed = try ProgramProjectFixture()
        try typed.send(.projectCreate, ["color": .string("orange")])
        try await typed.review()
        typed.model.setName("My Desk")
        #expect(typed.model.save() != nil)
        #expect(typed.f.answers.first?.result == .object([
            "created": .bool(true), "changed": .bool(true), "storedOn": .string("this-mac"), "name": .string("My Desk"), "color": .string("orange"),
        ]))
    }

    @Test func aLookTheUserChangedIsAnsweredAsSaved() async throws {
        let p = try ProgramProjectFixture()
        try p.send(.projectCreate, Self.look.merging(["shared": .bool(true)]) { $1 })
        try await p.review()
        p.model.setColor(.cyan)
        p.model.setShared(false)
        #expect(p.model.save() != nil)
        let answer = try #require(try p.answer().project)
        #expect(answer.color == "cyan" && answer.shared == false && answer.symbol == "server")
        #expect(p.projects.first?.isShared == false)
    }

    @Test func noLocalPathNoteOrWarningReachesTheAnswer() async throws {
        let p = try ProgramProjectFixture()
        try p.send(.projectCreate, Self.look)
        try await p.review()
        p.model.setRootPath("/Users/me/HIDDEN-ROOT")
        p.model.setTheme(ThemePair(dark: "HIDDEN Theme", light: nil))
        #expect(p.model.validate().warnings[.theme] != nil)
        #expect(p.model.save()?.rootPath.contains("HIDDEN") == true)
        #expect(try p.answer().status == .ok)
        for hidden in ["HIDDEN", "/", "warning", NSUserName()] { #expect(!p.text().replacing("Batty/", with: "").contains(hidden), "\(hidden)") }
    }

    @Test func aKnownPictureIsCopiedWithoutAnyDownload() async throws {
        let p = try ProgramProjectFixture()
        try await p.world.loadBuiltInPictures(into: p.store.backgroundImages.hosted, downloading: ["Blue Waves"])
        let fetches = p.world.catalogFetcher.requests.count
        try p.send(.projectCreate, Self.blue)
        #expect(try p.question().rows.dropFirst() == [Row(label: "Background", before: nil, after: "Blue Waves (Abstract)"),
                                                      Row(label: "Image Opacity", before: nil, after: "30%")])
        #expect(!FileManager.default.fileExists(atPath: p.world.projectFolder.path))
        let draft = try await p.review()
        let path = try #require(draft.background?.imagePath)
        #expect(path.hasPrefix(p.world.projectFolder.path) && FileManager.default.fileExists(atPath: path))
        #expect(p.model.save() != nil)
        #expect(p.mine.backgroundOverride?.imagePath == path)
        #expect(try p.answer().project?.background == .init(set: "Abstract", image: "Blue Waves", opacity: 30))
        #expect(p.world.catalogFetcher.requests.count == fetches)
    }

    private static let orbit: [String: ChannelJSON] = [
        "background-set": .string("Deep Space"), "background-image": .string("Orbit at Sunrise"), "opacity": .int(60),
    ]
    private static let orbitURL = URL(string: "https://batty.sstools.co/backgrounds/orbit.png")!

    @Test func aPictureThatIsNotHereIsDownloadedAfterTheClick() async throws {
        for isRelaunched in [false, true] {
            let p = try ProgramProjectFixture()
            try await p.world.loadBuiltInPictures(into: p.store.backgroundImages.hosted, downloading: [])
            if isRelaunched { p.store.backgroundImages = p.world.newBackgroundImages(for: p.store) }
            let fetches = p.world.catalogFetcher.requests.count
            try p.send(.projectCreate, Self.orbit)
            let question = try p.question()
            #expect(question.rows.dropFirst() == [Row(label: "Background", before: nil, after: "Orbit at Sunrise (Deep Space)"),
                                                  Row(label: "Image Opacity", before: nil, after: "60%")])
            #expect(question.note?.contains("downloads it when you click Review") == true)
            #expect(p.world.catalogFetcher.requests.count == fetches)

            let draft = try await p.review()
            #expect(p.world.catalogFetcher.requestedURLs.dropFirst(fetches) == [Self.orbitURL])
            #expect(draft.background?.imagePath?.hasPrefix(p.world.projectFolder.path) == true && draft.background?.imageOpacity == 0.6)
            #expect(p.model.save() != nil)
            let answer = try #require(try p.answer().project)
            #expect(answer.background == .init(set: "Deep Space", image: "Orbit at Sunrise", opacity: 60) && answer.warnings == nil)
        }
    }

    @Test func nothingOpensUntilTheDownloadEndsAndAFailedOneIsSaid() async throws {
        let p = try ProgramProjectFixture()
        try await p.world.loadBuiltInPictures(into: p.store.backgroundImages.hosted, downloading: [])
        p.world.catalogFetcher.set(.failure(.unreachable), for: Self.orbitURL)
        p.world.catalogFetcher.hold(Self.orbitURL)
        let fetches = p.world.catalogFetcher.requests.count
        try p.send(.projectCreate, Self.orbit.merging(["terminal-opacity": .int(70)]) { $1 })
        try p.f.allow(p.tab)
        #expect(await p.world.catalogFetcher.waitForRequests(fetches + 1))
        #expect(p.shownCount == 0 && p.f.answers.isEmpty)
        #expect(try p.f.offers(p.tab).isBusy)
        p.world.catalogFetcher.release(Self.orbitURL)
        let draft = try await p.nextDraft()
        #expect(draft.background?.imagePath == nil && draft.background?.terminalOpacity == 0.7)
        #expect(draft.captureNotes[.background]?.contains("could not be loaded") == true)
        #expect(p.model.save() != nil)
        let answer = try #require(try p.answer().project)
        #expect(answer.background == nil && answer.terminalOpacity == 70 && answer.warnings == [AppStateStore.unloadedPictureWarning])
    }

    /// Before the first Browse Batty never fetches its catalog, for the local verb either.
    @Test func beforeTheFirstBrowseNothingIsFetched() async throws {
        let p = try ProgramProjectFixture()
        try p.send(.projectCreate, Self.orbit)
        #expect(try p.question().rows.map(\.label) == ["Name"] && p.question().note == nil)
        let draft = try await p.review()
        #expect(draft.background == nil && draft.captureNotes[.background]?.contains("could not be loaded") == true)
        #expect(p.model.save() != nil)
        #expect(try p.answer().project?.warnings == [AppStateStore.unknownPictureWarning])
        #expect(p.world.catalogFetcher.requests.isEmpty)
        #expect(!p.store.backgroundImages.hosted.hasBrowsed)
    }

    @Test func anUnknownPictureIsLeftOutAndTheAnswerSaysSo() async throws {
        let p = try ProgramProjectFixture()
        try await p.world.loadBuiltInPictures(into: p.store.backgroundImages.hosted, downloading: ["Blue Waves"])
        let fetches = p.world.catalogFetcher.requests.count
        try p.send(.projectCreate, ["name": .string("Desk"), "background-set": .string("Abstract"), "background-image": .string("Pink Waves"),
                                    "opacity": .int(55)])
        #expect(try p.question().rows.map(\.after) == ["Desk", "Pink Waves (Abstract)", "55%"])
        #expect(try p.question().note != nil)
        #expect(try await p.review().background == nil)
        #expect(p.model.save() != nil)
        let answer = try #require(try p.answer().project)
        #expect(answer.background == nil && answer.warnings == [AppStateStore.unknownPictureWarning])
        #expect(!p.text().contains("Pink Waves"))
        #expect(p.world.catalogFetcher.requests.count == fetches)
    }

    @Test func aPictureThatCannotBeCopiedIsLeftOutAndSaid() async throws {
        let p = try ProgramProjectFixture()
        try await p.world.loadBuiltInPictures(into: p.store.backgroundImages.hosted, downloading: ["Blue Waves"])
        try Data("not a folder".utf8).write(to: p.world.projectFolder)
        try p.send(.projectCreate, Self.blue)
        let draft = try await p.review()
        #expect(draft.background?.imagePath == nil)
        #expect(draft.captureNotes[.background]?.contains("could not be loaded") == true)
        #expect(p.model.save() != nil)
        let answer = try #require(try p.answer().project)
        #expect(answer.background == nil && answer.warnings == [AppStateStore.unloadedPictureWarning])
    }

    @Test func everyFieldReachesTheDraftAndTheAnswer() async throws {
        let p = try ProgramProjectFixture()
        try p.send(.projectCreate, [
            "color-hex": .string("a1b2c3"), "symbol-name": .string("envelope.badge"), "theme-dark": .string("dracula"), "terminal-opacity": .int(70),
            "remote": .string("CAMERON"), "remote-root": .string("~/Developer/Desk"), "opens-on": .string("remote"),
            "session": .string(p.mine.id.uuidString),
        ])
        #expect(try p.question().rows.dropFirst().map { "\($0.label): \($0.after)" } == [
            "Color: #A1B2C3", "Symbol: envelope.badge", "Dark Theme: Dracula", "Terminal Opacity: 70%", "Server: cameron",
            "Server Folder: ~/Developer/Desk", "Open on: cameron",
        ])
        let draft = try await p.review()
        #expect(draft.customColorHex == "#A1B2C3" && draft.customSymbolName == "envelope.badge")
        #expect(draft.theme == ThemePair(dark: "Dracula", light: "Nord Light") && draft.background?.terminalOpacity == 0.7)
        #expect(draft.remote?.rootPath == "~/Developer/Desk" && draft.opensOn == .remote)
        #expect(p.model.save() != nil)
        #expect(p.f.answers.first?.result == .object([
            "created": .bool(true), "changed": .bool(true), "storedOn": .string("this-mac"), "colorHex": .string("#A1B2C3"),
            "symbolName": .string("envelope.badge"), "themeDark": .string("Dracula"), "terminalOpacity": .int(70), "remote": .string("cameron"),
            "remoteRoot": .string("~/Developer/Desk"), "opensOn": .string("remote"),
        ]))
    }

    @Test func aMixedSessionOpensOnTheServerWhenItIsNamed() async throws {
        let p = try ProgramProjectFixture(beside: { [$0.localTab()] })
        try p.send(.projectCreate, ["remote": .string("cameron"), "remote-root": .string("/srv/app"), "opens-on": .string("remote")])
        let draft = try await p.review()
        #expect(draft.remote?.serverKeyHash == ProgramChangeFixture.server.pin && draft.remote?.rootPath == "/srv/app" && draft.opensOn == .remote)
        #expect(draft.captureNotes[.remoteServer] == nil && !draft.rootNeedsChoosing)
        #expect(p.model.save() != nil)
    }

    @Test func anUnknownSymbolIsSavedWithTheLocalVerbsWarning() async throws {
        let p = try ProgramProjectFixture()
        try p.send(.projectCreate, ["symbol-name": .string("no.such.symbol"), "theme": .string("No Such Theme")])
        #expect(try p.question().rows.map(\.label) == ["Name", "Symbol"])
        #expect(try await p.review().theme == ThemePair(dark: "Nord", light: "Nord Light"))
        #expect(p.model.save()?.customSymbolName == "no.such.symbol")
        let answer = try #require(try p.answer().project)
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
    }

    @Test func noBackgroundAndNoThemeLeaveOutTheSessionsOwn() async throws {
        let p = try ProgramProjectFixture()
        p.mine.setBackgroundOverride(secondBackgroundValue(path: nil))
        try p.send(.projectCreate, ["no-background": .bool(true), "no-theme": .bool(true)])
        #expect(try p.question().rows.dropFirst() == [Row(label: "Theme", before: nil, after: "", isAutomatic: true),
                                                      Row(label: "Background", before: nil, after: "")])
        let draft = try await p.review()
        #expect(draft.background == nil && draft.theme == nil)
    }

    @Test func sharedIsOnlyInTheDraftUntilSave() async throws {
        let p = try ProgramProjectFixture()
        try p.send(.projectCreate, ["shared": .bool(true)])
        #expect(try p.question().rows.last == Row(label: "Sharing", before: nil, after: "Shared"))
        #expect(try await p.review().isShared)
        #expect(p.projects.isEmpty)
        #expect(p.model.save()?.isShared == true)
        #expect(try p.answer().project?.shared == true)
    }

    @Test func aSessionOfAProjectMovesToTheNewOneAndTheTitleSaysNew() async throws {
        let p = try ProgramProjectFixture()
        let old = try p.link([p.mine])
        try p.send(.projectCreate, Self.look)
        #expect(try p.question().title == "A program on cameron wants to save this Session as a new Project")
        try await p.review()
        let saved = try #require(p.model.save())
        #expect(saved.id != old.id && p.mine.projectID == saved.id)
        #expect(p.store.projectStore.project(id: old.id) == old)
        #expect(try p.answer().project?.created == true)
    }

    /// Asked of the change itself: closing the Session also closes the Tab, which ends the request.
    @Test func theSessionClosingDuringTheCopyFailsAndOpensNothing() async throws {
        let p = try ProgramProjectFixture()
        try await p.world.loadBuiltInPictures(into: p.store.backgroundImages.hosted, downloading: ["Blue Waves"])
        let location = try #require(p.store.windows[0].locate(tabID: p.tab.id))
        let look = ChannelProjectFields(picture: .named(ChannelBackground(set: "Abstract", image: "Blue Waves")))
        guard case .change(let change) = p.store.prepareProjectCreate(look, at: location) else {
            Issue.record("not a change")
            return
        }
        let failed = AsyncMailbox<Bool>()
        change.perform { outcome in
            if case .failed = outcome { failed.put(true) } else { failed.put(false) }
        }
        p.store.windows[0].removeSession(id: p.mine.id)
        #expect(await failed.next() == true)
        #expect(p.shownCount == 0)
    }

    @Test func aDroppedConnectionLeavesTheEditorAndSendsNothing() async throws {
        let p = try ProgramProjectFixture()
        try p.send(.projectCreate, Self.look)
        try await p.review()
        try p.f.offers(p.tab).withdraw()
        #expect(p.model.draft?.name == "FamilyHelpDesk")
        #expect(p.model.save() != nil)
        #expect(p.mine.title == "FamilyHelpDesk")
        #expect(p.f.answers.isEmpty)
        #expect(try !p.f.offers(p.tab).isBusy)
    }

    @Test func aSecondRequestIsBusyUntilTheEditorEnds() async throws {
        let p = try ProgramProjectFixture()
        try p.send(.projectCreate, Self.look)
        try await p.review()
        try p.send(.projectCreate, ["name": .string("Second")])
        #expect(p.f.answers.map(\.status) == [.busy])
        p.model.abandonReviews()
        #expect(p.f.answers.map(\.status) == [.busy, .declined])
        try p.send(.projectCreate, ["name": .string("Second")])
        #expect(try p.question().rows.first?.after == "Second")
    }
}
