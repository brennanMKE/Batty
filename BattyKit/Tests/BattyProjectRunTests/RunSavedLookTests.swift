// RunSavedLookTests.swift

@testable import BattyKit
@testable import BattyKitTestSupport
import Foundation
import Testing

/// Where a running Project's backgrounds come from (#1134).
@MainActor
struct RunSavedLookTests {
    private typealias Place = RunArrangement.Place

    private static func look(_ alpha: Double) -> TerminalBackgroundSettings { TerminalBackgroundSettings(imagePath: nil, terminalOpacity: alpha) }
    private static let build = ProjectTab(title: "build", startupCommand: "make  \n", background: look(0.1))
    private static let web = ProjectTab(title: "web", workingDirectory: "src/", startupCommand: "npm start", background: look(0.2))
    private static let docs = ProjectTab(title: "docs", workingDirectory: "docs", background: look(0.3))
    private static let origins = ["a": Place(pane: 0, tab: 0), "b": Place(pane: 0, tab: 1), "c": Place(pane: 1, tab: 0)]
    /// As the server describes what was started from the three.
    private static let shown = [
        RunSavedLook.Tab(slot: "a", pane: 0, command: "make  ", folder: "", name: "build"),
        RunSavedLook.Tab(slot: "b", pane: 0, command: "npm start", folder: "src", name: "web"),
        RunSavedLook.Tab(slot: "c", pane: 1, command: nil, folder: "docs", name: "docs"),
    ]

    private func layout(_ panes: [ProjectPane]) -> ProjectLayout {
        ProjectLayout(root: panes.count == 1 ? .pane(panes[0]) : .split(direction: .horizontal, children: panes.map(ProjectLayoutNode.pane)))
    }

    private func pane(_ tabs: [ProjectTab], _ alpha: Double? = nil) -> ProjectPane { ProjectPane(kind: .terminal, tabs: tabs, background: alpha.map(Self.look)) }

    private var saved: ProjectLayout { layout([pane([Self.build, Self.web], 0.5), pane([Self.docs], 0.6)]) }

    @Test func aTabGetsItsSavedLook() throws {
        // Renamed, and in another order here, with one that was added.
        var shown = Self.shown
        shown[0].name = "renamed"
        shown.swapAt(0, 1)
        shown.insert(.init(slot: "x", pane: 0, command: "make", folder: "", name: "build"), at: 1)
        let look = RunSavedLook(shown, origins: Self.origins, saved: saved)
        #expect(look.tabs == Self.origins && look.panes == [0: 0, 1: 1])
        let dressed = look.dressing(layout([pane([ProjectTab(title: "1"), ProjectTab(title: "2"), ProjectTab(title: "3")]), pane([ProjectTab(title: "4")])])).panes
        #expect(dressed.flatMap(\.tabs).map(\.title) == ["1", "2", "3", "4"])
        #expect(dressed.flatMap(\.tabs).map(\.background?.terminalOpacity) == [0.2, nil, 0.1, 0.3])
        #expect(dressed.map(\.background?.terminalOpacity) == [0.5, 0.6])
    }

    @Test func aReorderedProjectStillFindsTheTab() {
        let moved = layout([pane([Self.docs]), ProjectPane(kind: .gitStatus), pane([Self.web, Self.build], 0.5)])
        let look = RunSavedLook(Self.shown, origins: Self.origins, saved: moved)
        #expect(look.tabs == ["a": Place(pane: 2, tab: 1), "b": Place(pane: 2, tab: 0), "c": Place(pane: 0, tab: 0)])
        #expect(look.panes == [0: 2, 1: 0])
        // Another name, or a server that doesn't name the folder, and nobody knows.
        var unsure = Self.shown
        unsure[0].name = "renamed"
        unsure[1].folder = nil
        #expect(RunSavedLook(unsure, origins: Self.origins, saved: moved).tabs.keys.sorted() == ["c"])
    }

