// ProjectRebaseTests.swift

import BattyXPCCore
import Foundation
import Testing
@testable import BattyKit

/// The pure part of bringing an edited Project up to date with the stored one.
@MainActor
struct ProjectRebaseTests {
    private typealias Edit = (inout Project) -> Void

    private static let hosted = ProjectTabImage.custom(digest: String(repeating: "a", count: 64), name: "Waves")
    private static let pin = String(repeating: "ab", count: 32)

    /// Non-default everywhere: Terminal, Git Status, Logs and a kind this
    /// build doesn't know.
    private func base() -> Project {
        let first = ProjectTab(title: "one", workingDirectory: "api", startupCommand: "make", background: projectBackgroundValue(path: nil), image: Self.hosted)
        let second = ProjectTab(title: "two", workingDirectory: "web", startupCommand: "npm start")
        let unknown = UnrecognizedProjectPane(kind: "future", object: ["kind": .string("future"), "size": .int(3)])
        let layout = ProjectLayout(
            root: .split(direction: .horizontal, children: [
                .pane(ProjectPane(kind: .terminal, tabs: [first, second], background: secondBackgroundValue(path: nil), activeTab: 1)),
                .pane(ProjectPane(kind: .gitStatus, repositoryPath: "repo")),
                .pane(ProjectPane(kind: .logs, logPredicate: "process == \"a\"", logLevel: "info")),
                .pane(ProjectPane(unrecognized: unknown)),
            ]),
            focusedSlot: 1, splitFractions: [[0.4, 0.2, 0.2, 0.2]])
        return Project(
            name: "Site", rootPath: "/tmp/site", color: .teal, symbol: .chip, layout: layout, runStartupCommandsOnOpen: true,
            approvedCommandsHash: "approved", lastOpenedAt: Date(timeIntervalSince1970: 1_000), isShared: true,
            modifiedAt: Date(timeIntervalSince1970: 2_000), background: projectBackgroundValue(path: nil),
            theme: ThemePair(dark: "Dracula", light: nil), notificationsMuted: true, paneListExpanded: true,
            remote: ProjectRemote(serverKeyHash: Self.pin, serverName: "gordon", rootPath: "~/site"), opensOn: .remote)
    }

    private static func editPane(_ slot: Int, of project: inout Project, _ change: (inout ProjectPane) -> Void) {
        var panes = project.layout.panes
        change(&panes[slot])
        project.layout.root = project.layout.root.withPanes(panes)
    }

    private static func pane(_ slot: Int, _ change: @escaping (inout ProjectPane) -> Void) -> Edit {
        { editPane(slot, of: &$0, change) }
    }

    /// Two different edits of each group.
    private static let edits: [(group: ProjectRebaseGroup, one: Edit, other: Edit)] = [
        (.name, { $0.name = "Here" }, { $0.name = "There" }),
        (.root, { $0.rootPath = "/tmp/here" }, { $0.rootPath = "/tmp/there" }),
        (.color, { $0.color = .orange }, { $0.customColorHex = "#123456" }),
        (.symbol, { $0.symbol = .hammer }, { $0.customSymbolName = "leaf.fill" }),
        (.theme, { $0.theme = nil }, { $0.theme = ThemePair(dark: "Dracula", light: "TokyoNight Day") }),
        (.remote, { $0.opensOn = .thisMac }, { $0.remote?.rootPath = "~/there" }),
        (.background, { $0.background = nil }, { $0.background = secondBackgroundValue(path: nil) }),
        (.layout, { $0.layout = .preset(.threeRows) }, { $0.layout = .preset(.twoByTwoGrid) }),
        (.repository(slot: 1), pane(1) { $0.repositoryPath = "here" }, pane(1) { $0.repositoryPath = "there" }),
        (.logs(slot: 2), pane(2) { $0.logLevel = "debug" }, pane(2) { $0.logPredicate = "process == \"b\"" }),
        (.unrecognizedPane(slot: 3),
         pane(3) { $0.unrecognized?.object["size"] = .int(4) }, pane(3) { $0.unrecognized?.object["size"] = .int(5) }),
        (.paneBackground(slot: 0), pane(0) { $0.background = nil }, pane(0) { $0.background = projectBackgroundValue(path: nil) }),
        (.tabTitle(slot: 0, tab: 0), pane(0) { $0.tabs[0].title = "here" }, pane(0) { $0.tabs[0].title = "there" }),
        (.tabFolderAndCommand(slot: 0, tab: 0), pane(0) { $0.tabs[0].workingDirectory = "here" }, pane(0) { $0.tabs[0].workingDirectory = "there" }),
        (.tabFolderAndCommand(slot: 0, tab: 1), pane(0) { $0.tabs[1].startupCommand = "here" }, pane(0) { $0.tabs[1].startupCommand = nil }),
        (.tabBackground(slot: 0, tab: 0),
         pane(0) { $0.tabs[0].background = secondBackgroundValue(path: nil) },
         pane(0) { $0.tabs[0].background = $0.tabs[0].background?.withTerminalOpacity(0.9) }),
    ]

