// RunAttachPlanTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import Testing

@MainActor
struct RunAttachPlanTests {
    private typealias Fixtures = RunningProjectFixtures

    private func plan(_ slots: [RunSlot], _ root: RunArrangement.Node? = nil, titles: [String: String] = [:], terminals: [TerminalInfo] = [],
                      saved: ProjectLayout? = nil) -> RunAttachPlan {
        RunAttachPlan.make(run: Fixtures.run(slots), terminals: terminals, arrangement: root.map { RunArrangement(root: $0, titles: titles) }, savedLayout: saved)
    }

    private func titles(_ plan: RunAttachPlan) -> [String?] { plan.layout?.panes.flatMap(\.tabs).map(\.title) ?? [] }

    @Test func fourRunningTerminalsMakeFourTabs() {
        let plan = plan(["a", "b", "c", "d"].map { Fixtures.running($0, "Tab \($0)") })
        #expect(Fixtures.slots(plan) == [["a", "b", "c", "d"]])
        #expect(plan.tabs.map(\.terminalID) == ["t-a", "t-b", "t-c", "t-d"])
        #expect(titles(plan) == ["Tab a", "Tab b", "Tab c", "Tab d"])
        #expect(plan.layout?.panes.flatMap(\.tabs).allSatisfy { $0.startupCommand == nil && $0.background == nil } == true)
    }

