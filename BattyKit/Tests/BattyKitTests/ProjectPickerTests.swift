// ProjectPickerTests.swift

import AppKit
import BattyXPCCore
import Foundation
import SwiftUI
import Testing
@testable import BattyKit

private func project(
    _ name: String,
    root: String = "/Users/test/Developer/work",
    layout: ProjectLayout = .preset(.singlePane),
    color: SessionColor = .blue,
    lastOpenedAt: TimeInterval? = nil
) -> Project {
    Project(name: name, rootPath: root, color: color, layout: layout, lastOpenedAt: lastOpenedAt.map(Date.init(timeIntervalSince1970:)))
}

@MainActor
struct ProjectPickerSummaryTests {
    @Test func singularAndPluralForms() {
        #expect(ProjectPickerModel.summary(panes: 1, tabs: 1, startupCommands: 1) == "1 pane \u{00B7} 1 tab \u{00B7} 1 startup command")
        #expect(ProjectPickerModel.summary(panes: 3, tabs: 3, startupCommands: 2) == "3 panes \u{00B7} 3 tabs \u{00B7} 2 startup commands")
        #expect(ProjectPickerModel.summary(panes: 4, tabs: 2, startupCommands: 0) == "4 panes \u{00B7} 2 tabs \u{00B7} no startup commands")
    }

    @Test func abbreviatesOnlyOnAComponentBoundary() {
        let home = "/Users/bob"
        #expect(ProjectPickerModel.abbreviate(path: "/Users/bob", homeDirectory: home) == "~")
        #expect(ProjectPickerModel.abbreviate(path: "/Users/bob/Developer/x", homeDirectory: home) == "~/Developer/x")
        #expect(ProjectPickerModel.abbreviate(path: "/Users/bob2/x", homeDirectory: home) == "/Users/bob2/x")
        #expect(ProjectPickerModel.abbreviate(path: "/opt/x", homeDirectory: home) == "/opt/x")
        #expect(ProjectPickerModel.abbreviate(path: "/Users/bob/x", homeDirectory: "/Users/bob/") == "~/x")
        #expect(ProjectPickerModel.abbreviate(path: "/x", homeDirectory: "/") == "/x")
    }
}

@MainActor
struct ProjectPickerModelTests {
    private let home = "/Users/test"

    private func model(_ projects: [Project], open: Set<UUID> = []) -> ProjectPickerModel {
        ProjectPickerModel(projects: projects, openProjectIDs: open, homeDirectory: home)
    }

    @Test func cardsDescribeEachProject() {
        let layout = ProjectLayout.preset(.mainLeftTwoRight, kinds: [.terminal, .gitStatus, .terminal])
        let a = project("Alpha", layout: layout, color: .teal)
        let b = project("Beta")
        let m = model([a, b], open: [b.id])

        #expect(m.cards.map(\.name) == ["Alpha", "Beta"])
        let alpha = m.cards[0]
        #expect(alpha.displayPath == "~/Developer/work")
        #expect(alpha.color == .teal)
        #expect(alpha.summary == "3 panes \u{00B7} 2 tabs \u{00B7} no startup commands")
        #expect(alpha.slots.map(\.kind) == [.terminal, .gitStatus, .terminal])
        #expect(alpha.slots.count == layout.slotFrames.count)
        #expect(alpha.slots.map(\.frame) == layout.slotFrames)
        #expect(!alpha.isOpen)
        #expect(m.cards[1].isOpen)
    }

    private func onAServer(_ name: String, opensOn: ProjectOpensOn = .remote) -> Project {
        Project(name: name, rootPath: "", remote: ProjectRemote(serverKeyHash: "aa11", serverName: "gordon", rootPath: "~/Developer/notes"), opensOn: opensOn)
    }

    @Test func withoutAFolderTheRemoteFolderIsShownAndFound() {
        var m = model([project("Alpha"), onAServer("Beta")])
        #expect(m.cards.map(\.displayPath) == ["~/Developer/work", "gordon:~/Developer/notes"])
        for query in ["per/notes", "gordon:"] {
            m.setQuery(query)
            #expect(m.cards.map(\.name) == ["Beta"], "\(query)")
        }
        m.setQuery("no-local")
        #expect(m.cards.isEmpty)
    }

    @Test func withoutAFolderNothingSaysFolderNotFound() async {
        let projects = [onAServer("Beta"), onAServer("Gamma", opensOn: .thisMac), project("Alpha", root: "/nope/\(UUID().uuidString)")]
        let roots = ProjectPickerRoots(model(projects).rootsOnThisMac, folders: .unhurried())
        await roots.ask(for: model(projects).rootsOnThisMac)
        let m = model(projects).refreshed(projects: projects, openProjectIDs: [], missingRoots: roots.missing)
        #expect(m.cards.filter(\.rootIsMissing).map(\.name) == ["Alpha"])
    }

    @Test func cardsAreRankedByRecencyWithOpenProjectsLastAndStillMarkedOpen() {
        let a = project("Alpha", lastOpenedAt: 100), b = project("Beta"), c = project("Gamma", lastOpenedAt: 300)
        let d = project("Delta", lastOpenedAt: 200)
        let m = model([a, b, c, d], open: [c.id])

        #expect(m.cards.map(\.name) == ["Delta", "Alpha", "Beta", "Gamma"])
        #expect(m.cards.map(\.isOpen) == [false, false, false, true])
        #expect(m.selectedID == d.id)
    }