    /// Booleans have only one other value, so both sides can't differ.
    private static let toggles: [Edit] = [
        { $0.layout.splitFractions = [[0.1, 0.3, 0.3, 0.3]] },
        { $0.isShared = false },
        { $0.runStartupCommandsOnOpen = false },
        { $0.notificationsMuted = false },
        { $0.paneListExpanded = false },
        pane(0) { $0.isHidden = true },
    ]

    private static var everyEdit: [Edit] { edits.map { $0.one } + edits.map { $0.other } + toggles }

    private func edited(_ project: Project, _ edit: Edit) -> Project {
        var copy = project
        edit(&copy)
        return copy
    }

    @Test func eachGroupTakesTheStoredValueWhenTheDraftLeftItAlone() {
        let base = base()
        for edit in Self.everyEdit {
            let stored = edited(base, edit)
            #expect(stored != base)
            let result = base.rebased(from: base, onto: stored)
            #expect(result.project == stored)
            #expect(result.conflicts.isEmpty)
        }
    }

    @Test func eachGroupKeepsTheDraftsEdit() {
        let base = base()
        for edit in Self.everyEdit {
            let own = edited(base, edit)
            let result = own.rebased(from: base, onto: base)
            #expect(result.project == own)
            #expect(result.conflicts.isEmpty)
        }
    }

    @Test func bothChangedAlikeIsNoConflict() {
        let base = base()
        for edit in Self.everyEdit {
            let changed = edited(base, edit)
            let result = changed.rebased(from: base, onto: changed)
            #expect(result.project == changed)
            #expect(result.conflicts.isEmpty)
        }
    }

    @Test func bothChangedDifferentlyKeepsTheDraftAndSaysSo() {
        let base = base()
        for (group, one, other) in Self.edits {
            let own = edited(base, one)
            let stored = edited(base, other)
            #expect(own != stored)
            let result = own.rebased(from: base, onto: stored)
            #expect(result.project == own, "\(group)")
            #expect(result.conflicts == [group])
        }
    }

    @Test func inOneStructureEachTabFieldIsItsOwn() {
        let base = base()
        let own = edited(base, Self.pane(0) { $0.tabs[0].title = "here" })
        let stored = edited(base, Self.pane(0) {
            $0.tabs[0].startupCommand = "make test"
            $0.tabs[1].workingDirectory = "docs"
        })
        let result = own.rebased(from: base, onto: stored)
        #expect(result.conflicts.isEmpty)
        #expect(result.project.layout.panes[0].tabs.map(\.title) == ["here", "two"])
        #expect(result.project.layout.panes[0].tabs.map(\.startupCommand) == ["make test", "npm start"])
        #expect(result.project.layout.panes[0].tabs.map(\.workingDirectory) == ["api", "docs"])
    }

    /// One side added a Tab, the other edited one in place that is still
    /// there: both are kept, whichever side is the draft's.
    @Test func anInPlaceEditFollowsItsTabWhenTabsWereAdded() {
        let base = base()
        let grown = edited(base, Self.pane(0) { $0.tabs.insert(ProjectTab(title: "three", startupCommand: "htop"), at: 0) })
        let changed = edited(base, Self.pane(0) {
            $0.tabs[0].title = "here"
            $0.tabs[1].startupCommand = "npm test"
        })
        for (own, stored) in [(grown, changed), (changed, grown)] {
            let result = own.rebased(from: base, onto: stored)
            #expect(result.conflicts.isEmpty)
            #expect(result.project.layout.panes[0].tabs.map(\.title) == ["three", "here", "two"])
            #expect(result.project.layout.panes[0].tabs.map(\.startupCommand) == ["htop", "make", "npm test"])
        }
    }