    /// The four layout changes that gave a Tab another Tab's terminal when
    /// they were found by position.
    @Test func reorderedAddedAndRemovedTabsKeepTheirTerminals() {
        let all = ["a", "b", "c"].map { Fixtures.running($0, $0.uppercased()) }
        func terminals(_ plan: RunAttachPlan) -> [String: String?] { Dictionary(uniqueKeysWithValues: plan.tabs.map { ($0.slot, $0.terminalID) }) }

        let removed = plan(Array(all.dropFirst()), Fixtures.terminals("a", "b", "c"))
        #expect(Fixtures.slots(removed) == [["b", "c"]])
        #expect(titles(removed) == ["B", "C"])
        let moved = plan(all, Fixtures.terminals("c", "a", "b"))
        #expect(Fixtures.slots(moved) == [["c", "a", "b"]])
        #expect(titles(moved) == ["C", "A", "B"])
        let added = plan(all + [Fixtures.running("d", "D")], Fixtures.terminals("a", "d", "b", "c"))
        #expect(Fixtures.slots(added) == [["a", "d", "b", "c"]])
        #expect(titles(added) == ["A", "D", "B", "C"])
        let split = plan(all, Fixtures.split(.horizontal, [Fixtures.terminals("a"), Fixtures.terminals("c"), Fixtures.terminals("b")]))
        #expect(Fixtures.slots(split) == [["a"], ["c"], ["b"]])
        for plan in [removed, moved, added, split] { #expect(terminals(plan).allSatisfy { $0.value == "t-\($0.key)" }) }
    }

    @Test func anUnplacedTerminalGoesToTheFirstTerminalPane() {
        let root = Fixtures.split(.horizontal, [Fixtures.gitStatus(), Fixtures.terminals("a", active: "a"), Fixtures.terminals("b")])
        let plan = plan(["new", "b", "a", "newer"].map { Fixtures.running($0) }, root)
        #expect(Fixtures.slots(plan) == [[], ["a", "new", "newer"], ["b"]])
        #expect(plan.layout?.panes[1].activeTab == nil)
    }

    @Test func anUnplacedTerminalIsNeverPutOutOfSight() {
        let root = Fixtures.split(.horizontal, [Fixtures.terminals("a", hidden: true), Fixtures.terminals("b")])
        let beside = plan(["a", "b", "new"].map { Fixtures.running($0) }, root)
        #expect(Fixtures.slots(beside) == [["a"], ["b", "new"]])
        #expect(beside.layout?.panes.map(\.isHidden) == [true, false])
        let only = plan(["a", "new"].map { Fixtures.running($0) }, Fixtures.split(.horizontal, [Fixtures.gitStatus(), Fixtures.terminals("a", hidden: true)]))
        #expect(Fixtures.slots(only) == [[], ["a", "new"]])
        #expect(only.layout?.panes.map(\.isHidden) == [false, false])
    }

    @Test func aProjectOfViewsGetsAPaneForItsTerminals() {
        let plan = plan([Fixtures.running("a")], Fixtures.split(.horizontal, [Fixtures.gitStatus("x"), Fixtures.gitStatus("y")], [0.5, 0.5]))
        #expect(Fixtures.slots(plan) == [["a"], [], []])
        #expect(plan.layout?.splitFractions == [[0.5, 0.25, 0.25]])
    }

    @Test func twoTerminalsWithTheSameTitleStayApart() {
        let plan = plan([Fixtures.running("a", "zsh"), Fixtures.running("b", "zsh")], Fixtures.split(.vertical, [Fixtures.terminals("b"), Fixtures.terminals("a")]))
        #expect(plan.tabs.map(\.terminalID) == ["t-b", "t-a"])
        #expect(titles(plan) == ["zsh", "zsh"])
    }

    @Test func exitedTabsShowWithWhatRuns() {
        let ended = RunSlot(slot: "b", terminal: "t-b", state: .exited, exitCode: 3, title: "Build")
        let kept = plan([Fixtures.running("a"), ended], Fixtures.terminals("b", "a", active: "b"))
        #expect(Fixtures.slots(kept) == [["b", "a"]])
        #expect(kept.tabs.map(\.ended) == [.init(exitCode: 3), nil])
        #expect(kept.notShown == .init())
        // Added with ⌘T, or adopted: the arrangement doesn't have it, or there is none.
        for added in [plan([Fixtures.running("a"), ended], Fixtures.terminals("a")), plan([Fixtures.running("a"), ended])] {
            #expect(Fixtures.slots(added) == [["a", "b"]])
            #expect(added.tabs.map(\.ended) == [nil, .init(exitCode: 3)])
            #expect(added.notShown == .init())
        }
        #expect(plan([ended]).layout == nil)
        #expect(plan([ended]).notShown == .init(ended: 1))
    }

    /// The server couldn't start it, for example because of a limit.
    @Test func anEmptyPlaceOfTheArrangementGetsATab() throws {
        let slots = [Fixtures.running("a"), RunSlot(slot: "b", state: .empty, title: "B"), RunSlot(slot: "c", state: .empty)]
        let shown = plan(slots, Fixtures.split(.horizontal, [Fixtures.terminals("b"), Fixtures.terminals("a")]))
        #expect(Fixtures.slots(shown) == [["b"], ["a"]] && titles(shown).first == "B" && shown.notShown == .init(empty: 1))
        #expect(shown.tabs.map(\.terminalID) == [nil, "t-a"] && shown.tabs.map(\.key) == ["b", "t-a"] && shown.tabs.allSatisfy { $0.ended == nil })
        // Never alone, and never for a place that this Mac isn't told about.
        let alone = plan([slots[1]], Fixtures.terminals("b"))
        #expect(alone.layout == nil && alone.notShown == .init(empty: 1))
        #expect(plan([slots[0], RunSlot(slot: "b", state: .empty, visible: false)], Fixtures.terminals("a", "b")).tabs.count == 1)
        // One that the server just couldn't start has a Tab wherever it is.
        let failed = RunAttachPlan.make(slots: slots, terminals: [], arrangement: RunArrangement(root: Fixtures.terminals("a")), savedLayout: nil, notStarted: ["c"])
        #expect(Fixtures.slots(failed) == [["a", "c"]] && failed.notShown == .init(empty: 1))
    }

    /// An older Batty hadn't started those Tabs, and an adoption has no arrangement.
    @Test func anAdoptedProjectShowsNoEmptyPlaces() {
        let slots = [RunSlot(slot: "b", state: .empty, title: "B"), Fixtures.running("a")]
        #expect(plan(slots).tabs.map(\.slot) == ["a"] && plan(slots, Fixtures.terminals("x", "a")).tabs.map(\.slot) == ["a"])
    }

    @Test func emptyAndHiddenLostSlotsMakeNoTab() {
        let slots = [Fixtures.running("a"), RunSlot(slot: "b", state: .empty, title: "B"), RunSlot(slot: "c", state: .lost, title: "C", visible: false)]
        let plan = plan(slots, Fixtures.terminals("c", "a", active: "a"))
        #expect(Fixtures.slots(plan) == [["a"]])
        #expect(plan.notShown == .init(lost: 1, empty: 1))
        #expect(self.plan(Array(slots.dropFirst()), Fixtures.terminals("b", "c")).layout == nil)
    }

    /// The user can start it again, as one that ended.
    @Test func aLostTerminalGetsATabWhileOthersRun() {
        let lost = RunSlot(slot: "c", terminal: "t-c", state: .lost, title: "C")
        let shown = plan([Fixtures.running("a"), lost], Fixtures.terminals("c", "a"))
        #expect(shown.tabs.map(\.slot) == ["c", "a"] && shown.tabs.map(\.ended) == [.init(exitCode: nil), nil] && shown.notShown == .init())
        #expect(plan([lost]).layout == nil)
    }

    @Test func aPaneWithoutTabsClosesUp() throws {
        let inner = Fixtures.split(.vertical, [Fixtures.split(.horizontal, [Fixtures.terminals("b"), Fixtures.terminals("c")]), Fixtures.terminals("gone")])
        let plan = plan(["a", "b", "c"].map { Fixtures.running($0) }, Fixtures.split(.horizontal, [Fixtures.terminals("a"), inner, Fixtures.terminals("ended")], [0.6, 0.2, 0.2]))
        #expect(Fixtures.slots(plan) == [["a"], ["b"], ["c"]])
        #expect(plan.layout?.splitShape == [3])
        let sizes = try #require(plan.layout?.validFractions()?.first)
        #expect(zip(sizes, [0.75, 0.125, 0.125]).allSatisfy { abs($0 - $1) < 1e-9 })
    }

    @Test func invisibleTerminalsAreCountedNotShown() {
        let hidden = RunSlot(slot: "b", state: .running, visible: false)
        let some = plan([Fixtures.running("a"), hidden], Fixtures.terminals("b", "a"))
        #expect(Fixtures.slots(some) == [["a"]])
        #expect(some.notShown == .init(hiddenFromThisMac: 1))
        let none = plan([hidden], Fixtures.split(.horizontal, [Fixtures.gitStatus(), Fixtures.terminals("b")]))
        #expect(none.layout == nil)
        #expect(none.notShown == .init(hiddenFromThisMac: 1))
    }

    @Test func anAdoptedRunShowsItsTerminalsAndNoEmptyCopies() {
        let saved = ProjectLayout(root: .split(direction: .horizontal, children: [
            .pane(ProjectPane(kind: .gitStatus, repositoryPath: "web")),
            .pane(.terminal(tabs: [ProjectTab(title: "Server", startupCommand: "make serve"), ProjectTab(title: "Tests")])), .pane(.terminal()),
        ]))
        let slots = ["x", "y"].map { RunSlot(slot: $0, state: .empty, title: "Server") } + [Fixtures.running("N1", "Tests"), Fixtures.running("N2", "Mine")]
        let plan = plan(slots, saved: saved)
        #expect(Fixtures.slots(plan) == [[], ["N1", "N2"]])
        #expect(titles(plan) == ["Tests", "Mine"])
        #expect(plan.layout?.panes[0].repositoryPath == "web")
        #expect(plan.layout?.panes[1].tabs.contains { $0.startupCommand != nil } == false)
        #expect(plan.notShown == .init(empty: 2))
    }

    @Test func savedViewsAreIgnoredWithAnArrangement() {
        let saved = ProjectLayout.preset(.horizontalSplit, kinds: [.gitStatus, .terminal])
        #expect(plan([Fixtures.running("a")], Fixtures.terminals("a"), saved: saved).layout?.paneCount == 1)
    }

    @Test func titlesComeFromTheTerminalNeverFromASavedPosition() {
        let saved = ProjectLayout(root: .pane(.terminal(tabs: [ProjectTab(title: "Saved A"), ProjectTab(title: "Saved B"), ProjectTab(title: "Saved C"), ProjectTab(title: "Saved D")])))
        let slots = [Fixtures.running("a", "Given\u{202E}\n"), Fixtures.running("b", "vim README"), Fixtures.running("c", "vim README"), Fixtures.running("d")]
        let infos = [Fixtures.info("t-a", title: "vim", description: "Given\u{202E}\n"), Fixtures.info("t-b", title: "vim README"), Fixtures.info("t-c", title: "vim README")]
        let shown = plan(slots, Fixtures.terminals("a", "b", "c", "d"), titles: ["a": "Older", "c": "Kept copy"], terminals: infos, saved: saved)
        // b was never named: its program's title stays the program's. c's name
        // was cleared since the arrangement was written, and stays so.
        #expect(titles(shown) == ["Given", nil, nil, nil])
        // The server no longer lists d, which has only the copy.
        #expect(titles(plan(slots, Fixtures.terminals("d"), titles: ["d": "Kept copy"], terminals: infos)).first == "Kept copy")
        #expect(titles(plan(slots, saved: saved)) == ["Given", "vim README", "vim README", nil])
    }

    @Test func aTerminalNamedTwiceIsShownOnce() {
        let slots = [RunSlot(slot: "a", terminal: "t", state: .exited), Fixtures.running("b", terminal: "t"), Fixtures.running("c", terminal: "t")]
        #expect(plan(slots, Fixtures.terminals("a", "b", "c")).tabs.map(\.terminalID) == ["t"])
        #expect(plan(slots).tabs.map(\.ended) == [nil])
        // One slot with two terminals loses neither.
        #expect(plan([Fixtures.running("a", terminal: "t1"), Fixtures.running("a", terminal: "t2")], Fixtures.terminals("a")).tabs.map(\.terminalID) == ["t1", "t2"])
    }

    /// Another run of the same Project has other slots, so nothing of it is
    /// taken for a terminal of this one.
    @Test func theArrangementOfAnEarlierRunPlacesNoTerminal() throws {
        let layout = ProjectLayout(root: .split(direction: .horizontal, children: [
            .pane(ProjectPane(kind: .gitStatus, repositoryPath: "web")), .pane(.terminal(tabs: [ProjectTab(title: "A"), ProjectTab(title: "B")])), .pane(.terminal()),
        ]), splitFractions: [[0.2, 0.6, 0.2]])
        let first = try ProjectRunDefinition.make(Fixtures.project(layout))
        let second = try ProjectRunDefinition.make(Fixtures.project(layout))
        let run = Fixtures.run(second.origins.reversed().map { Fixtures.running($0.slot) })
        let plan = RunAttachPlan.make(run: run, terminals: [], arrangement: .initial(for: first, layout: layout), savedLayout: nil)
        #expect(Fixtures.slots(plan) == [[], second.origins.reversed().map(\.slot)])
        #expect(titles(plan) == [nil, nil, nil])
        #expect(plan.layout?.panes[0].repositoryPath == "web")
    }

    /// The saved Project was changed on another Mac after the start.
    @Test func aProjectChangedSinceTheStartChangesNothingThatRuns() throws {
        let started = ProjectLayout(root: .split(direction: .vertical, children: [.pane(.terminal(tabs: [ProjectTab(title: "A"), ProjectTab(title: "B")])), .pane(.terminal(tabs: [ProjectTab(title: "C")]))]),
                                    focusedSlot: 1, splitFractions: [[0.7, 0.3]])
        let changed = ProjectLayout(root: .pane(.terminal(tabs: [ProjectTab(title: "New", startupCommand: "make"), ProjectTab(title: "A")])))
        let definition = try ProjectRunDefinition.make(Fixtures.project(started))
        let run = Fixtures.run(definition.project.tabs.map { Fixtures.running($0.id, $0.title) })
        let arrangement = RunArrangement.initial(for: definition, layout: started)
        let plans = [started, changed].map { RunAttachPlan.make(run: run, terminals: [], arrangement: arrangement, savedLayout: $0) }
        #expect(plans[0] == plans[1])
        #expect(plans[1].layout?.root == started.root)
        #expect(plans[1].layout?.focusedSlot == 1)
        // Without an arrangement each terminal still has its own name.
        #expect(titles(RunAttachPlan.make(run: run, terminals: [], arrangement: nil, savedLayout: changed)) == ["A", "B", "C"])
    }

    @Test func aStateOfANewerServerIsShown() {
        #expect(plan([RunSlot(slot: "a", terminal: "t", state: .unknown("paused"))]).tabs.map(\.terminalID) == ["t"])
    }

    @Test func aViewOfANewerBattyKeepsItsContents() throws {
        let stored = UnrecognizedProjectPane(kind: "map", object: ["kind": .string("map"), "path": .string("/Users/someone/map")])
        let layout = ProjectLayout(root: .split(direction: .horizontal, children: [.pane(.terminal()), .pane(ProjectPane(unrecognized: stored))]))
        let definition = try ProjectRunDefinition.make(Fixtures.project(layout))
        let arrangement = try #require(RunArrangement.initial(for: definition, layout: layout).encoded().flatMap(RunArrangement.init(decoding:)))
        let run = Fixtures.run([Fixtures.running(definition.origins[0].slot)])
        #expect(RunAttachPlan.make(run: run, terminals: [], arrangement: arrangement, savedLayout: layout).layout?.panes[1].unrecognized == stored)
        // Another Mac can't show it, but can store what it has.
        let other = try #require(RunAttachPlan.make(run: run, terminals: [], arrangement: arrangement, savedLayout: nil).layout)
        #expect(other.panes[1].unrecognized?.kind == "map")
        #expect(try JSONDecoder().decode(ProjectLayout.self, from: JSONEncoder().encode(other)) == other)
    }

    @Test func aViewFromAServerStaysInTheProject() {
        #expect(plan([Fixtures.running("a")], Fixtures.split(.horizontal, [Fixtures.terminals("a"), Fixtures.gitStatus("../../etc")])).layout?.panes[1].repositoryPath == "etc")
    }

    // MARK: - Generated

    private func randomRoot(_ random: inout RunningProjectRandom, _ slots: inout [String], depth: Int) -> RunArrangement.Node {
        if depth > 0, random.chance(55) {
            let children = (0..<Int.random(in: 0...3, using: &random)).map { _ in randomRoot(&random, &slots, depth: depth - 1) }
            let sizes = random.chance(60) ? children.map { _ in Double.random(in: 1e-6...3, using: &random) } : nil
            return Fixtures.split(random.chance(50) ? .horizontal : .vertical, children, sizes)
        }
        switch Int.random(in: 0..<10, using: &random) {
        case 0: return Fixtures.gitStatus()
        case 1: return .view(.init(kind: "map", object: ["kind": .string("map")]))
        case 2: return .unknown(["stack": .array(slots.prefix(1).map(ProjectJSONValue.string))])
        default:
            let taken = Array(slots.prefix(Int.random(in: 0...3, using: &random)))
            slots.removeFirst(taken.count)
            return .terminals(.init(slots: taken, active: taken.randomElement(using: &random), isHidden: random.chance(30), isFocused: random.chance(20)))
        }
    }

    @Test func noInputMakesAPlanLoseARunningSlot() throws {
        var random = RunningProjectRandom(state: 20_261_225)
        for round in 0..<2_000 {
            let count = Int.random(in: 0...9, using: &random)
            let slots = (0..<count).map { index -> RunSlot in
                let state = [RunSlotState.running, .running, .running, .exited, .lost, .empty].randomElement(using: &random)!
                let visible = !random.chance(10)
                let hasTerminal = visible && state != .empty
                return RunSlot(slot: "s\(index)", terminal: hasTerminal ? "t\(index)" : nil, state: state, title: random.chance(50) ? "T\(index)" : nil, visible: visible)
            }
            // Also slots that the run doesn't have, and some that no place is kept for.
            var arranged = (0..<12).map { "s\($0)" }.shuffled(using: &random).filter { _ in !random.chance(25) }
            let root = randomRoot(&random, &arranged, depth: 4)
            let saved = random.chance(50) ? Fixtures.randomLayout(&random) : nil
            var arrangement: RunArrangement?
            if random.chance(85) {
                arrangement = RunArrangement(root: root)
                if let text = arrangement?.encoded() { #expect(RunArrangement(decoding: text) == arrangement, "round \(round)") }
            }
            let plan = RunAttachPlan.make(run: Fixtures.run(slots), terminals: [], arrangement: arrangement, savedLayout: saved)

            let running = slots.filter { $0.state == .running && $0.visible }.map(\.slot)
            let shown = plan.tabs.map(\.slot)
            #expect(plan.tabs.filter { $0.ended == nil && $0.terminalID != nil }.map(\.slot).sorted() == running, "round \(round): every running terminal has one Tab")
            #expect(Set(plan.tabs.map(\.key)).count == plan.tabs.count, "round \(round): none twice")
            let empty = Set(slots.filter { $0.state == .empty && $0.visible }.map(\.slot)).intersection(arrangement?.root.leaves.flatMap(\.slots) ?? [])
            #expect(plan.tabs.allSatisfy { $0.terminalID == (empty.contains($0.slot) ? nil : "t" + $0.slot.dropFirst()) }, "round \(round): the right terminal")
            #expect(plan.tabs.isEmpty || Set(plan.tabs.filter { $0.terminalID == nil }.map(\.slot)) == empty, "round \(round): each that didn't start")
            let counts = plan.notShown
            #expect(plan.tabs.count + counts.hiddenFromThisMac + counts.ended + counts.lost + counts.empty == slots.count, "round \(round): the rest is counted")

            // The user's Panes and their order are kept.
            let places = arrangement?.root.leaves.map(\.slots).filter { !$0.isEmpty } ?? []
            let placed = Set(places.flatMap { $0 })
            #expect(shown.filter(placed.contains) == places.flatMap { $0 }.filter(shown.contains), "round \(round): order")
            for pane in places {
                #expect(Set(plan.tabs.filter { pane.contains($0.slot) }.map(\.pane)).count <= 1, "round \(round): together")
            }
            let ended = slots.filter { [.exited, .lost].contains($0.state) && $0.visible }.map(\.slot)
            #expect(plan.tabs.isEmpty || plan.tabs.filter { $0.ended != nil }.map(\.slot).sorted() == ended, "round \(round): every ended one too")

            guard let layout = plan.layout else {
                #expect(shown.isEmpty, "round \(round)")
                continue
            }
            #expect(!shown.isEmpty, "round \(round)")
            #expect(layout.panes.enumerated().allSatisfy { pane in
                pane.element.kind != .terminal || (pane.element.tabs.count == plan.tabs.filter { $0.pane == pane.offset }.count && !pane.element.tabs.isEmpty)
            }, "round \(round): the layout and the Tabs agree")
            #expect(layout.splitFractions == nil || layout.validFractions() != nil, "round \(round): sizes fit")
            #expect(layout.splitShape.allSatisfy { $0 >= 2 }, "round \(round): Splits have two sides")
            let views = arrangement?.root.leaves.count { if case .view = $0 { true } else { false } }
            if let views { #expect(layout.panes.count { $0.kind != .terminal } == views, "round \(round): views stay") }
            // An unplaced terminal is always in sight.
            for tab in plan.tabs where !placed.contains(tab.slot) { #expect(!layout.panes[tab.pane].isHidden, "round \(round)") }
        }
    }
}