    @Test func refreshingReRanksWhenASessionOpens() {
        let a = project("Alpha", lastOpenedAt: 100), b = project("Beta", lastOpenedAt: 200)
        let m = model([a, b])
        #expect(m.cards.map(\.name) == ["Beta", "Alpha"])

        let refreshed = m.refreshed(projects: [a, b], openProjectIDs: [b.id])

        #expect(refreshed.cards.map(\.name) == ["Alpha", "Beta"])
        #expect(refreshed.selectedID == b.id, "the selection stays on its Project by id")
    }

    @Test func arrowKeysFollowTheRankedOrder() {
        let a = project("Alpha"), b = project("Beta", lastOpenedAt: 200), c = project("Gamma", lastOpenedAt: 300)
        var m = model([a, b, c])
        #expect(m.cards.map(\.name) == ["Gamma", "Beta", "Alpha"])
        m.move(.right)
        #expect(m.selectedID == b.id)
        m.move(.right)
        #expect(m.selectedID == a.id)
        m.move(.left)
        #expect(m.selectedID == b.id)
    }

    @Test func emptyStateSaysTheFileCouldNotBeRead() {
        let m = model([]).refreshed(projects: [], openProjectIDs: [], unreadableFilePath: "/x/projects.json")
        #expect(m.emptyState == .unreadableFile(path: "/x/projects.json"))
        #expect(!m.offersNewProject)
        #expect(model([]).offersNewProject)
    }

    @Test func refreshedLeavesTheUnreadableStateWhenProjectsReturn() {
        let unread = model([]).refreshed(projects: [], openProjectIDs: [], unreadableFilePath: "/x/projects.json")
        let a = project("Alpha")
        let healed = unread.refreshed(projects: [a], openProjectIDs: [])
        #expect(healed.emptyState == nil)
        #expect(healed.offersNewProject)
        #expect(healed.selectedID == a.id)
    }

    @Test func emptyStateDistinguishesNoProjectsFromNoMatches() {
        #expect(model([]).emptyState == .noProjects)
        #expect(model([]).selectedID == nil)
        #expect(model([]).openAction(optionHeld: false) == nil)

        var m = model([project("Alpha")])
        #expect(m.emptyState == nil)
        m.setQuery("zzz")
        #expect(m.emptyState == .noMatches)
        #expect(m.selectedID == nil)
        #expect(m.cards.isEmpty)
    }

    @Test func filterMatchesByNameFuzzily() {
        var m = model([project("Alpha"), project("Beta"), project("Homelab")])
        m.setQuery("hml")
        #expect(m.cards.map(\.name) == ["Homelab"])
        m.setQuery("ALP")
        #expect(m.cards.map(\.name) == ["Alpha"])
    }

    @Test func filterMatchesByPath() {
        var m = model([
            project("Alpha", root: "/Users/test/Developer/web"),
            project("Beta", root: "/Users/test/Projects/qr"),
        ])
        m.setQuery("projects/qr")
        #expect(m.cards.map(\.name) == ["Beta"])
        m.setQuery("~/Developer")
        #expect(m.cards.map(\.name) == ["Alpha"])
    }

    @Test func filterRanksNameMatchesAheadOfPathMatchesAndKeepsRankedOrderOnTies() {
        var m = model([
            project("Zeta", root: "/Users/test/code/site"),
            project("Site", root: "/Users/test/other"),
            project("Gamma", root: "/Users/test/code/site2", lastOpenedAt: 100),
        ])
        m.setQuery("site")
        #expect(m.cards.map(\.name) == ["Site", "Gamma", "Zeta"])
        #expect(m.selectedID == m.cards.first?.id)
    }

    @Test func blankQueryShowsEverything() {
        var m = model([project("Alpha"), project("Beta")])
        m.setQuery("   ")
        #expect(m.cards.count == 2)
    }

    @Test func selectionStartsOnTheFirstCardAndFollowsAChangedFilter() {
        let a = project("Alpha"), b = project("Beta"), c = project("Gamma")
        var m = model([a, b, c])
        #expect(m.selectedID == a.id)
        m.select(c.id)
        #expect(m.selectedID == c.id)
        m.setQuery("be")
        #expect(m.selectedID == b.id)
        m.select(a.id)
        #expect(m.selectedID == b.id, "a card hidden by the filter cannot be selected")
    }

    @Test func refreshedDataKeepsTheSelectionByIdAndUpdatesBadges() {
        let a = project("Alpha"), b = project("Beta"), c = project("Gamma")
        var m = model([a, b, c])
        m.select(b.id)
        let after = m.refreshed(projects: [c, b], openProjectIDs: [b.id])
        #expect(after.selectedID == b.id)
        #expect(after.cards.map(\.name) == ["Gamma", "Beta"])
        #expect(after.selectedCard?.isOpen == true)
        let gone = m.refreshed(projects: [a, c], openProjectIDs: [])
        #expect(gone.selectedID == a.id)
        #expect(gone.openAction(optionHeld: false) == nil && gone.openAction(optionHeld: true) == nil && gone.editAction() == nil, "nobody has seen that yet")
        #expect(gone.settled().openAction(optionHeld: false) == .open(a.id, .focusExistingOrOpen) && gone.settled().editAction() == .edit(a.id))
    }

    /// A double click on a card that is still drawn.
    @Test func aCardThatIsGoneOpensNoOther() {
        let a = project("Alpha"), b = project("Beta")
        var m = model([a, b]).refreshed(projects: [a], openProjectIDs: [])
        #expect(m.selectedID == a.id)
        #expect(m.open(b.id) == nil)
        #expect(m.open(a.id) == .open(a.id, .focusExistingOrOpen))
    }