    @Test func anInPlaceEditFollowsItsTabWhenAnEarlierTabWasRemovedOrTheyTradedPlaces() {
        let base = base()
        let own = edited(base, Self.pane(0) { $0.tabs[1].startupCommand = "npm test" })
        let removed = own.rebased(from: base, onto: edited(base, Self.pane(0) { $0.tabs.removeFirst() }))
        #expect(removed.conflicts.isEmpty)
        #expect(removed.project.layout.panes[0].tabs == [ProjectTab(title: "two", workingDirectory: "web", startupCommand: "npm test")])

        let swapped = own.rebased(from: base, onto: edited(base, Self.pane(0) { $0.tabs.swapAt(0, 1) }))
        #expect(swapped.conflicts.isEmpty)
        #expect(swapped.project.layout.panes[0].tabs.map(\.title) == ["two", "one"])
        #expect(swapped.project.layout.panes[0].tabs.map(\.startupCommand) == ["npm test", "make"])
    }

    @Test func anEditOfATabThatIsGoneIsAConflict() {
        let base = base()
        let own = edited(base, Self.pane(0) { $0.tabs[0].startupCommand = "make test" })
        let stored = edited(base, Self.pane(0) { $0.tabs.removeFirst() })
        let result = own.rebased(from: base, onto: stored)
        #expect(result.project.layout == own.layout)
        #expect(result.conflicts == [.layout])
    }

    /// The new Tab has the edited one's title and folder: either could be it.
    @Test func anEditOfATabThatNowHasATwinIsAConflict() {
        let base = base()
        let own = edited(base, Self.pane(0) { $0.tabs[1].startupCommand = "npm test" })
        let stored = edited(base, Self.pane(0) { $0.tabs.append(ProjectTab(title: "two", workingDirectory: "web")) })
        let result = own.rebased(from: base, onto: stored)
        #expect(result.project.layout == own.layout)
        #expect(result.conflicts == [.layout])
    }

    /// Only the commands of Tabs are put into another arrangement, not what
    /// belongs to a Pane.
    @Test func anEditOfAPaneIsAConflictWithAnotherArrangement() {
        let base = base()
        let own = edited(base, Self.pane(1) { $0.repositoryPath = "here" })
        let stored = edited(base, Self.pane(0) { $0.tabs.append(ProjectTab(title: "three")) })
        #expect(own.rebased(from: base, onto: stored).conflicts == [.layout])
    }

    /// A Session nearly always has its own sizes: they are no edit of the
    /// layout, also when the other side has other Splits.
    @Test func sizesNeverConflict() {
        let base = base()
        let own = edited(base) {
            $0.layout.splitFractions = [[0.1, 0.3, 0.3, 0.3]]
            $0.layout.focusedSlot = 2
        }
        let sized = own.rebased(from: base, onto: edited(base) { $0.layout.splitFractions = [[0.7, 0.1, 0.1, 0.1]] })
        #expect(sized.conflicts.isEmpty)
        #expect(sized.project.layout.splitFractions == [[0.1, 0.3, 0.3, 0.3]])

        let stored = edited(base) { $0.layout = .preset(.threeRows) }
        let split = own.rebased(from: base, onto: stored)
        #expect(split.conflicts.isEmpty)
        #expect(split.project.layout == stored.layout)
    }

    @Test func aSettledConflictIsNoLongerOne() {
        let base = base()
        for (group, one, other) in Self.edits {
            let own = edited(base, one)
            let stored = edited(base, other)
            #expect(own.groups([group], stillDifferingFrom: stored) == [group])
            #expect(stored.groups([group], stillDifferingFrom: stored).isEmpty)
            let taken = own.taking([group], from: stored)
            #expect(taken.groups([group], stillDifferingFrom: stored).isEmpty, "\(group)")
        }
    }

    /// The question about one Tab becomes one about the layout when the Tabs
    /// aren't certainly the same any more.
    @Test func aConflictInATabThatIsGoneIsAboutTheLayout() {
        let base = base()
        let own = edited(base, Self.pane(0) { $0.tabs.removeFirst() })
        #expect(own.groups([.tabTitle(slot: 0, tab: 0)], stillDifferingFrom: base) == [.layout])
    }

