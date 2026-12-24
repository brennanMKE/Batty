// ProgramProjectEditTests.swift

@testable import BattyChannelCore
@testable import BattyKit
import Foundation
import Testing

/// `project.edit` from a program in a remote terminal.
@MainActor
struct ProgramProjectEditTests {
    typealias Row = RemoteRequestQuestion.Row

    private func args(_ target: String = "Help Desk", _ more: [String: ChannelJSON] = ["color": .string("orange")]) -> [String: ChannelJSON] {
        more.merging(["target": .string(target)]) { $1 }
    }

    @Test func onlyThisSessionsOwnProjectCanBeNamed() throws {
        let p = try ProgramProjectFixture()
        let mine = try p.link([p.mine])
        let theirs = try p.link([p.other], name: "Other Desk")
        func refused(_ target: String) throws {
            let answer = try p.f.answer(.projectEdit, args(target), from: p.tab, to: p.store)
            #expect(answer.status == .invalid && answer.field == "target" && answer.result == nil && answer.message == nil, "\(target)")
        }
        for target in [theirs.name, theirs.id.uuidString, "No Such Project", UUID().uuidString] { try refused(target) }
        try p.store.projectStore.delete(id: mine.id)
        try refused(mine.name)
        p.mine.projectID = nil
        try refused(mine.id.uuidString)
        let bodies = try p.f.answers.map { answer in
            var answer = answer
            answer.id = nil
            return try answer.encoded()
        }
        #expect(bodies.count == 6 && Set(bodies).count == 1)
    }

    @Test func theProjectCanBeNamedByNameInAnyCaseOrById() throws {
        let p = try ProgramProjectFixture()
        let project = try p.link([p.mine])
        for target in ["Help Desk", " HELP desk ", project.id.uuidString, project.id.uuidString.lowercased()] {
            try p.send(.projectEdit, args(target))
            #expect(try p.question().rows == [Row(label: "Color", before: "Pink", after: "Orange")], "\(target)")
            try p.f.offers(p.tab).withdraw()
        }
    }

    @Test func theQuestionShowsOldAndNewValues() async throws {
        let p = try ProgramProjectFixture()
        try await p.world.loadBuiltInPictures(into: p.store.backgroundImages.hosted, downloading: ["Blue Waves"])
        var project = try p.link([p.mine], background: projectBackgroundValue(path: try await p.world.copy(width: 300, named: "Mine.png")))
        project.customColorHex = "#123456"
        project.symbol = .folder
        project.customSymbolName = "bolt"
        try p.store.projectStore.upsert(project)
        try p.send(.projectEdit, args("Help Desk", [
            "name": .string("Desk"), "color": .string("orange"), "symbol": .string("server"), "shared": .bool(true),
            "background-set": .string("Abstract"), "background-image": .string("Blue Waves"), "opacity": .int(60), "from-session": .bool(true),
        ]))
        let question = try p.question()
        #expect(question.title == "A program on cameron wants to change this Session's Project" && question.action == .review)
        #expect(question.rows.map(\.label) == ["Name", "Color", "Symbol", "Sharing", "Background", "Image Opacity", "Layout"])
        #expect(question.rows.map(\.after) == ["Desk", "Orange", "Server Rack", "Shared", "Blue Waves (Abstract)", "60%", "This Session's Panes and Tabs"])
        let before = question.rows.map(\.before)
        #expect(before[0] == "Help Desk" && before[1] == "#123456" && before[2] == "bolt" && before[3] == "Not shared")
        #expect(before[4]?.contains("Mine") == true && before[5] == "35%" && before[6] == nil)

        let draft = try await p.review()
        #expect(draft.background?.imageOpacity == 0.6 && draft.background?.fit == .contain)
        #expect(p.model.save() != nil)
        #expect(try p.answer().project?.background == .init(set: "Abstract", image: "Blue Waves", opacity: 60))
        #expect(!p.text().contains("Mine"))
    }