    @Test func selectionMovesOverTheTiersWithoutWrapping() {
        let ps = (0..<8).map { project("P\($0)") }
        var m = model(ps)
        m.move(.left)
        #expect(m.selectedID == ps[0].id)
        m.move(.up)
        #expect(m.selectedID == ps[0].id)
        m.move(.right)
        #expect(m.selectedID == ps[1].id)
        m.move(.down)
        #expect(m.selectedID == ps[5].id, "featured column 1 maps to compact column 2, the third of four")
        m.move(.down)
        #expect(m.selectedID == ps[7].id, "second compact row has one card, short of column 2; lands on the last card")
        m.move(.down)
        #expect(m.selectedID == ps[7].id, "last row of the last tier: stays")
        m.move(.up)
        #expect(m.selectedID == ps[3].id, "up within the compact tier keeps the column of the card it came from")
        m.move(.up)
        #expect(m.selectedID == ps[0].id)
        m.move(.end)
        #expect(m.selectedID == ps[7].id)
        m.move(.right)
        #expect(m.selectedID == ps[7].id, "right stops at the last card")
        m.move(.home)
        #expect(m.selectedID == ps[0].id)
    }

    @Test func rightFromTheLastFeaturedCardEntersTheCompactTier() {
        let ps = (0..<5).map { project("P\($0)") }
        var m = model(ps)
        m.select(ps[2].id)
        m.move(.right)
        #expect(m.selectedID == ps[3].id)
        m.move(.left)
        #expect(m.selectedID == ps[2].id)
    }

    @Test func downFromTheLastFeaturedColumnIntoAShortCompactRowStaysInRange() {
        let ps = (0..<5).map { project("P\($0)") }
        var m = model(ps)
        m.select(ps[2].id)
        m.move(.down)
        #expect(m.selectedID == ps[4].id, "column 2 maps to compact column 3, which a two-card row lacks")
    }

    @Test func downFromAColumnThePartialLastRowLacksLandsOnTheLastCard() {
        let ps = (0..<8).map { project("P\($0)") }
        var m = model(ps)
        m.select(ps[6].id)
        m.move(.down)
        #expect(m.selectedID == ps[7].id)
    }

    @Test func featuredAndRestSplitTheRankedListAtThree() {
        let a = project("Alpha", lastOpenedAt: 100), b = project("Beta"), c = project("Gamma", lastOpenedAt: 300)
        let d = project("Delta", lastOpenedAt: 200), e = project("Eps", lastOpenedAt: 50)
        let m = model([a, b, c, d, e], open: [c.id])
        #expect(m.featured.map(\.name) == ["Delta", "Alpha", "Eps"])
        #expect(m.rest.map(\.name) == ["Beta"])
        #expect(m.openNow.map(\.name) == ["Gamma"])
        #expect(m.openNow.map(\.isOpen) == [true])
        #expect(!m.showsNewProjectCard)
        #expect(m.showsTierHeadings)
        #expect(m.featured.first?.lastOpenedAt == Date(timeIntervalSince1970: 200))
    }

    @Test func fewerThanThreeProjectsAreAllFeaturedWithANewProjectCard() {
        let a = project("Alpha", lastOpenedAt: 100), b = project("Beta", lastOpenedAt: 200)
        var m = model([a, b])
        #expect(m.featured.map(\.name) == ["Beta", "Alpha"])
        #expect(m.rest.isEmpty)
        #expect(m.showsNewProjectCard)
        #expect(!m.showsTierHeadings)
        m.setQuery("alp")
        #expect(!m.showsNewProjectCard)
        m.setQuery("zzz")
        #expect(!m.showsNewProjectCard)
        #expect(!model([]).showsNewProjectCard)
        #expect(!model([a, b, project("Gamma")]).showsNewProjectCard)
    }

    @Test func aQueryCollapsesToOneCompactTierInFilterOrder() {
        var m = model([
            project("Zeta", root: "/Users/test/code/site"),
            project("Site", root: "/Users/test/other"),
            project("Gamma", root: "/Users/test/code/site2", lastOpenedAt: 100),
            project("Delta"),
        ])
        m.setQuery("site")
        #expect(m.isFiltering)
        #expect(m.featured.isEmpty)
        #expect(m.rest.map(\.name) == ["Site", "Gamma", "Zeta"])
        #expect(!m.showsTierHeadings)
        #expect(m.selectedPosition == ProjectPickerPosition(id: m.rest[0].id, tier: .rest, index: 0))
        m.move(.down)
        #expect(m.selectedID == m.rest[0].id, "one row of matches: down stays")
        m.move(.right)
        #expect(m.selectedID == m.rest[1].id)
    }

    @Test func escapeClearsAQueryBeforeItDismisses() {
        let ps = [project("Alpha"), project("Beta"), project("Gamma"), project("Delta")]
        var m = model(ps)
        m.setQuery("gam")
        #expect(m.escape() == .cleared)
        #expect(m.query.isEmpty)
        #expect(m.selectedID == ps[0].id)
        #expect(m.featured.count == 3)
        #expect(m.escape() == .dismiss)
        m.setQuery("   ")
        #expect(m.escape() == .dismiss, "a blank query is no filter")
    }