    /// The image was removed or replaced there, the opacity changed here.
    @Test func anImageThatAloneChangedIsNoConflictWithTheOpacity() {
        var base = base()
        base.background = projectBackgroundValue(path: "/images/old.png")
        let own = edited(base) { $0.background = $0.background?.withTerminalOpacity(0.9) }
        for path in [nil, "/images/new.png"] as [String?] {
            let result = own.rebased(from: base, onto: edited(base) { $0.background = $0.background?.withImagePath(path) })
            #expect(result.conflicts.isEmpty)
            #expect(result.project.background == own.background?.withImagePath(path))
        }
        // Another image on both sides is one.
        let picked = edited(base) { $0.background = $0.background?.withImagePath("/images/mine.png") }
        let result = picked.rebased(from: base, onto: edited(base) { $0.background = $0.background?.withImagePath("/images/new.png") })
        #expect(result.conflicts == [.background])
        #expect(result.project.background == picked.background)
    }

    // MARK: - Commands stay with their Tab and folder

    private func tab(_ title: String?, _ folder: String, _ command: String?) -> ProjectTab {
        ProjectTab(title: title, workingDirectory: folder, startupCommand: command)
    }

    private func rebased(_ base: [ProjectTab], own: [ProjectTab], stored: [ProjectTab]) -> (tabs: [ProjectTab], conflicts: Set<ProjectRebaseGroup>) {
        func project(_ tabs: [ProjectTab]) -> Project {
            var project = self.base()
            project.layout = ProjectLayout(root: .pane(.terminal(tabs: tabs)))
            return project
        }
        let result = project(own).rebased(from: project(base), onto: project(stored))
        return (result.project.layout.panes[0].tabs, result.conflicts)
    }

    @Test func aCommandEditedHereNeverMovesToAFolderChosenThere() {
        let own = [tab("a", "api", "rm -rf dist")]
        let result = rebased([tab("a", "api", "make")], own: own, stored: [tab("a", "web", "make")])
        #expect(result.tabs == own)
        #expect(result.conflicts == [.tabFolderAndCommand(slot: 0, tab: 0)])
    }

    @Test func aCommandEditedHereNeverReachesATabThatReplacedItsOwn() {
        let first = tab("a", "api", "make")
        let own = [first, tab("web", "web", "npm run dev")]
        let result = rebased([first, tab("web", "web", "npm start")], own: own, stored: [first, tab("db", "db", "make migrate")])
        #expect(result.tabs == own)
        #expect(result.conflicts == [.layout])
    }

    @Test func aFolderChosenHereNeverTakesTheCommandOfAnAddedTab() {
        let claude = tab(nil, ".", "claude")
        let own = [claude, tab("server", "web", "npm start")]
        let result = rebased([claude, tab(nil, ".", "npm start")], own: own, stored: [tab(nil, ".", "npm start"), tab(nil, ".", "htop")])
        #expect(result.tabs == own)
        #expect(result.conflicts == [.layout])
    }

    @Test func aCommandBothSidesHaveNeverDisappears() {
        let npm = tab(nil, ".", "npm start")
        let own = [tab(nil, ".", "claude -c"), npm]
        let result = rebased([tab(nil, ".", "claude"), npm], own: own, stored: [npm, tab(nil, ".", "htop")])
        #expect(result.tabs == own)
        #expect(result.conflicts == [.layout])
    }

    /// The Tabs have titles, so only the command tells that it moved.
    @Test func aCommandThatMovedToAnotherTabIsAnotherArrangement() {
        let base = [tab("a", ".", "claude"), tab("b", "web", "npm start")]
        let own = [tab("a", ".", "claude -c"), base[1]]
        let result = rebased(base, own: own, stored: [tab("a", ".", "npm start"), tab("b", "web", "htop")])
        #expect(result.tabs == own)
        #expect(result.conflicts == [.layout])
    }

    /// Two Tabs had one command and each side dropped another of them.
    @Test func aCommandDroppedFromADifferentTabOnEachSideIsKept() {
        let base = [tab("a", ".", "make"), tab("b", "web", "make")]
        let own = [base[0], tab("b", "web", nil)]
        let result = rebased(base, own: own, stored: [tab("a", ".", nil), base[1]])
        #expect(result.tabs == own)
        #expect(result.conflicts == [.layout])
    }

