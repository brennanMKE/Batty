// RunArrangementMergeTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import Testing

@MainActor
struct RunArrangementMergeTests {
    private typealias Fixtures = RunningProjectFixtures
    private typealias Tree = ShownArrangement.Tree

    // MARK: - Fixtures

    /// The server's Panes are the letters of their places, a view its folder.
    private func server(_ root: RunArrangement.Node) -> RunArrangement { RunArrangement(root: root, saved: [:]) }

    private func id(_ name: Character) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, name.asciiValue ?? 0))
    }

    /// The Pane `name` with the Tabs `slots`, one letter each; by default one of its own name.
    private func pane(_ name: Character, _ slots: String? = nil) -> Tree {
        .leaf(.init(id: id(name), content: .terminals(slots: (slots ?? String(name)).map(String.init))))
    }

    private func view(_ name: Character, _ folder: String? = "web") -> Tree {
        .leaf(.init(id: id(name), content: .view(.init(kind: "git-status", repositoryPath: folder))))
    }

    private func across(_ children: Tree..., sizes: [Double]? = nil) -> Tree { .split(.init(direction: .horizontal, children: children, sizes: sizes)) }
    private func down(_ children: Tree..., sizes: [Double]? = nil) -> Tree { .split(.init(direction: .vertical, children: children, sizes: sizes)) }

    private func merge(_ server: RunArrangement, _ before: Tree?, _ now: Tree?, without gone: String = "") -> RunArrangement {
        let slots = Set((ArrangementMac.slots(server) + [before, now].flatMap { ($0?.leaves ?? []).flatMap(\.slots) })).subtracting(gone.map(String.init))
        return server.applying(from: ShownArrangement(root: before), to: ShownArrangement(root: now), keeping: slots)
    }

    /// `H(ab 60 V(c 50 web 50) 40)`: `H` for Panes side by side, `V` for one above the other.
    private func text(_ arrangement: RunArrangement) -> String {
        func text(_ node: RunArrangement.Node) -> String {
            switch node {
            case .terminals(let terminals): return terminals.slots.joined()
            case .view(let view): return view.string("repositoryPath") ?? view.kind
            case .unknown: return "?"
            case .split(let split):
                let sizes = split.sizes ?? RunArrangement.Node.equalShares(split.children.count)
                return (split.direction == .horizontal ? "H(" : "V(") + zip(split.children, sizes).map { "\(text($0)) \(Int(($1 * 100).rounded()))" }.joined(separator: " ") + ")"
            }
        }
        return text(arrangement.root)
    }

    private func node(_ slots: String) -> RunArrangement.Node { .terminals(.init(slots: slots.map(String.init))) }
    private func web(_ folder: String = "web") -> RunArrangement.Node { Fixtures.gitStatus(folder) }

    // MARK: - Alone

    @Test func aloneTheResultIsWhatIsShown() {
        let start = server(Fixtures.split(.horizontal, [node("ab"), node("c")], [0.6, 0.4]))
        let before = across(pane("A", "ab"), pane("C", "c"), sizes: [0.6, 0.4])
        // ⌘T, ⌘D and ⇧⌘D, a view, a swap, a divider, all in one write.
        let now = down(across(pane("C", "cd"), pane("E", "e"), pane("A", "ab"), sizes: [0.2, 0.3, 0.5]), view("G"), sizes: [0.7, 0.3])
        #expect(text(merge(start, before, now)) == "V(H(cd 20 e 30 ab 50) 70 web 30)")
        // On a server without an arrangement, too.
        #expect(text(merge(server(node("")), before, now)) == "V(H(cd 20 e 30 ab 50) 70 web 30)")
    }

    @Test func theFirstWriteKeepsWhereTheTabsWereSaved() throws {
        var start = server(Fixtures.split(.horizontal, [node("a"), node("b")]))
        start.saved = nil
        let (before, swapped) = (across(pane("A", "a"), pane("B", "b")), across(pane("B", "b"), pane("A", "a")))
        let merged = merge(start, before, swapped)
        #expect(merged.places["a"]?.pane == 1 && merged.origins == ["a": .init(pane: 0, tab: 0), "b": .init(pane: 1, tab: 0)])
        // Nobody knows them of an arrangement that no start wrote.
        #expect(merge(RunArrangement(root: node("")), before, swapped).saved == [:])
        #expect(merge(merged, swapped, before).saved == merged.saved)
        // What is there stays, also of a place that has left the Panes or the run.
        start.saved = ["b": .init(pane: 0, tab: 0), "z": .init(pane: 3, tab: 1)]
        #expect(merge(start, before, pane("A", "ax"), without: "b").saved == start.saved)
    }

    @Test func aDividerSetsTheSizesOfItsSplitOnly() {
        let start = server(Fixtures.split(.horizontal, [node("a"), Fixtures.split(.vertical, [node("b"), node("c")], [0.3, 0.7])], [0.5, 0.5]))
        let before = across(pane("A", "a"), down(pane("B", "b"), pane("C", "c"), sizes: [0.4, 0.6]), sizes: [0.5, 0.5])
        let now = across(pane("A", "a"), down(pane("B", "b"), pane("C", "c"), sizes: [0.4, 0.6]), sizes: [0.8, 0.2])
        #expect(text(merge(start, before, now)) == "H(a 80 V(b 30 c 70) 20)")
        let barely = across(pane("A", "a"), down(pane("B", "b"), pane("C", "c"), sizes: [0.4, 0.6]), sizes: [0.504, 0.496])
        #expect(merge(start, before, barely) == start)
    }

    // MARK: - Two Macs

    @Test func twoMacsSplittingKeepBothPanes() {
        let start = server(node("a"))
        let (one, other) = (across(pane("A", "a"), pane("X", "x"), sizes: [0.5, 0.5]), down(pane("A", "a"), pane("Y", "y"), sizes: [0.5, 0.5]))
        #expect(text(merge(merge(start, pane("A", "a"), one), pane("A", "a"), other)) == "H(V(a 50 y 50) 50 x 50)")
        #expect(text(merge(merge(start, pane("A", "a"), other), pane("A", "a"), one)) == "V(H(a 50 x 50) 50 y 50)")
    }

    /// A Split along the whole Session stays that, whatever the other Mac split inside.
    @Test func aFullWidthPaneGoesBelowEverything() {
        let start = server(Fixtures.split(.horizontal, [node("a"), node("b")]))
        let before = across(pane("A", "a"), pane("B", "b"))
        let theirs = merge(start, before, across(pane("A", "a"), pane("B", "b"), pane("X", "x")))
        #expect(text(merge(theirs, before, down(before, pane("Y", "y"), sizes: [0.75, 0.25]))) == "V(H(a 33 b 33 x 33) 75 y 25)")
    }

    @Test func twoMacsAddingTabsKeepBoth() {
        let start = server(node("a"))
        let theirs = merge(start, pane("A", "a"), pane("A", "ax"))
        #expect(text(merge(theirs, pane("A", "a"), pane("A", "ay"))) == "axy")
    }

    @Test func twoMacsSwappingDifferentPanesKeepBothMoves() {
        let start = server(Fixtures.split(.horizontal, ["a", "b", "c", "d"].map(node), [0.1, 0.2, 0.3, 0.4]))
        let before = across(pane("A", "a"), pane("B", "b"), pane("C", "c"), pane("D", "d"))
        let one = across(pane("B", "b"), pane("A", "a"), pane("C", "c"), pane("D", "d"))
        let other = across(pane("A", "a"), pane("B", "b"), pane("D", "d"), pane("C", "c"))
        #expect(text(merge(merge(start, before, one), before, other)) == "H(b 10 a 20 d 30 c 40)")
        #expect(text(merge(merge(start, before, other), before, one)) == "H(b 10 a 20 d 30 c 40)")
    }

    @Test func aSwapThatIsThereIsNotUndone() {
        let start = server(Fixtures.split(.horizontal, ["a", "b", "c"].map(node)))
        let before = across(pane("A", "a"), pane("B", "b"), pane("C", "c"))
        let now = across(pane("C", "c"), pane("B", "b"), pane("A", "a"))
        let once = merge(start, before, now)
        #expect(merge(once, before, now) == once)
        // Also after another Mac changed the Splits.
        let split = merge(once, now, across(pane("C", "c"), down(pane("B", "b"), pane("X", "x")), pane("A", "a")))
        #expect(merge(split, before, now) == split && text(split) == "H(c 33 V(b 50 x 50) 33 a 33)")
        let other = merge(once, now, down(pane("C", "c"), across(pane("B", "b"), pane("A", "a"))))
        #expect(merge(other, before, now) == other && text(other) == "V(c 50 H(b 50 a 50) 50)")
    }

    @Test func theSplitsThatWereSavedFirstStay() {
        let start = server(Fixtures.split(.horizontal, [node("a"), node("b"), node("c")]))
        let before = across(pane("A", "a"), pane("B", "b"), pane("C", "c"))
        let theirs = merge(start, before, down(pane("A", "a"), across(pane("B", "b"), pane("C", "c"))))
        // The new Pane goes in, the other Splits don't.
        #expect(text(merge(theirs, before, across(down(pane("A", "a"), pane("B", "b")), pane("C", "c"), pane("Y", "y")))) == "V(a 50 H(b 33 c 33 y 33) 50)")
    }

    @Test func theSizesOfAnotherSplitStay() {
        let start = server(Fixtures.split(.horizontal, [node("a"), Fixtures.split(.vertical, [node("b"), node("c")])]))
        func shown(_ outer: Double, _ inner: Double) -> Tree {
            across(pane("A", "a"), down(pane("B", "b"), pane("C", "c"), sizes: [inner, 1 - inner]), sizes: [outer, 1 - outer])
        }
        let theirs = merge(start, shown(0.5, 0.5), shown(0.7, 0.5))
        #expect(text(merge(theirs, shown(0.5, 0.5), shown(0.5, 0.2))) == "H(a 70 V(b 20 c 80) 30)")
        // Of two for one Split, the last one counts.
        #expect(text(merge(theirs, shown(0.5, 0.5), shown(0.4, 0.5))) == "H(a 40 V(b 50 c 50) 60)")
        // Also while a Pane is added to another Split.
        let grown = across(pane("A", "a"), down(pane("B", "b"), pane("C", "c"), pane("D", "d")), sizes: [0.5, 0.5])
        #expect(text(merge(theirs, shown(0.5, 0.5), grown)) == "H(a 70 V(b 33 c 33 d 33) 30)")
    }

    @Test func thePaneListOfAnotherMacStays() throws {
        let start = server(Fixtures.split(.horizontal, [.terminals(.init(slots: ["a"], active: "a", isHidden: true)), .terminals(.init(slots: ["b"], isFocused: true))]))
        let merged = merge(start, across(pane("A", "a"), pane("B", "b")), across(pane("B", "b"), pane("A", "ac")))
        #expect(merged.root.leaves == [.terminals(.init(slots: ["b"], isFocused: true)), .terminals(.init(slots: ["a", "c"], active: "a", isHidden: true))])
    }

    // MARK: - What isn't shown

    @Test func aClosedTabKeepsItsPlace() {
        let start = server(Fixtures.split(.horizontal, [node("abc"), Fixtures.split(.vertical, [node("d"), node("e")]), node("f")], [0.2, 0.3, 0.5]))
        let before = across(pane("A", "abc"), down(pane("D", "d"), pane("E", "e")), pane("F", "f"), sizes: [0.2, 0.3, 0.5])
        // ⌘W, and Panes closed with their Tabs.
        let now = across(pane("A", "ac"), pane("D", "d"), sizes: [0.4, 0.6])
        #expect(merge(start, before, now) == start)
        #expect(text(merge(start, now, across(pane("A", "ac"), pane("D", "dx"), sizes: [0.4, 0.6]))) == "H(abc 20 V(dx 50 e 50) 30 f 50)")
        // They are beside their old neighbors when those move.
        #expect(text(merge(start, now, across(pane("D", "d"), pane("A", "ac"), sizes: [0.4, 0.6]))) == "H(V(d 50 e 50) 20 f 50 abc 30)")
        #expect(merge(start, before, nil) == start)
    }

    @Test func aClosedTabThatIsReopenedInAnotherPaneIsThere() {
        let start = server(Fixtures.split(.horizontal, [node("ab"), node("c")]))
        let closed = across(pane("A", "a"), pane("C", "c"))
        #expect(text(merge(start, closed, across(pane("A", "a"), pane("C", "cb")))) == "H(a 50 cb 50)")
        #expect(text(merge(start, closed, across(pane("A", "a"), pane("C", "c"), pane("B", "b")))) == "H(a 33 c 33 b 33)")
        // With the only Tab of its Pane, that Pane goes.
        #expect(text(merge(start, pane("A", "ab"), pane("A", "abc"))) == "abc")
    }

    @Test func aClosedViewIsRemoved() {
        let start = server(Fixtures.split(.horizontal, [node("a"), web(), web("api")], [0.2, 0.3, 0.5]))
        let before = across(pane("A", "a"), view("W"), view("P", "api"), sizes: [0.2, 0.3, 0.5])
        #expect(text(merge(start, before, across(pane("A", "a"), view("P", "api"), sizes: [0.4, 0.6]))) == "H(a 40 api 60)")
        // One that another Mac closed already takes nothing else with it, and doesn't come back.
        let theirs = merge(start, before, across(pane("A", "a"), view("P", "api"), sizes: [0.4, 0.6]))
        #expect(merge(theirs, before, across(pane("A", "a"), view("P", "api"), sizes: [0.4, 0.6])) == theirs)
        #expect(text(merge(theirs, before, across(pane("A", "ax"), view("W"), view("P", "api"), sizes: [0.2, 0.3, 0.5]))) == "H(ax 40 api 60)")
        // One that didn't come back after a relaunch was never in `before`.
        #expect(text(merge(start, pane("A", "a"), pane("A", "ax"))) == "H(ax 20 web 30 api 50)")
    }

    @Test func aViewKeepsWhatItHoldsWhenItsFolderChanges() {
        let written = RunArrangement.Node.view(.init(kind: "git-status", object: ["kind": .string("git-status"), "repositoryPath": .string("web"), "tab": .int(3)], others: ["zoom": .int(2)]))
        let merged = merge(server(Fixtures.split(.horizontal, [node("a"), written])), across(pane("A", "a"), view("W")), across(pane("A", "a"), view("W", nil)))
        #expect(merged.root.leaves[1] == .view(.init(kind: "git-status", object: ["kind": .string("git-status"), "tab": .int(3)], others: ["zoom": .int(2)])))
    }

    @Test func aViewThatAnotherMacChangedStaysAsItIsThere() {
        let theirs = server(Fixtures.split(.horizontal, [node("a"), web("api"), node("b")], [0.2, 0.3, 0.5]))
        let before = across(pane("A", "a"), view("W"), pane("B", "b"), sizes: [0.2, 0.3, 0.5])
        #expect(text(merge(theirs, before, across(view("W"), pane("A", "a"), pane("B", "b"), sizes: [0.2, 0.3, 0.5]))) == "H(api 20 a 30 b 50)")
        // Neither closed nor changed from here: it could be another one.
        #expect(text(merge(theirs, before, across(pane("A", "ax"), pane("B", "b")))) == "H(ax 20 api 30 b 50)")
        #expect(text(merge(theirs, before, across(pane("A", "ax"), view("W", "docs"), pane("B", "b"), sizes: [0.2, 0.3, 0.5]))) == "H(ax 20 api 30 b 50)")
    }

    /// The server has lost the old one, and the Pane that showed it shows something else.
    @Test func aNewViewIsThereAlsoWhenAnotherMacClosedAnEqualOne() {
        let theirs = server(Fixtures.split(.horizontal, [node("a"), node("b")]))
        let before = across(pane("A", "a"), view("W"), pane("B", "b"))
        let merged = merge(theirs, before, across(pane("A", "a"), view("W", "docs"), view("X"), pane("B", "b")))
        #expect(ArrangementMac.views(merged)[.init(kind: "git-status", repositoryPath: "web")] == 1, "\(text(merged))")
    }

    /// Nothing tells them apart, so the first one there is the first one here.
    @Test func equalViewsKeepTheirOrder() {
        let start = server(Fixtures.split(.horizontal, [web(), node("a"), web()], [0.2, 0.3, 0.5]))
        let before = across(view("V"), pane("A", "a"), view("W"), sizes: [0.2, 0.3, 0.5])
        #expect(merge(start, before, across(view("W"), pane("A", "a"), view("V"), sizes: [0.2, 0.3, 0.5])) == start)
        let now = across(pane("A", "a"), view("W"), sizes: [0.5, 0.5])
        let once = merge(start, before, now)
        #expect(text(once) == "H(a 50 web 50)" && merge(once, before, now) == once)
        // A new one before an equal one.
        let more = across(view("V"), pane("A", "a"), view("X"), view("W"))
        let grown = merge(start, before, more)
        #expect(text(grown) == "H(web 25 a 25 web 25 web 25)" && merge(grown, before, more) == grown)
    }

    @Test func anUnseenTerminalKeepsItsPlace() {
        let start = server(Fixtures.split(.horizontal, [node("a"), node("s"), node("bt")], [0.25, 0.25, 0.5]))
        let before = across(pane("A", "a"), pane("B", "b"), sizes: [1 / 3, 2 / 3])
        let now = across(pane("A", "a"), pane("X", "x"), pane("B", "b"))
        #expect(text(merge(start, before, now)) == "H(a 28 x 28 s 17 bt 28)")
    }

    /// Another Mac put `n` beside `d`, which isn't seen here.
    @Test func aPaneIsFoundByItsFirstTabWhenAnotherOneIsElsewhere() {
        let start = server(Fixtures.split(.horizontal, [node("s"), node("y"), node("dn")]))
        let before = across(pane("S", "sn"), pane("Y", "y"))
        let now = across(pane("Y", "y"), pane("S", "snx"))
        let once = merge(start, before, now)
        #expect(text(once) == "H(y 33 dn 33 sx 33)" && merge(once, before, now) == once, "\(text(once))")
    }

    @Test func aTabWithoutAPlaceGetsOneWithTheNextWrite() {
        // An attach put `n` last in the first Pane, since the arrangement doesn't have it.
        let start = server(Fixtures.split(.horizontal, [node("a"), node("b")]))
        let before = across(pane("A", "an"), pane("B", "b"))
        #expect(text(merge(start, before, across(pane("B", "b"), pane("A", "an")))) == "H(b 50 an 50)")
        let sized = server(Fixtures.split(.horizontal, [node("a"), node("b")], [0.3, 0.7]))
        #expect(text(merge(sized, across(pane("A", "a"), pane("N", "n"), pane("B", "b")), across(pane("B", "b"), pane("N", "n"), pane("A", "a")))) == "H(b 33 n 33 a 33)")
        // ⌘W beside it is no write.
        #expect(merge(start, before, across(pane("A", "n"), pane("B", "b"))) == start)
    }

    @Test func whatTheRunNoLongerHasGoes() {
        let start = server(Fixtures.split(.horizontal, [node("ab"), node("c"), node("d")], [0.2, 0.3, 0.5]))
        let before = across(pane("A", "ab"), pane("C", "c"), pane("D", "d"), sizes: [0.2, 0.3, 0.5])
        // Not a reason to write by itself.
        #expect(merge(start, before, before, without: "bc") == start)
        #expect(merge(start, before, across(pane("A", "a"), pane("D", "d"), sizes: [0.4, 0.6]), without: "bc") == start)
        let merged = merge(start, before, across(pane("A", "a"), pane("D", "dxy"), sizes: [0.2, 0.8]), without: "bcy")
        #expect(text(merged) == "H(a 29 dx 71)")
    }

    /// As a damaged file could say it.
    @Test func aPlaceThatIsShownTwiceIsWrittenOnce() {
        let start = server(Fixtures.split(.horizontal, [node("a"), node("b")]))
        let before = across(pane("A", "a"), pane("B", "b"))
        #expect(text(merge(start, before, across(pane("A", "axx"), pane("B", "bxa")))) == "H(ax 50 b 50)")
        #expect(text(merge(start, before, across(pane("A", "a"), pane("B", "b"), pane("X", "xa"), pane("Y", "x")))) == "H(a 33 b 33 x 33)")
        #expect(text(merge(start, before, across(pane("A", "a"), pane("B", "b"), pane("A", "x")))) == "H(a 33 b 33 x 33)")
    }

    // MARK: - What a newer Batty wrote

    @Test func unknownNodesSurvive() throws {
        let text = #"""
        {"v":1,"later":7,"root":{"split":"horizontal","sizes":[0.25,0.25,0.5],"gap":4,"children":[
          {"pane":["a"],"zoom":2},{"stack":["b"]},{"split":"vertical","tint":"red","children":[{"pane":["c"]},{"view":{"kind":"map","place":[1]},"locked":true}]}]}}
        """#
        let start = try #require(RunArrangement(decoding: text))
        let before = across(pane("A", "a"), pane("C", "c"), sizes: [0.4, 0.6])
        for now in [across(pane("C", "c"), pane("A", "a")), down(pane("A", "a"), pane("C", "c")), across(down(pane("A", "a"), pane("X", "x")), pane("C", "c")), across(pane("A", "ax"), pane("C", "c"))] {
            let merged = try #require(merge(start, before, now).encoded())
            for part in [#""gap":4"#, #""zoom":2"#, #"{"stack":["b"]}"#, #""tint":"red""#, #"{"locked":true,"view":{"kind":"map","place":[1]}}"#, #""later":7"#] {
                #expect(merged.contains(part), "\(part) in \(merged)")
            }
        }
    }

    /// An attach shows `b` in the first Pane, since only a newer Batty knows where it is.
    @Test func aPlaceInAnUnknownNodeIsNotGivenASecondOne() throws {
        let start = try #require(RunArrangement(decoding: #"{"v":1,"root":{"split":"horizontal","children":[{"pane":["a"]},{"stack":[{"tab":"b"}],"names":{"c":1}}]}}"#))
        let (before, now) = (pane("A", "abc"), pane("A", "abcx"))
        let merged = merge(start, before, now)
        #expect(ArrangementMac.slots(merged) == ["a", "x"] && merged.root.leaves.last == start.root.leaves.last)
        #expect(merge(merged, now, across(pane("A", "ax"), pane("B", "bc"))) == merged)
        // One that a Pane has too is as movable as any other.
        let both = try #require(RunArrangement(decoding: #"{"v":1,"root":{"split":"horizontal","children":[{"pane":["a","b"]},{"note":"b"}]}}"#))
        #expect(ArrangementMac.slots(merge(both, before, across(pane("A", "a"), pane("B", "b")))) == ["a", "b"])
    }

    // MARK: - Names

    /// The terminal runs on, and its name is there for when the server has lost it.
    @Test func theNameOfATabClosedHereStays() {
        var start = server(node("ab"))
        start.titles = ["a": "Old", "b": "Tests"]
        let merged = start.applying(from: .init(root: pane("A", "ab"), titles: start.titles), to: .init(root: pane("A", "ax"), titles: ["a": "New"]), keeping: ["a", "b", "x"])
        #expect(text(merged) == "abx" && merged.titles == ["a": "New", "b": "Tests"])
    }

    @Test func namesGoWithTheNextWrite() {
        var start = server(node("ab"))
        start.titles = ["a": "Old", "b": "Theirs", "z": "Gone"]
        let (before, now) = (pane("A", "ab"), pane("A", "abc"))
        let slots: Set = ["a", "b", "c"]
        let names = ["a": "New", "b": "Mine", "c": "Third"]
        #expect(start.applying(from: .init(root: before, titles: ["a": "Old", "b": "Mine"]), to: .init(root: before, titles: names), keeping: slots) == start)
        #expect(start.applying(from: .init(root: before, titles: ["a": "Old", "b": "Mine"]), to: .init(root: now, titles: names), keeping: slots).titles == ["a": "New", "b": "Theirs", "c": "Third"])
        #expect(start.applying(from: .init(root: before, titles: ["a": "Old"]), to: .init(root: now), keeping: slots).titles == ["b": "Theirs"])
    }

    // MARK: - Limits

    @Test func whatIsOverALimitIsNotEncoded() throws {
        let slots = (0..<64).map { "s\($0)" }
        let start = server(Fixtures.split(.horizontal, slots.map { Fixtures.terminals($0) }))
        var random = RunningProjectRandom(state: 1)
        let mac = ArrangementMac("m", on: start, slots: slots, random: &random)
        var tabs = mac, panes = mac
        tabs.change(&random, times: 1, only: [0])
        panes.change(&random, times: 1, only: [2])
        #expect(start.encoded() != nil)
        #expect(start.applying(from: mac.base, to: tabs.shown, keeping: Set(slots + tabs.added)).encoded() != nil)
        let over = start.applying(from: mac.base, to: panes.shown, keeping: Set(slots + panes.added))
        #expect(over.root.leaves.count == 65 && over.encoded() == nil)

        // As deep as a server takes it, and one more.
        var (deep, shown) = (server(node("a")), pane("A", "a"))
        var name = UInt8(ascii: "b")
        while deep.encoded() != nil, name < UInt8(ascii: "z") {
            let own = Character(UnicodeScalar(name))
            let now = name % 2 == 0 ? across(pane(own), shown) : down(pane(own), shown)
            deep = merge(deep, shown, now)
            (shown, name) = (now, name + 1)
        }
        #expect(name == UInt8(ascii: "q"), "\(text(deep))")
    }
}