    @Test func matchCountTextPluralizes() {
        #expect(ProjectPickerModel.matchCountText(1) == "1 match")
        #expect(ProjectPickerModel.matchCountText(2) == "2 matches")
        var m = model([project("Alpha"), project("Beta"), project("Alps")])
        m.setQuery("al")
        #expect(m.matchCountText == "2 matches")
    }

    @Test func selectedPositionFollowsAReRankThatKeepsTheSameCard() {
        let a = project("Alpha", lastOpenedAt: 400), b = project("Beta", lastOpenedAt: 300)
        let c = project("Gamma", lastOpenedAt: 200), d = project("Delta", lastOpenedAt: 100)
        var m = model([a, b, c, d])
        m.select(a.id)
        #expect(m.selectedPosition == ProjectPickerPosition(id: a.id, tier: .featured, index: 0))
        let after = m.refreshed(projects: [a, b, c, d], openProjectIDs: [a.id])
        #expect(after.selectedID == a.id)
        #expect(after.selectedPosition == ProjectPickerPosition(id: a.id, tier: .openNow, index: 0))
    }

    @Test func openProjectsLeaveBothTiersForTheOpenNowStrip() {
        let a = project("Alpha", lastOpenedAt: 100), b = project("Beta", lastOpenedAt: 600)
        let c = project("Gamma", lastOpenedAt: 300), d = project("Delta", lastOpenedAt: 200)
        let e = project("Eps", lastOpenedAt: 500), f = project("Zeta", lastOpenedAt: 400)
        let m = model([a, b, c, d, e, f], open: [e.id, c.id])
        #expect(m.featured.map(\.name) == ["Beta", "Zeta", "Delta"])
        #expect(m.rest.map(\.name) == ["Alpha"])
        #expect(m.openNow.map(\.name) == ["Eps", "Gamma"])
        let ids = (m.featured + m.rest + m.openNow).map(\.id)
        #expect(Set(ids).count == 6 && ids.count == 6)
        #expect(!m.showsNewProjectCard)
        #expect(m.showsTierHeadings)
    }

    @Test func threeProjectsWithOneOpenShowTwoFeaturedAStripAndTheNewProjectCard() {
        let a = project("Alpha", lastOpenedAt: 100), b = project("Beta", lastOpenedAt: 200), c = project("Gamma", lastOpenedAt: 300)
        let m = model([a, b, c], open: [c.id])
        #expect(m.featured.map(\.name) == ["Beta", "Alpha"])
        #expect(m.rest.isEmpty)
        #expect(m.openNow.map(\.name) == ["Gamma"])
        #expect(m.showsNewProjectCard)
        #expect(!m.showsTierHeadings)
    }

    @Test func whenEveryProjectIsOpenTheStripHoldsThemAllBesideTheNewProjectCard() {
        let a = project("Alpha", lastOpenedAt: 100), b = project("Beta", lastOpenedAt: 200)
        let m = model([a, b], open: [a.id, b.id])
        #expect(m.featured.isEmpty)
        #expect(m.rest.isEmpty)
        #expect(m.openNow.map(\.name) == ["Beta", "Alpha"])
        #expect(m.showsNewProjectCard)
        #expect(!m.showsTierHeadings)
        #expect(m.emptyState == nil)
        #expect(m.selectedPosition?.tier == .openNow)
    }

    @Test func aQueryHidesTheStripAndKeepsOpenMatchesInTheCompactGrid() {
        let a = project("Alpha", lastOpenedAt: 100), b = project("Alps", lastOpenedAt: 200)
        var m = model([a, b, project("Gamma"), project("Delta")], open: [b.id])
        m.setQuery("al")
        #expect(m.openNow.isEmpty)
        #expect(m.featured.isEmpty)
        #expect(Set(m.rest.map(\.name)) == ["Alpha", "Alps"])
        #expect(m.rest.first { $0.id == b.id }?.isOpen == true)
        m.setQuery("")
        #expect(m.openNow.map(\.name) == ["Alps"])
    }

    @Test func theCursorWalksFromAllProjectsIntoTheStripAndBack() {
        let ps = (0..<7).map { project("P\($0)", lastOpenedAt: TimeInterval(1000 - $0)) }
        let m = model(ps, open: [ps[0].id, ps[1].id])
        // closed: P2 P3 P4 | P5 P6 ; open: P0 P1
        #expect(m.openNow.map(\.name) == ["P0", "P1"])
        var walk = m
        walk.select(ps[6].id)
        walk.move(.down)
        #expect(walk.selectedID == ps[1].id, "column 1 of the last All Projects row maps to chip column 1")
        #expect(walk.selectedPosition?.tier == .openNow)
        walk.move(.down)
        #expect(walk.selectedID == ps[1].id)
        walk.move(.up)
        #expect(walk.selectedID == ps[6].id)
        walk.move(.right)
        #expect(walk.selectedID == ps[0].id, "right from the last All Projects card lands on the first chip")
        walk.move(.end)
        #expect(walk.selectedID == ps[1].id)
    }

    @Test func anotherCopyActionIsOnlyForOpenProjects() {
        let a = project("Alpha"), b = project("Beta")
        var m = model([a, b], open: [b.id])
        #expect(m.anotherCopyAction(for: b.id) == .open(b.id, .openNew))
        #expect(m.anotherCopyAction(for: a.id) == nil)
        #expect(m.anotherCopyAction(for: UUID()) == nil)
        m.select(b.id)
        #expect(m.openAction(optionHeld: false) == .open(b.id, .focusExistingOrOpen))
        #expect(m.openAction(optionHeld: true) == .open(b.id, .openNew))
        #expect(m.selectedPosition?.tier == .openNow)
    }