    /// Untitled Tabs in one folder: either could be either, so nothing is combined.
    @Test func tabsThatLookAlikeAreNeverCombined() {
        let base = [tab(nil, ".", nil), tab(nil, ".", nil)]
        let own = [tab("here", ".", nil), base[1]]
        let stored = [tab(nil, ".", "make"), base[1]]
        let both = rebased(base, own: own, stored: stored)
        #expect(both.tabs == own)
        #expect(both.conflicts == [.layout])

        let onlyStored = rebased(base, own: base, stored: stored)
        #expect(onlyStored.tabs == stored)
        #expect(onlyStored.conflicts.isEmpty)
    }

    /// Sizes and focus belong to the Splits, so a Session that only differs in
    /// them still takes the stored Tabs.
    @Test func sizesAndFocusAreKeptWhenTheStoredTabsAreTaken() {
        var base = base()
        let alike = ProjectLayoutNode.pane(.terminal(tabs: [ProjectTab(), ProjectTab()]))
        base.layout = ProjectLayout(root: .split(direction: .horizontal, children: [alike, alike]), splitFractions: [[0.5, 0.5]])
        let own = edited(base) {
            $0.layout.splitFractions = [[0.3, 0.7]]
            $0.layout.focusedSlot = 1
            Self.editPane(1, of: &$0) { $0.activeTab = 1 }
        }
        let stored = edited(base, Self.pane(0) { $0.tabs[1].startupCommand = "claude" })
        let result = own.rebased(from: base, onto: stored)
        #expect(result.conflicts.isEmpty)
        #expect(result.project.layout == edited(own, Self.pane(0) { $0.tabs[1].startupCommand = "claude" }).layout)
    }

    private struct SeededGenerator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// Small vocabularies, so that Tabs often look alike and commands repeat.
    private func randomTab(_ random: inout SeededGenerator) -> ProjectTab {
        tab([nil, "a", "b", "c"].randomElement(using: &random)!, [".", "x", "y"].randomElement(using: &random)!,
            [nil, "p", "q", "r", "s"].randomElement(using: &random)!)
    }

    private func randomlyEdited(_ panes: [[ProjectTab]], _ random: inout SeededGenerator) -> [[ProjectTab]] {
        var panes = panes
        for _ in 0..<Int.random(in: 0...3, using: &random) {
            let slot = panes.indices.randomElement(using: &random)!
            let index = panes[slot].indices.randomElement(using: &random)!
            let new = randomTab(&random)
            switch Int.random(in: 0..<7, using: &random) {
            case 0: panes[slot][index].title = new.title
            case 1: panes[slot][index].workingDirectory = new.workingDirectory
            case 2, 3: panes[slot][index].startupCommand = new.startupCommand
            case 4: panes[slot].append(new)
            case 5:
                guard panes[slot].count > 1 else { continue }
                panes[slot].remove(at: index)
            default:
                let other = panes.indices.randomElement(using: &random)!
                let place = panes[other].indices.randomElement(using: &random)!
                let moved = panes[slot][index]
                panes[slot][index] = panes[other][place]
                panes[other][place] = moved
            }
        }
        return panes
    }