    /// The place then has another Tab, that can't be told from it by command and folder.
    @Test func plainTabsThatChangedPlacesKeepTheirOwn() {
        func tab(_ name: String?, _ alpha: Double) -> ProjectTab { ProjectTab(title: name, background: Self.look(alpha)) }
        let (one, two) = (tab("one", 0.1), tab("two", 0.2))
        func shown(_ names: String?...) -> [RunSavedLook.Tab] { zip(["a", "b"], names).map { .init(slot: $0, pane: 0, folder: "", name: $1) } }
        func looks(_ shown: [RunSavedLook.Tab], _ panes: ProjectPane...) -> [String: Place] { RunSavedLook(shown, origins: Self.origins, saved: layout(panes)).tabs }
        let (first, second) = (Place(pane: 0, tab: 0), Place(pane: 0, tab: 1))
        #expect(looks(shown("one", "two"), pane([one, two])) == ["a": first, "b": second])
        #expect(looks(shown("one", "two"), pane([two, one])) == ["a": second, "b": first])
        // Renamed here, or there: still the one at its place.
        #expect(looks(shown("new", "two"), pane([one, two])) == ["a": first, "b": second])
        #expect(looks(shown("one", "two"), pane([tab("new", 0.1), two])) == ["a": first, "b": second])
        // Renamed as the other one, which stays where it is.
        #expect(looks(shown("two", "two"), pane([one, two])) == ["b": second])
        // The other one took its place, and it has none any more.
        #expect(looks(shown("new", "two"), pane([two])) == ["b": first])
        // Two of that name, elsewhere.
        #expect(looks([shown("one")[0]], pane([two, one, one])) == [:])
    }

    @Test func twoAlikeGetNone() {
        // Two saved ones for one that runs.
        let twice = layout([pane([Self.docs, Self.build]), pane([Self.build])])
        #expect(RunSavedLook([Self.shown[0]], origins: Self.origins, saved: twice).tabs.isEmpty)
        // One saved one for two that run: neither of two that moved, and not a second one besides that at its place.
        var twin = Self.shown[0]
        twin.slot = "b"
        #expect(RunSavedLook([Self.shown[0], twin], origins: Self.origins, saved: layout([pane([Self.docs, Self.docs, Self.build])])).tabs.isEmpty)
        #expect(RunSavedLook([Self.shown[0], twin], origins: Self.origins, saved: layout([pane([Self.build, Self.docs])])).tabs == ["a": Place(pane: 0, tab: 0)])
    }

    @Test func aChangedCommandGetsNone() {
        var build = Self.build, docs = Self.docs
        build.startupCommand = "make all"
        docs.workingDirectory = "guides"
        let look = RunSavedLook(Self.shown, origins: Self.origins, saved: layout([pane([build, Self.web], 0.5), pane([docs], 0.6)]))
        #expect(look.tabs.keys.sorted() == ["b"])
        // The other Tab of the Pane still says which one it is.
        #expect(look.panes == [0: 0])
    }

    /// Without the right to control, or from a Project that runs no commands, there is no command. Before
    /// Belfry 0.4.5 there is no folder.
    @Test func whatTheServerDoesNotSayIsMadeUpForByTheName() {
        var shown = Self.shown
        for index in shown.indices { (shown[index].command, shown[index].folder) = (nil, nil) }
        #expect(RunSavedLook(shown, origins: Self.origins, saved: saved).tabs == Self.origins)
        shown[0].name = "renamed"
        #expect(RunSavedLook(shown, origins: Self.origins, saved: saved).tabs.keys.sorted() == ["b", "c"])
    }

    @Test func aPaneOfTwoOriginsHasNone() {
        var shown = Self.shown
        shown[2].pane = 0
        let look = RunSavedLook(shown, origins: Self.origins, saved: saved)
        #expect(look.tabs == Self.origins && look.panes.isEmpty)
        // Nor one whose Tabs were all added.
        #expect(RunSavedLook([.init(slot: "x", pane: 0, folder: "", name: "build")], origins: Self.origins, saved: saved).panes.isEmpty)
    }

    @Test func foldersAreComparedInsideTheProject() {
        #expect(RunSavedLook.relativeFolder("~/site", in: "~/site") == "")
        #expect(RunSavedLook.relativeFolder("~/site/a/b", in: "~/site") == "a/b")
        #expect(RunSavedLook.relativeFolder("/usr", in: "/") == "usr")
        #expect(RunSavedLook.relativeFolder("~/site2", in: "~/site") == nil)
    }
}