    @Test func movingDoesNothingWithoutCards() {
        var m = model([])
        m.move(.down)
        #expect(m.selectedID == nil)
    }

    @Test func returnOpensWithFocusAndOptionReturnOpensAnother() {
        let a = project("Alpha")
        let m = model([a])
        #expect(m.openAction(optionHeld: false) == .open(a.id, .focusExistingOrOpen))
        #expect(m.openAction(optionHeld: true) == .open(a.id, .openNew))
    }

    @Test func editActionTargetsTheSelection() {
        let a = project("Alpha"), b = project("Beta")
        var m = model([a, b])
        m.select(b.id)
        #expect(m.editAction() == .edit(b.id))
        #expect(model([]).editAction() == nil)
    }

    @Test func hintNamesWhatReturnWillDo() {
        let a = project("Alpha"), b = project("Beta")
        var m = model([a, b], open: [b.id])
        #expect(m.hint == "\u{21A9} Open Alpha in a new Session")
        m.select(b.id)
        #expect(m.hint == "\u{21A9} Switch to the open Beta Session")
        #expect(model([]).hint == "")
    }
}

@MainActor
struct ProjectFileMenuModelTests {
    @Test func zeroProjectsLeavesProjectsAndNewWithoutALeadingDivider() {
        let model = ProjectFileMenuModel.make(projects: [], openProjectIDs: [])
        #expect(model.items == [.projects, .newProject])
    }

    @Test func listsProjectsByNameThenDividerProjectsAndNew() {
        let a = project("Zulu"), b = project("Alpha", lastOpenedAt: 50), c = project("Mike", lastOpenedAt: 90)
        let model = ProjectFileMenuModel.make(projects: [a, b, c], openProjectIDs: [c.id])
        #expect(model.items == [
            .project(id: b.id, name: "Alpha", symbol: .folder, isOpen: false),
            .project(id: c.id, name: "Mike", symbol: .folder, isOpen: true),
            .project(id: a.id, name: "Zulu", symbol: .folder, isOpen: false),
            .divider,
            .projects,
            .newProject,
        ])
    }

    @Test func checksOnlyProjectsWithAnOpenSession() {
        let a = project("Alpha"), b = project("Beta")
        let model = ProjectFileMenuModel.make(projects: [a, b], openProjectIDs: [b.id])
        #expect(model.items.prefix(2) == [
            .project(id: a.id, name: "Alpha", symbol: .folder, isOpen: false),
            .project(id: b.id, name: "Beta", symbol: .folder, isOpen: true),
        ])
    }

    @Test func itemIdentifiersAreDistinct() {
        let a = project("Alpha")
        let items = ProjectFileMenuModel.make(projects: [a], openProjectIDs: []).items
        #expect(Set(items.map(\.id)).count == items.count)
    }

    @Test func editorSelectionIsTheSessionsProjectWhenItExists() {
        let a = project("Alpha")
        #expect(ProjectFileMenuModel.editorSelection(projectID: a.id, projects: [a], editorIsOpen: false) == a.id)
    }

    @Test func editorSelectionIsNilWithNoProjectID() {
        #expect(ProjectFileMenuModel.editorSelection(projectID: nil, projects: [project("Alpha")], editorIsOpen: false) == nil)
    }

    @Test func editorSelectionIsNilForADeletedProject() {
        #expect(ProjectFileMenuModel.editorSelection(projectID: UUID(), projects: [project("Alpha")], editorIsOpen: false) == nil)
    }

    @Test func editorSelectionIsNilWhileTheEditorIsOpen() {
        let a = project("Alpha")
        #expect(ProjectFileMenuModel.editorSelection(projectID: a.id, projects: [a], editorIsOpen: true) == nil)
    }
}

@MainActor
private final class StoreFixture {
    let directory: URL
    let projectsFile: URL

    init() {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("batty-picker-\(UUID().uuidString)")
        projectsFile = directory.appendingPathComponent("projects.json")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    func store(seeding projects: [Project] = []) throws -> AppStateStore {
        let store = AppStateStore(
            nameCache: SessionNameCache(fileURL: directory.appendingPathComponent("cache.json")),
            localFolders: .unhurried(),
            projectsFileURL: projectsFile
        )
        for project in projects { try store.projectStore.upsert(project) }
        return store
    }
}

@MainActor
struct ProjectPickerPresentationTests {
    private func failedReadStore(_ fixture: StoreFixture) throws -> AppStateStore {
        _ = try fixture.store(seeding: [project("Alpha"), project("Beta")])
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: fixture.projectsFile.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: fixture.projectsFile.path) }
        let store = try fixture.store()
        #expect(store.projectStore.unreadableFilePath != nil)
        #expect(store.projectStore.projects.isEmpty)
        return store
    }

    @Test func presentingThePickerRetriesAFailedLoad() throws {
        let fixture = StoreFixture()
        let store = try failedReadStore(fixture)
        store.presentProjectPicker(in: store.windows[0])
        #expect(store.windows[0].projectPickerShown)
        #expect(store.projectStore.unreadableFilePath == nil)
        #expect(Set(store.projectStore.projects.map(\.name)) == ["Alpha", "Beta"])
    }
}