    @Test func aProjectAlreadyAsAskedIsNotAskedAbout() throws {
        let p = try ProgramProjectFixture()
        _ = try p.link([p.mine], opensOnServer: true)
        let same: [String: ChannelJSON] = ["name": .string("Help Desk"), "color": .string("pink"), "symbol": .string("chip")]
        let answer = try p.f.answer(.projectEdit, args("help desk", same), from: p.tab, to: p.store)
        #expect(answer.status == .ok)
        #expect(answer.result == .object(same.merging(["created": .bool(false), "changed": .bool(false), "storedOn": .string("this-mac")]) { $1 }))

        let unknown = try p.f.answer(.projectEdit, args("help desk", ["background-set": .string("a"), "background-image": .string("b"), "opacity": .int(4)]),
                                     from: p.tab, to: p.store).result(as: ChannelProject.self)
        #expect(unknown?.changed == false && unknown?.warnings == [AppStateStore.unknownPictureWarning])
    }

    /// `session.info` withholds this look, so an answer without a question would give it away.
    @Test(arguments: [("name", "Help Desk", "Name"), ("color", "pink", "Color"), ("symbol", "chip", "Symbol")])
    func theLookOfAProjectThatOpensElsewhereIsAskedAboutWhenItIsTheSame(field: String, value: String, label: String) throws {
        let p = try ProgramProjectFixture()
        _ = try p.link([p.mine])
        try p.send(.projectEdit, args("Help Desk", [field: .string(value)]))
        let row = try #require(try p.question().rows.first)
        #expect(try p.question().rows.count == 1 && row.label == label && row.before == row.after)
        #expect(p.f.answers.isEmpty)
        try p.f.offers(p.tab).decline(try #require(try p.f.offers(p.tab).offer).id)
        #expect(try p.answer().status == .declined && p.answer().project == nil)
    }

    @Test func theOtherFieldsShowOldAndNewValuesAndAreSaved() async throws {
        let p = try ProgramProjectFixture()
        var project = try p.link([p.mine], background: projectBackgroundValue(path: nil))
        project.theme = ThemePair(dark: "Nord", light: "Nord Light")
        project.isShared = true
        project.remote = ProjectRemote(serverKeyHash: ProgramChangeFixture.server.pin, serverName: "cameron", rootPath: "~/Old")
        try p.store.projectStore.upsert(project)
        try p.send(.projectEdit, args("Help Desk", [
            "color-hex": .string("#A1B2C3"), "symbol-name": .string("envelope.badge"), "theme": .string("Dracula"), "no-shared": .bool(true),
            "terminal-opacity": .int(40), "remote-root": .string("~/New"), "opens-on": .string("remote"),
        ]))
        #expect(try p.question().rows == [
            Row(label: "Color", before: "Pink", after: "#A1B2C3"), Row(label: "Symbol", before: ProjectSymbol.chip.displayName, after: "envelope.badge"),
            Row(label: "Dark Theme", before: "Nord", after: "Dracula"), Row(label: "Light Theme", before: "Nord Light", after: "Dracula"),
            Row(label: "Sharing", before: "Shared", after: "Not shared"), Row(label: "Terminal Opacity", before: "60%", after: "40%"),
            Row(label: "Server Folder", before: "~/Old", after: "~/New"), Row(label: "Open on", before: "This Mac", after: "cameron"),
        ])
        try await p.review()
        let saved = try #require(p.model.save())
        #expect(saved.customColorHex == "#A1B2C3" && saved.customSymbolName == "envelope.badge" && saved.theme == .both("Dracula"))
        #expect(!saved.isShared && saved.background == projectBackgroundValue(path: nil).withTerminalOpacity(0.4))
        #expect(saved.remote?.rootPath == "~/New" && saved.opensOn == .remote && saved.layout == project.layout)
        let answer = try #require(try p.answer().project)
        #expect(answer.shared == false && answer.themeLight == "Dracula" && answer.remoteRoot == "~/New" && answer.opensOn == "remote")
    }

    @Test func noBackgroundTakesThePictureAway() async throws {
        let p = try ProgramProjectFixture()
        _ = try p.link([p.mine], background: projectBackgroundValue(path: try await p.world.copy(width: 300, named: "Mine.png")))
        try p.send(.projectEdit, args("Help Desk", ["no-background": .bool(true)]))
        #expect(try p.question().rows.map(\.label) == ["Background", "Image Opacity", "Terminal Opacity"])
        #expect(try p.question().rows.map(\.after) == ["", "", ""])
        try await p.review()
        #expect(p.model.save() != nil && p.projects.first?.background == nil)
        #expect(!p.text().contains("Mine"))
    }

    /// A program names folders on its own server only.
    @Test func aFolderOnAnotherServerIsRefused() throws {
        let p = try ProgramProjectFixture()
        var project = try p.link([p.mine])
        for remote in [nil, ProjectRemote(serverKeyHash: ProgramChangeFixture.otherServer.pin, serverName: "gordon", rootPath: "~/Old")] {
            project.remote = remote
            try p.store.projectStore.upsert(project)
            for (name, value) in [("remote-root", "~/New"), ("opens-on", "remote")] {
                let answer = try p.f.answer(.projectEdit, args("Help Desk", [name: .string(value)]), from: p.tab, to: p.store)
                #expect(answer.status == .invalid && answer.field == name)
            }
            let other = try p.f.answer(.projectEdit, args("Help Desk", ["remote": .string("gordon")]), from: p.tab, to: p.store)
            #expect(other.status == .invalid && other.field == "remote")
        }
        try p.send(.projectEdit, args("Help Desk", ["remote": .string("cameron")]))
        #expect(try p.question().rows == [Row(label: "Server", before: "gordon", after: "cameron")])
    }

    /// The user, or another Mac, can move the Project to another server while a picture downloads.
    @Test func aProjectThatMovesDuringTheDownloadKeepsItsNewServersFolder() async throws {
        let p = try ProgramProjectFixture()
        try await p.world.loadBuiltInPictures(into: p.store.backgroundImages.hosted, downloading: [])
        var project = try p.link([p.mine])
        project.remote = ProjectRemote(serverKeyHash: ProgramChangeFixture.server.pin, serverName: "cameron", rootPath: "~/Old")
        try p.store.projectStore.upsert(project)
        let picture = URL(string: "https://batty.sstools.co/backgrounds/orbit.png")!
        p.world.catalogFetcher.hold(picture)
        let fetches = p.world.catalogFetcher.requests.count
        try p.send(.projectEdit, args("Help Desk", [
            "background-set": .string("Deep Space"), "background-image": .string("Orbit at Sunrise"),
            "remote-root": .string("~/New"), "opens-on": .string("remote"),
        ]))
        try p.f.allow(p.tab)
        #expect(await p.world.catalogFetcher.waitForRequests(fetches + 1))
        let moved = ProjectRemote(serverKeyHash: ProgramChangeFixture.otherServer.pin, serverName: "gordon", rootPath: "~/Theirs")
        project.remote = moved
        try p.store.projectStore.upsert(project)
        p.world.catalogFetcher.release(picture)
        let draft = try await p.nextDraft()
        #expect(draft.remote == moved && draft.opensOn == .thisMac)
        #expect(draft.background?.imagePath != nil)
    }

    /// The user saves their own unsaved name of the Project first, in the editor's question.
    @Test func aNameTheUserSavesInTheQuestionIsKept() async throws {
        let p = try ProgramProjectFixture()
        let project = try p.link([p.mine])
        p.model.requestSelect(project.id)
        p.model.setName("Named by the user")
        p.model.setShared(true)
        try p.send(.projectEdit, args())
        try await p.review()
        #expect(p.model.pendingNavigation != nil && p.f.answers.isEmpty)
        p.model.resolveUnsaved(.save)
        #expect(p.model.draft?.name == "Named by the user" && p.model.draft?.color == .orange)
        #expect(p.f.answers.isEmpty)
        #expect(p.model.save() != nil)
        let saved = try #require(p.store.projectStore.project(id: project.id))
        #expect(saved.name == "Named by the user" && saved.isShared && saved.color == .orange)
        #expect(try p.answer().project?.color == "orange" && !p.text().contains("Named by"))
    }

    @Test func saveChangesEveryOpenSessionOfTheProjectAtOnce() async throws {
        let p = try ProgramProjectFixture()
        let project = try p.link([p.mine, p.other])
        try p.send(.projectEdit, args("Help Desk", ["name": .string("Desk"), "color": .string("orange")]))
        try await p.review()
        #expect(p.store.projectStore.project(id: project.id) == project)
        #expect(p.model.save() != nil)
        for session in [p.mine, p.other] {
            #expect(session.title == "Desk" && session.colorIndex == SessionColor.orange.rawValue && session.projectID == project.id)
        }
        let answer = try #require(try p.answer().project)
        #expect(!answer.created && answer.changed && answer.name == "Desk" && answer.color == "orange")
        #expect(answer.symbol == nil && answer.shared == nil && answer.background == nil)
        #expect(p.projects.count == 1)
    }

    @Test func aRequestedSharedIsSaved() async throws {
        let p = try ProgramProjectFixture()
        _ = try p.link([p.mine])
        try p.send(.projectEdit, args("Help Desk", ["shared": .bool(true)]))
        #expect(try p.question().rows == [Row(label: "Sharing", before: "Not shared", after: "Shared")])
        try await p.review()
        #expect(p.model.save()?.isShared == true)
        #expect(p.projects.first?.isShared == true)
        #expect(try p.answer().project?.shared == true)
    }

    @Test func fromSessionReplacesOnlyTheLayout() async throws {
        let p = try ProgramProjectFixture()
        let project = try p.link([p.mine])
        p.store.windows[0].setSessionColor(id: p.mine.id, to: SessionColor.cyan.rawValue, remembering: false)
        p.mine.title = "Renamed Session"
        p.store.setSessionThemePair(.both("Dracula"), for: p.mine)
        p.mine.setBackgroundOverride(secondBackgroundValue(path: nil))
        try p.send(.projectEdit, args("Help Desk", ["from-session": .bool(true)]))
        #expect(try p.question().rows.map(\.label) == ["Layout"])
        let draft = try await p.review()
        #expect(draft.sessionSource?.sessionID == p.mine.id)
        let saved = try #require(p.model.save())
        #expect(saved.layout != project.layout && saved.layout.paneCount == 1)
        var expected = project
        expected.layout = saved.layout
        expected.modifiedAt = saved.modifiedAt
        #expect(saved == expected)
        #expect(try p.answer().project?.changed == true)
    }

    /// The Session has other Panes than the Project had, and the Project got
    /// another Tab since (#1173).
    @Test func fromSessionAsksAboutALayoutThatChangedMeanwhile() async throws {
        let p = try ProgramProjectFixture()
        let project = try p.link([p.mine])
        var changed = project
        var panes = project.layout.panes
        panes[0].tabs.append(ProjectTab(title: "server"))
        changed.layout.root = project.layout.root.withPanes(panes)
        changed.color = .teal
        try p.store.projectStore.upsert(changed)
        try p.send(.projectEdit, args("Help Desk", ["from-session": .bool(true)]))
        let draft = try await p.review()
        #expect(draft.color == .teal, "only the layout is compared with the Session")
        #expect(p.model.openConflicts == [.layout])
        #expect(p.model.save() == nil)
        #expect(p.model.pendingConflict?.source == .olderSession)
        #expect(p.model.pendingConflict?.layoutLoss.panes == [.terminal, .terminal])
        #expect(p.f.answers.isEmpty)
        p.model.resolveConflict(.keepMine, for: try #require(p.model.pendingConflict))
        let saved = try #require(p.projects.first)
        #expect(saved.layout.paneCount == 1 && saved.color == .teal)
        #expect(try p.answer().project?.changed == true)
        #expect(p.mine.projectBase?.project.layout.paneCount == 1)
    }

    @Test func opacityAloneNeedsAPicture() async throws {
        let bare = try ProgramProjectFixture()
        _ = try bare.link([bare.mine], background: projectBackgroundValue(path: nil))
        let refused = try bare.f.answer(.projectEdit, args("Help Desk", ["opacity": .int(20)]), from: bare.tab, to: bare.store)
        #expect(refused.status == .invalid && refused.field == "opacity")

        let p = try ProgramProjectFixture()
        let path = try await p.world.copy(width: 300)
        _ = try p.link([p.mine], background: projectBackgroundValue(path: path))
        try p.send(.projectEdit, args("Help Desk", ["opacity": .int(20)]))
        #expect(try p.question().rows == [Row(label: "Image Opacity", before: "35%", after: "20%")])
        try await p.review()
        #expect(p.model.save()?.background == projectBackgroundValue(path: path).withImageOpacity(0.2))
        #expect(p.mine.backgroundOverride?.imageOpacity == 0.2)
    }

    @Test func aChangeMadeInTheProjectMeanwhileIsShownAgain() throws {
        let p = try ProgramProjectFixture()
        var project = try p.link([p.mine])
        try p.send(.projectEdit, args())
        project.color = .cyan
        try p.store.projectStore.upsert(project)
        try p.f.allow(p.tab)
        #expect(p.shownCount == 0 && p.f.answers.isEmpty)
        #expect(try p.question().rows == [Row(label: "Color", before: "Cyan", after: "Orange")])
    }
}