    @Test func noRebaseMixesAFolderAndACommandOrLosesOneSilently() {
        struct Pair: Hashable { let folder: String, command: String? }
        var random = SeededGenerator(state: 1_166)
        let template = base()
        func project(_ panes: [[ProjectTab]]) -> Project {
            var project = template
            let nodes = panes.map { ProjectLayoutNode.pane(.terminal(tabs: $0)) }
            project.layout = ProjectLayout(root: nodes.count == 1 ? nodes[0] : .split(direction: .horizontal, children: nodes))
            return project
        }
        func tabs(_ project: Project) -> [ProjectTab] { project.layout.panes.flatMap(\.tabs) }
        func pairs(_ project: Project) -> Set<Pair> { Set(tabs(project).map { Pair(folder: $0.workingDirectory, command: $0.startupCommand) }) }
        func commands(_ project: Project) -> Set<String> { Set(tabs(project).compactMap(\.startupCommand)) }

        var failures: [String] = []
        var (combined, conflicting) = (0, 0)
        for round in 0..<6_000 {
            let start = (0..<Int.random(in: 1...2, using: &random)).map { _ in
                (0..<Int.random(in: 1...3, using: &random)).map { _ in randomTab(&random) }
            }
            let base = project(start)
            let own = project(randomlyEdited(start, &random))
            let stored = project(randomlyEdited(start, &random))
            let (result, conflicts) = own.rebased(from: base, onto: stored)
            if result.layout != own.layout, result.layout != stored.layout { combined += 1 }
            if !conflicts.isEmpty { conflicting += 1 }

            let description = "round \(round): \(tabs(base)) own \(tabs(own)) stored \(tabs(stored)) result \(tabs(result)) \(conflicts)"
            if !pairs(result).isSubset(of: pairs(own).union(pairs(stored))) { failures.append("mixed, " + description) }
            for command in commands(own).union(commands(stored)).subtracting(commands(result)) where !conflicts.contains(.layout) {
                let isReported = conflicts.contains { group in
                    guard case .tabFolderAndCommand(let slot, let index) = group else { return false }
                    return stored.layout.panes[slot].tabs[index].startupCommand == command
                }
                // One side cleared or replaced it, and the other left it as it was.
                let wasRemoved = commands(base).contains(command) && !(commands(own).contains(command) && commands(stored).contains(command))
                if !isReported, !wasRemoved { failures.append("lost \(command), " + description) }
            }
        }
        #expect(failures.isEmpty, "\(failures.count) failures, first: \(failures.first ?? "")")
        #expect(combined > 100, "the rounds must reach the combining code: \(combined)")
        #expect(conflicting > 100, "\(conflicting)")
    }

    /// One side only rearranged its Tabs, by a swap or by closing one and adding
    /// another; the other side only edited one in place. The edit may only go
    /// to the one Tab that still is exactly what it was, wherever it is now.
    /// Otherwise one layout is taken whole and it is reported.
    @Test func anEditReachesOnlyItsOwnTabInARearrangedLayout() {
        var followed = 0
        var random = SeededGenerator(state: 6_611)
        var failures: [String] = []
        for round in 0..<3_000 {
            let start = (0..<Int.random(in: 2...3, using: &random)).map { _ in randomTab(&random) }
            var rearranged = start
            if Bool.random(using: &random) {
                rearranged.swapAt(0, start.count - 1)
            } else {
                rearranged.removeFirst()
                rearranged.append(randomTab(&random))
            }
            var edited = start
            let index = start.indices.randomElement(using: &random)!
            let new = randomTab(&random)
            switch Int.random(in: 0..<3, using: &random) {
            case 0: edited[index].title = new.title
            case 1: edited[index].workingDirectory = new.workingDirectory
            default: edited[index].startupCommand = new.startupCommand
            }
            let ownIsEdited = Bool.random(using: &random)
            let (own, stored) = ownIsEdited ? (edited, rearranged) : (rearranged, edited)
            let result = rebased(start, own: own, stored: stored)
            let places = rearranged.indices.filter { rearranged[$0] == start[index] }
            var expected = rearranged
            if places.count == 1 { expected[places[0]] = edited[index] }
            let isFollowed = places.count == 1 && result.tabs == expected && result.conflicts.isEmpty
            if isFollowed, result.tabs != own, result.tabs != stored { followed += 1 }
            if !isFollowed, result.tabs != own, result.tabs != stored { failures.append("round \(round): \(start) own \(own) stored \(stored) result \(result)") }
            if !isFollowed, own != start, stored != start, own != stored, result.conflicts.isEmpty { failures.append("unreported, round \(round): \(start) own \(own) stored \(stored)") }
        }
        #expect(followed > 100, "\(followed)")
        #expect(failures.isEmpty, "\(failures.count) failures, first: \(failures.first ?? "")")
    }