@MainActor
private final class OpenRecorder {
    private(set) var calls: [(UUID, AppStateStore.ProjectOpenMode)] = []
    func record(_ id: UUID, _ mode: AppStateStore.ProjectOpenMode) { calls.append((id, mode)) }
}

@MainActor
struct ProjectPaletteEntryTests {
    private func projectCommands(_ view: CommandPaletteView) -> [PaletteCommand] {
        view.allCommands.filter { $0.id.hasPrefix("project:") }
    }

    @Test func listsOneEntryPerProjectAndThePicker() throws {
        let fixture = StoreFixture()
        let a = project("Alpha"), b = project("Beta")
        let store = try fixture.store(seeding: [a, b])
        let view = CommandPaletteView(isPresented: .constant(true), store: store)

        let commands = view.allCommands
        #expect(commands.contains { $0.id == "project:\(a.id.uuidString)" && $0.title == "Open Project: Alpha" })
        #expect(commands.contains { $0.id == "project:\(b.id.uuidString)" && $0.title == "Open Project: Beta" })
        #expect(commands.contains { $0.id == "extra:openProjectPicker" && $0.title == "Open Project\u{2026}" })
        #expect(Set(commands.map(\.id)).count == commands.count, "ids stay unique")
    }

    @Test func emptyQueryRowsAreRankedByRecencyWithOpenProjectsLast() throws {
        let fixture = StoreFixture()
        let a = project("Alpha", root: "/tmp"), b = project("Beta", root: "/tmp", lastOpenedAt: 100), c = project("Gamma", root: "/tmp", lastOpenedAt: 300)
        let d = project("Delta", root: "/tmp", lastOpenedAt: 200)
        let store = try fixture.store(seeding: [a, b, c, d])
        _ = try store.openProject(id: c.id, contentFactory: { _ in nil })
        let view = CommandPaletteView(isPresented: .constant(true), store: store)

        #expect(projectCommands(view).map(\.title) == [
            "Open Project: Delta", "Open Project: Beta", "Open Project: Alpha", "Open Project: Gamma",
        ])
    }

    @Test func invokingAProjectEntryOpensItThroughTheSeamWithFocusMode() throws {
        let fixture = StoreFixture()
        let a = project("Alpha"), b = project("Beta")
        let store = try fixture.store(seeding: [a, b])
        let recorder = OpenRecorder()
        let view = CommandPaletteView(
            isPresented: .constant(true), store: store,
            openProject: { recorder.record($0, $1) })

        view.allCommands.first { $0.id == "project:\(b.id.uuidString)" }?.action()

        #expect(recorder.calls.count == 1)
        #expect(recorder.calls.first?.0 == b.id)
        #expect(recorder.calls.first?.1 == .focusExistingOrOpen)
    }

    @Test func opensWaitForTheSheetToFinishDismissing() throws {
        weak var weakStore: AppStateStore?
        do {
            let fixture = StoreFixture()
            let a = project("Alpha")
            let store = try fixture.store(seeding: [a])
            weakStore = store
            let recorder = OpenRecorder()
            var deferred: [@MainActor () -> Void] = []
            defer { deferred.removeAll() }
            let view = CommandPaletteView(
                isPresented: .constant(true), store: store,
                afterDismiss: { deferred.append($0) },
                openProject: { recorder.record($0, $1) })

            view.allCommands.first { $0.id == "project:\(a.id.uuidString)" }?.action()
            #expect(recorder.calls.isEmpty)
            #expect(deferred.count == 1)

            deferred.forEach { $0() }
            #expect(recorder.calls.map(\.0) == [a.id])
        }
        #expect(weakStore == nil, "the store must not outlive the test (#0795)")
    }

    @Test func thePickerEntryHandsTheHostADirectPresentAfterDismiss() throws {
        weak var weakStore: AppStateStore?
        do {
            let fixture = StoreFixture()
            let store = try fixture.store()
            weakStore = store
            var deferred: [@MainActor () -> Void] = []
            defer { deferred.removeAll() }
            var presented = 0
            let view = CommandPaletteView(
                isPresented: .constant(true), store: store,
                afterDismiss: { deferred.append($0) },
                presentProjectPicker: { presented += 1 })

            view.allCommands.first { $0.id == "extra:openProjectPicker" }?.action()
            #expect(presented == 0)
            #expect(deferred.count == 1)

            deferred.forEach { $0() }
            #expect(presented == 1)
        }
        #expect(weakStore == nil, "the store must not outlive the test (#0795)")
    }

    @Test func withNoProjectsStillOffersThePicker() throws {
        let fixture = StoreFixture()
        let store = try fixture.store()
        let view = CommandPaletteView(isPresented: .constant(true), store: store)
        #expect(projectCommands(view).isEmpty)
        #expect(view.allCommands.contains { $0.id == "extra:openProjectPicker" })
    }
}

@MainActor
struct ProjectOpenPresenterTests {
    @Test func cancellingTheTrustSheetShowsNoError() {
        #expect(!ProjectOpenPresenter.shouldAlert(for: ProjectOpenError.cancelled))
        #expect(ProjectOpenPresenter.shouldAlert(for: ProjectOpenError.noWindow))
        #expect(ProjectOpenPresenter.shouldAlert(for: ProjectStoreError.emptyName))
    }

    @Test func aFailedOpenIsShownToThePersonWhoAskedForIt() throws {
        let fixture = StoreFixture()
        let store = try fixture.store()
        let missing = UUID()
        var shown: [Error] = []

        ProjectOpenPresenter.open(id: missing, mode: .focusExistingOrOpen, in: store, showError: { shown.append($0) })

        #expect(shown.count == 1)
        #expect((shown.first as? ProjectOpenError) == .unknownProject(missing))
    }
}

@MainActor
struct ProjectPickerWindowTests {
    private func window(identifier: String?) -> NSWindow {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 50),
                         styleMask: [.titled], backing: .buffered, defer: true)
        w.isReleasedWhenClosed = false
        if let identifier { w.identifier = NSUserInterfaceItemIdentifier(identifier) }
        return w
    }

    @Test func onlyTheTaggedSheetIsThePicker() {
        #expect(AppStateStore.isProjectPickerWindow(window(identifier: ProjectPickerView.windowIdentifier)))
        #expect(!AppStateStore.isProjectPickerWindow(window(identifier: nil)))
        #expect(!AppStateStore.isProjectPickerWindow(window(identifier: "project-editor")))
        #expect(!AppStateStore.isProjectPickerWindow(nil))
    }

    /// Cmd-E in the picker is also Pane > Open View > System Metrics, whose action resolves its window here.
    @Test func menuActionsResolveNoTargetWhileThePickerIsKey() {
        let store = AppStateStore()
        let content = store.windows[0]
        #expect(store.menuTargetWindow(projectEditorIsKey: false, projectPickerIsKey: false)?.id == content.id)
        #expect(store.menuTargetWindow(projectEditorIsKey: false, projectPickerIsKey: true) == nil)
        #expect(store.menuTargetWindow(projectEditorIsKey: true, projectPickerIsKey: false) == nil)
    }
}

@MainActor
struct ProjectPickerViewTests {
    @Test func theSheetLaysOutWithCardsAndWithTheEmptyState() {
        let four = [project("Alpha"), project("Beta"), project("Gamma"), project("Delta")]
        let withOpen = [project("Alpha"), project("Beta"), project("Gamma"), project("Delta"), project("Eps")]
        for (projects, open) in [(four, Set<UUID>()), ([project("Alpha"), project("Beta")], Set<UUID>()), ([], Set<UUID>()), (withOpen, Set([withOpen[1].id, withOpen[4].id]))] {
            let view = ProjectPickerView(
                projects: { projects }, openProjectIDs: { open }, homeDirectory: "/Users/test", flags: FeatureFlags(sharedProjectImages: false),
                folders: LocalFolders(), onAction: { _ in }, onSetShared: { _, _ in }, onCancel: {})
            let host = NSHostingView(rootView: view)
            host.frame = NSRect(x: 0, y: 0, width: 860, height: 600)
            host.layoutSubtreeIfNeeded()
            #expect(host.fittingSize.width > 0)
        }
    }
}

@MainActor
struct ProjectPickerOpenChipLayoutTests {
    private func width(of view: some View) -> CGFloat {
        NSHostingView(rootView: view).fittingSize.width
    }

    private func chip(_ name: String) -> ProjectPickerOpenChipView {
        let card = ProjectPickerModel(projects: [project(name)], openProjectIDs: [], homeDirectory: "/Users/test").cards[0]
        return ProjectPickerOpenChipView(card: card, isSelected: false, onSelect: {}, onSwitch: {}, onAnother: {}, onSetShared: { _ in })
    }

    /// A chip is (860 - 2 * 16 padding - 3 * 10 gaps) / 4, about 199 pt wide.
    /// The fixed part includes the Shared control, so removing it or widening it fails this.
    @Test func aTwelveCharacterNameFitsInsideAChipWithTheSymbolDotSharedAndPlusControls() {
        let chipWidth: CGFloat = (860 - 32 - 30) / 4
        let fixed = width(of: chip(""))
        let name = width(of: Text("Charlie Wood").fontWeight(.semibold).lineLimit(1).fixedSize())
        #expect(fixed + name + 8 <= chipWidth, "fixed \(fixed) + name \(name) must fit \(chipWidth)")
    }
}

struct ProjectRecencyRelativeTextTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func describesDatesRelativeToTheGivenNow() {
        for offset in [12 * 60, 2 * 3600, 86_400] as [TimeInterval] {
            let text = ProjectRecency.relativeOpenedText(now.addingTimeInterval(-offset), now: now)
            #expect(text?.isEmpty == false)
        }
        let minutes = ProjectRecency.relativeOpenedText(now.addingTimeInterval(-12 * 60), now: now)
        let hours = ProjectRecency.relativeOpenedText(now.addingTimeInterval(-2 * 3600), now: now)
        let day = ProjectRecency.relativeOpenedText(now.addingTimeInterval(-86_400), now: now)
        #expect(minutes != hours)
        #expect(day != hours)
    }

    @Test func aNeverOpenedProjectHasNoText() {
        #expect(ProjectRecency.relativeOpenedText(nil, now: now) == nil)
    }
}

/// Open on Server (#0930) in the picker and the File menu.
extension ProjectPickerModelTests {
    private func onServerModel(_ projects: [Project], offered: Bool, mode: Bool = false) -> ProjectPickerModel {
        ProjectPickerModel(projects: projects, openProjectIDs: [], homeDirectory: "/Users/test", offersOnServer: offered, onServerMode: mode)
    }

    @Test func controlReturnOpensOnServerWhenOffered() {
        let a = project("Alpha")
        #expect(onServerModel([a], offered: true).openAction(optionHeld: false, controlHeld: true) == .openOnServer(a.id))
        #expect(onServerModel([a], offered: true).openAction(optionHeld: false) == .open(a.id, .focusExistingOrOpen))
    }