    /// Two changes of the other side, one after the other, with Tabs added,
    /// removed, moved and edited. Titles tell the Tabs apart here. What is saved
    /// without a question never replaces a folder and command that the other
    /// side had changed too, nor brings back a Tab it had removed.
    @Test func noLaterChangeMakesAConflictForgotten() {
        var random = SeededGenerator(state: 1_167)
        var failures: [String] = []
        var (survived, silent) = (0, 0)
        func project(_ tabs: [ProjectTab]) -> Project {
            var project = self.base()
            project.layout = ProjectLayout(root: .pane(.terminal(tabs: tabs)))
            return project
        }
        func pair(_ tab: ProjectTab) -> [String] { [tab.workingDirectory, tab.startupCommand ?? ""] }
        func changedPair(_ tab: inout ProjectTab) {
            let new = randomTab(&random)
            if Bool.random(using: &random) { tab.workingDirectory = new.workingDirectory } else { tab.startupCommand = new.startupCommand }
        }
        for round in 0..<4_000 {
            let start = (0..<Int.random(in: 2...4, using: &random)).map { index in
                var tab = randomTab(&random)
                tab.title = "t\(index)"
                return tab
            }
            var draft = ProjectDraft(stored: project(start))
            var own = start
            for _ in 0..<Int.random(in: 1...2, using: &random) { changedPair(&own[own.indices.randomElement(using: &random)!]) }
            draft.layout.root = .pane(.terminal(tabs: own))

            var theirs = start
            var conflicts: Set<ProjectRebaseGroup> = []
            var hadConflict = false
            for step in 0..<2 {
                for change in 0..<Int.random(in: 1...2, using: &random) {
                    let index = theirs.indices.randomElement(using: &random)!
                    switch Int.random(in: 0..<6, using: &random) {
                    case 0, 1, 2: changedPair(&theirs[index])
                    case 3:
                        var new = randomTab(&random)
                        new.title = "new\(step)\(change)"
                        theirs.insert(new, at: index)
                    case 4: if theirs.count > 1 { theirs.remove(at: index) }
                    default: theirs.swapAt(index, theirs.indices.randomElement(using: &random)!)
                    }
                }
                draft.rebase(onto: project(theirs), conflicts: &conflicts)
                if step == 0 { hadConflict = !draft.open(conflicts).isEmpty }
            }
            let open = draft.open(conflicts)
            if hadConflict, !open.isEmpty { survived += 1 }
            guard open.isEmpty else { continue }
            silent += 1
            let result = draft.makeProject().layout.panes[0].tabs
            for (index, before) in start.enumerated() {
                let now = theirs.first { $0.title == before.title }
                let saved = result.first { $0.title == before.title }
                let isOverwritten = if let now {
                    pair(now) != pair(before) && saved.map(pair) != pair(now)
                } else {
                    saved != nil
                }
                if isOverwritten { failures.append("round \(round), Tab \(index): \(start) own \(own) theirs \(theirs) result \(result) \(conflicts)") }
            }
        }
        #expect(failures.isEmpty, "\(failures.count) failures, first: \(failures.first ?? "")")
        #expect(survived > 100, "\(survived)")
        #expect(silent > 100, "\(silent)")
    }

    @Test func anArrivingImagePathIsNoEdit() {
        let digest = String(repeating: "b", count: 64)
        let path = "/images/\(digest)/Waves.png"
        var base = base()
        base.sharedImage = .named(digest: digest, name: "Waves")
        let own = edited(base) {
            $0.background = $0.background?.withTerminalOpacity(0.9)
            Self.editPane(0, of: &$0) { $0.tabs[0].background = $0.tabs[0].background?.withTerminalOpacity(0.8) }
        }
        let stored = edited(base) {
            $0.background = $0.background?.withImagePath(path)
            Self.editPane(0, of: &$0) { $0.tabs[0].background = $0.tabs[0].background?.withImagePath("/tabs/waves.png") }
        }
        let result = own.rebased(from: base, onto: stored)
        #expect(result.conflicts.isEmpty)
        #expect(result.project.background == own.background?.withImagePath(path))
        #expect(result.project.layout.panes[0].tabs[0].background == own.layout.panes[0].tabs[0].background?.withImagePath("/tabs/waves.png"))
    }

    @Test func focusActiveTabAndPaneListNeverConflict() {
        var base = base()
        base.paneListExpanded = false
        base.layout.focusedSlot = nil
        let own = edited(base) {
            $0.paneListExpanded = true
            $0.layout.focusedSlot = 2
            Self.editPane(0, of: &$0) { $0.activeTab = nil }
        }
        let stored = edited(base) {
            $0.paneListExpanded = true
            $0.layout.focusedSlot = 3
            Self.editPane(0, of: &$0) { $0.activeTab = 2 }
        }
        let result = own.rebased(from: base, onto: stored)
        #expect(result.project == own)
        #expect(result.conflicts.isEmpty)
    }