    @Test func controlReturnIsPlainOpenWhenNotOffered() {
        let a = project("Alpha")
        #expect(onServerModel([a], offered: false).openAction(optionHeld: false, controlHeld: true) == .open(a.id, .focusExistingOrOpen))
        #expect(onServerModel([a], offered: false, mode: true).openAction(optionHeld: false) == .open(a.id, .focusExistingOrOpen),
                "on-server mode needs the gate")
    }

    @Test func onServerModeReturnOpensOnServer() {
        let a = project("Alpha")
        let m = onServerModel([a], offered: true, mode: true)
        #expect(m.openAction(optionHeld: false) == .openOnServer(a.id))
        #expect(m.title == "Open a Project on a Remote")
        #expect(m.hint == "\u{21A9} Open Alpha on a remote")
    }

    @Test func optionReturnStillOpensAnotherCopy() {
        let a = project("Alpha")
        #expect(onServerModel([a], offered: true).openAction(optionHeld: true) == .open(a.id, .openNew))
    }

    @Test func onServerHintShownOnlyWhenOffered() {
        let a = project("Alpha")
        #expect(onServerModel([a], offered: true).onServerKeyHint == "\u{2303}\u{21A9} Open on a remote")
        #expect(onServerModel([a], offered: false).onServerKeyHint == nil)
        #expect(onServerModel([a], offered: true, mode: true).onServerKeyHint == nil)
        #expect(onServerModel([a], offered: false).title == "Open a Project")
    }
}

extension ProjectFileMenuModelTests {
    @Test func onServerItemsListProjectsByNameWithoutEditorItems() {
        let zulu = project("Zulu", lastOpenedAt: 90)
        let proj10 = project("proj10", lastOpenedAt: 50)
        let proj2 = project("Proj2")
        let alpha = project("alpha", lastOpenedAt: 95)
        #expect(ProjectFileMenuModel.onServerItems(projects: [zulu, proj10, proj2, alpha], openProjectIDs: [alpha.id]) == [
            .project(id: alpha.id, name: "alpha", symbol: .folder, isOpen: true),
            .project(id: proj2.id, name: "Proj2", symbol: .folder, isOpen: false),
            .project(id: proj10.id, name: "proj10", symbol: .folder, isOpen: false),
            .project(id: zulu.id, name: "Zulu", symbol: .folder, isOpen: false),
        ])
        #expect(ProjectFileMenuModel.onServerItems(projects: [], openProjectIDs: []).isEmpty)
    }

    @Test func onServerItemsKeepRecencyOrderForEqualNames() {
        let older = project("Batty", lastOpenedAt: 10), newer = project("Batty", lastOpenedAt: 80)
        let expected: [ProjectFileMenuModel.Item] = [
            .project(id: newer.id, name: "Batty", symbol: .folder, isOpen: false),
            .project(id: older.id, name: "Batty", symbol: .folder, isOpen: false),
        ]
        #expect(ProjectFileMenuModel.onServerItems(projects: [older, newer], openProjectIDs: []) == expected)
        #expect(ProjectFileMenuModel.onServerItems(projects: [newer, older], openProjectIDs: []) == expected)
    }

    @Test func makeSortsNamesIgnoringCaseAndNumbersByValue() {
        let zulu = project("zulu", lastOpenedAt: 95), proj10 = project("proj10", lastOpenedAt: 90)
        let proj2 = project("proj2", lastOpenedAt: 50), alpha = project("Alpha")
        #expect(ProjectFileMenuModel.make(projects: [zulu, proj10, proj2, alpha], openProjectIDs: []).items == [
            .project(id: alpha.id, name: "Alpha", symbol: .folder, isOpen: false),
            .project(id: proj2.id, name: "proj2", symbol: .folder, isOpen: false),
            .project(id: proj10.id, name: "proj10", symbol: .folder, isOpen: false),
            .project(id: zulu.id, name: "zulu", symbol: .folder, isOpen: false),
            .divider,
            .projects,
            .newProject,
        ])
    }

    @Test func makeKeepsRecencyOrderForEqualNames() {
        let older = project("Batty", lastOpenedAt: 10), newer = project("Batty", lastOpenedAt: 80)
        let expected: [ProjectFileMenuModel.Item] = [
            .project(id: newer.id, name: "Batty", symbol: .folder, isOpen: false),
            .project(id: older.id, name: "Batty", symbol: .folder, isOpen: false),
        ]
        #expect(Array(ProjectFileMenuModel.make(projects: [older, newer], openProjectIDs: []).items.prefix(2)) == expected)
        #expect(Array(ProjectFileMenuModel.make(projects: [newer, older], openProjectIDs: []).items.prefix(2)) == expected)
    }

    @Test func onServerItemsAreMakesProjectItems() {
        let zulu = project("zulu", lastOpenedAt: 95), proj10 = project("proj10", lastOpenedAt: 90)
        let proj2 = project("proj2", lastOpenedAt: 50), alpha = project("Alpha")
        let projects = [zulu, proj10, proj2, alpha]
        let made = ProjectFileMenuModel.make(projects: projects, openProjectIDs: [proj10.id]).items.filter {
            if case .project = $0 { return true }
            return false
        }
        #expect(ProjectFileMenuModel.onServerItems(projects: projects, openProjectIDs: [proj10.id]) == made)
        #expect(made.count == 4)
    }
}