    @Test func deviceStateIsAlwaysTheStoredOne() {
        let base = base()
        let own = edited(base) {
            $0.approvedCommandsHash = "own"
            $0.lastOpenedAt = nil
            $0.modifiedAt = nil
        }
        let stored = edited(base) {
            $0.approvedCommandsHash = nil
            $0.lastOpenedAt = Date(timeIntervalSince1970: 3_000)
            $0.modifiedAt = Date(timeIntervalSince1970: 4_000)
        }
        let result = own.rebased(from: base, onto: stored)
        #expect(result.project == stored)
        #expect(result.conflicts.isEmpty)
    }

    @Test func theSecondApprovalIsTheStoredOne() {
        let base = edited(base()) { $0.approvedHereHash = "base" }
        let own = edited(base) { $0.approvedHereHash = "own" }
        let stored = edited(base) { $0.approvedHereHash = "stored" }
        #expect(own.rebased(from: base, onto: stored).project.approvedHereHash == "stored")
    }

    /// Names every stored field, so one that is added without a place in the
    /// rebase fails here.
    @Test func everyStoredFieldIsInAGroup() throws {
        var base = base()
        base.layout.preset = .threeRows
        let stored = edited(base) {
            $0.name = "There"
            $0.sharedName = "Elsewhere"
            $0.rootPath = "/tmp/there"
            $0.color = .orange
            $0.customColorHex = "#123456"
            $0.symbol = .folder
            $0.customSymbolName = "leaf.fill"
            $0.runStartupCommandsOnOpen = false
            $0.approvedCommandsHash = "other"
            $0.approvedHereHash = "other here"
            $0.lastOpenedAt = nil
            $0.isShared = false
            $0.modifiedAt = nil
            $0.background = secondBackgroundValue(path: nil)
            $0.sharedImage = .removed
            $0.theme = nil
            $0.notificationsMuted = false
            $0.paneListExpanded = false
            $0.remote?.rootPath = "~/there"
            $0.opensOn = .thisMac
            $0.layout.preset = nil
            $0.layout.focusedSlot = 2
            $0.layout.splitFractions = nil
            Self.editPane(0, of: &$0) {
                $0.isHidden = true
                $0.activeTab = nil
                $0.background = projectBackgroundValue(path: nil)
                $0.image = Self.hosted
                $0.tabs[0] = ProjectTab(title: "there", workingDirectory: "api", startupCommand: "there", background: secondBackgroundValue(path: nil))
                $0.tabs[1].workingDirectory = "there"
            }
            Self.editPane(1, of: &$0) { $0.repositoryPath = "there" }
            Self.editPane(2, of: &$0) {
                $0.logPredicate = "process == \"b\""
                $0.logLevel = "debug"
            }
            Self.editPane(3, of: &$0) { $0.unrecognized?.object["size"] = .int(9) }
        }

        func fields(_ value: Any) -> [String: String] {
            var result: [String: String] = [:]
            for child in Mirror(reflecting: value).children { result[child.label ?? ""] = String(reflecting: child.value) }
            return result
        }
        func unchanged(_ one: Any, _ other: Any) -> Set<String> {
            let (one, other) = (fields(one), fields(other))
            return Set(one.keys.filter { one[$0] == other[$0] })
        }
        #expect(unchanged(base, stored) == ["id"])
        #expect(unchanged(base.layout, stored.layout) == [])
        let panes = zip(base.layout.panes, stored.layout.panes).map { unchanged($0, $1) }
        let first = try #require(panes.first)
        #expect(panes.dropFirst().reduce(first) { $0.intersection($1) } == ["kind"])
        let tabs = zip(base.layout.panes[0].tabs, stored.layout.panes[0].tabs).map { unchanged($0, $1) }
        #expect(tabs[0].intersection(tabs[1]) == [])
        #expect(stored.layout.hasCertainlySameTabs(as: base.layout), "each field is taken on its own")

        let result = base.rebased(from: base, onto: stored)
        #expect(result.project == stored)
        #expect(result.conflicts.isEmpty)
    }
}
