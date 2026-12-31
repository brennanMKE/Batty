// RunArrangementMergeRandomTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import Testing

/// Random arrangements, and what the users of two Macs do to them. A failure
/// names the seed, and shows what the server had and what each Mac shows.
///
/// `TEST_RUNNER_BATTY_MERGE_SEEDS=7919,15838` runs these seeds alone, and
/// `TEST_RUNNER_BATTY_MERGE_SEEDS=x50` fifty times as many, all others than the routine ones.
///
/// Merging hundreds of arrangements takes long, so it is done off the main actor, which other tests need.
/// Only `RunAttachPlan` needs it, so each test asks for all of its rounds at once.
nonisolated struct RunArrangementMergeRandomTests {
    private typealias Mac = ArrangementMac

    /// A server's arrangement, and two Macs that attached to it and changed
    /// something. Each may not see some of the terminals.
    private struct Round {
        var start: RunArrangement
        var one: ArrangementMac
        var other: ArrangementMac
        /// The run's places in the end. Some have ended meanwhile.
        var slots: Set<String>

        @MainActor
        init(_ seed: UInt64, strange: Bool = true, changes: ClosedRange<Int> = 1...4, only: [Int]? = nil, endsSome: Bool = true, hasLate: Bool = true, hidesSome: Bool = true) {
            var random = RunningProjectRandom(state: seed)
            let start = ArrangementMac.randomArrangement(&random, strange: strange, depth: random.chance(15) ? 3 : 2)
            // One that the arrangement doesn't have yet.
            let placed = ArrangementMac.slots(start)
            let all = placed + (hasLate && random.chance(30) ? ["late"] : [])
            func mac(_ name: String) -> ArrangementMac {
                var mac = ArrangementMac(name, on: start, slots: all, hidden: Set(all.dropFirst().filter { _ in hidesSome && random.chance(10) }), random: &random)
                mac.change(&random, times: Int.random(in: changes, using: &random), only: only)
                return mac
            }
            let (one, other) = (mac("one"), mac("other"))
            var slots = Set(all + one.added + other.added)
            if endsSome { slots = Set(slots.sorted().filter { $0 == placed[0] || !random.chance(5) }) }
            (self.start, self.one, self.other, self.slots) = (start, one, other, slots)
        }

        func applying(_ mac: ArrangementMac, to arrangement: RunArrangement) -> RunArrangement {
            arrangement.applying(from: mac.base, to: mac.shown, keeping: slots)
        }
    }

    private static let chosen = ProcessInfo.processInfo.environment["BATTY_MERGE_SEEDS"] ?? ""

    private static func seeds(_ count: UInt64) -> [UInt64] {
        if let times = UInt64(chosen.dropFirst()), chosen.hasPrefix("x") { return (1...count * times).map { $0 &* 86_028_121 &+ 17 } }
        let seeds = chosen.split(separator: ",").compactMap { UInt64($0) }
        return seeds.isEmpty ? (1...count).map { $0 &* 7_919 } : seeds
    }

    @MainActor
    private static func rounds(_ count: UInt64, _ make: @MainActor (UInt64) -> Round = { Round($0) }) -> [(seed: UInt64, round: Round)] {
        seeds(count).map { ($0, make($0)) }
    }

    private func round(_ seed: UInt64, _ round: Round, _ arrangements: RunArrangement...) -> Comment {
        let lines = [round.start] + arrangements
        return Comment(rawValue: (["seed \(seed)"] + lines.map { "S " + $0.root.text } + [round.one, round.other].flatMap { mac in
            [mac.base, mac.shown].map { "M " + ($0.root.map { $0.text(\.text) } ?? "-") }
        }).joined(separator: "\n"))
    }

    /// The Panes that hold terminals, whatever the order of their Tabs.
    private func groups(_ arrangement: RunArrangement) -> Set<Set<String>> { Set(arrangement.root.leaves.map { Set($0.slots) }.filter { !$0.isEmpty }) }

    private func sizesAreValid(_ node: RunArrangement.Node) -> Bool {
        guard case .split(let split) = node else { return true }
        let sizes = split.sizes ?? RunArrangement.Node.equalShares(split.children.count)
        return sizes.count == split.children.count && sizes.allSatisfy { $0 > 0.0005 && $0 < 1 || split.children.count == 1 } && abs(sizes.reduce(0, +) - 1) < 1e-6 && split.children.allSatisfy(sizesAreValid)
    }

    @Test func noMergeLosesOrRepeatsAPlace() async {
        for (seed, round) in await Self.rounds(60) {
            let theirs = round.applying(round.other, to: round.start)
            let merged = round.applying(round.one, to: theirs)
            guard merged != theirs else { continue }

            let places = Mac.slots(merged)
            #expect(Set(places).count == places.count, "seed \(seed)")
            // Of the run and of no other, and all that either side has.
            #expect(Set(places) == round.slots.intersection(Mac.slots(theirs) + round.one.panes.flatMap(\.slots)), "seed \(seed)")
            for case .terminals(let pane) in merged.root.leaves {
                #expect(!pane.slots.isEmpty, "seed \(seed)")
                #expect(pane.active.map(pane.slots.contains) ?? true, "seed \(seed)")
            }

            // Tabs that nobody took elsewhere are still together.
            let now = Dictionary(merged.root.leaves.enumerated().flatMap { index, pane in pane.slots.map { ($0, index) } }, uniquingKeysWith: { first, _ in first })
            for pane in theirs.root.leaves {
                #expect(Set(pane.slots.filter { !round.one.reopened.contains($0) }.compactMap { now[$0] }).count <= 1, "seed \(seed)")
            }

            // Every view that nobody closed, and the ones added here.
            let (had, has) = (Mac.views(theirs), Mac.views(merged))
            let closed = Set(round.one.closedViews)
            for (view, count) in had where !closed.contains(view) { #expect(has[view, default: 0] >= count, "seed \(seed): \(view)") }
            let before = Set((round.one.base.root?.leaves ?? []).map(\.id))
            for view in round.one.panes.filter({ !before.contains($0.id) }).compactMap(\.view) { #expect(has[view, default: 0] > 0, "seed \(seed)") }

            // What only a newer Batty knows goes with a Pane that is gone, or with
            // a Split that has none left, and never else.
            let kept = Set(Mac.marks(merged.root.json))
            func isGone(_ pane: RunArrangement.Node) -> Bool {
                if case .view(let view) = pane { return closed.contains(.init(view)) }
                return !pane.slots.isEmpty && !pane.slots.contains { now[$0] != nil && !round.one.reopened.contains($0) }
            }
            func ending(_ node: RunArrangement.Node) -> [Int] {
                if node.leaves.allSatisfy(isGone) { return Mac.marks(node.json) }
                if case .split(let split) = node { return split.children.flatMap(ending) } else { return [] }
            }
            let ends = ending(theirs.root)
            #expect(kept.isSuperset(of: Set(Mac.marks(theirs.root.json)).subtracting(ends)), "seed \(seed)")
            #expect(merged.others == theirs.others && merged.origins == theirs.origins && merged.saved == (theirs.saved ?? theirs.places), "seed \(seed)")
            #expect(sizesAreValid(merged.root), "seed \(seed)")
            if merged.root.leaves.count <= RunArrangement.maxPanes { #expect(merged.encoded().flatMap(RunArrangement.init(decoding:)) == merged, "seed \(seed)") }
        }
    }

    @Test func nothingChangedMeansNothingToWrite() async {
        for (seed, made) in await Self.rounds(45) {
            var round = made
            let theirs = round.applying(round.other, to: round.start)
            var idle = round.one
            idle.shown = idle.base
            #expect(round.applying(idle, to: theirs) == theirs, self.round(seed, round, theirs))
            // Neither does ⌘W, from any state.
            var random = RunningProjectRandom(state: seed)
            let written = round.applying(round.one, to: theirs)
            for _ in 0..<3 {
                round.one.base = round.one.shown
                round.one.closeTabs(&random)
                #expect(round.applying(round.one, to: written) == written, self.round(seed, round, written, round.applying(round.one, to: written)))
            }
        }
    }

    @Test func applyingTwiceIsApplyingOnce() async {
        var checked = 0
        for (seed, round) in await Self.rounds(60) {
            let theirs = round.applying(round.other, to: round.start)
            // An equal view that the other Mac closed or added can't be told from this one's.
            let (had, before) = (Mac.views(theirs), Mac.views(round.start))
            if (round.one.closedViews + round.one.addedViews).contains(where: { had[$0] != before[$0] }) { continue }
            let once = round.applying(round.one, to: theirs)
            // Nor, once both rearranged the Panes, which of two equal ones is which.
            if round.other.changedPanes, Mac.views(once).values.contains(where: { $0 > 1 }) { continue }
            checked += 1
            #expect(round.applying(round.one, to: once) == once, self.round(seed, round, theirs, once, round.applying(round.one, to: once)))
        }
        #expect(checked > 8 || !Self.chosen.isEmpty)
    }

    /// Alone, the next attach shows what was shown here.
    @Test func aloneTheNextAttachShowsTheSame() async throws {
        // Without what keeps its place unseen.
        let rounds = await Self.rounds(45) { Round($0, strange: false, only: [0, 1, 2, 3, 4, 5, 7], endsSome: false, hidesSome: false) }
        let merges = rounds.map { $0.round.applying($0.round.one, to: $0.round.start) }
        let attached = await MainActor.run {
            zip(rounds, merges).map { made, merged in
                var random = RunningProjectRandom(state: made.seed)
                return ArrangementMac("next", on: merged, slots: made.round.slots.sorted(), random: &random)
            }
        }
        for ((seed, round), (merged, next)) in zip(rounds, zip(merges, attached)) {
            guard round.one.shown.root != round.one.base.root else { continue }
            #expect(next.shown.root?.shape == round.one.shown.root?.shape, self.round(seed, round, merged))
            for (shown, pane) in zip(next.panes, round.one.panes) {
                #expect(shown.view == pane.view && pane.slots.allSatisfy(shown.slots.contains), self.round(seed, round, merged))
            }
            for (shown, split) in zip(next.shown.root?.splits ?? [], round.one.shown.root?.splits ?? []) {
                #expect(zip(shown.shares, split.shares).allSatisfy { abs($0 - $1) <= 0.0051 }, self.round(seed, round, merged))
            }
        }
    }

    @Test func everyMergeCanBeAttached() async throws {
        let rounds = await Self.rounds(45)
        let merges = rounds.map { $0.round.applying($0.round.one, to: $0.round.applying($0.round.other, to: $0.round.start)) }
        await MainActor.run { for ((seed, round), merged) in zip(rounds, merges) {
            let slots = round.slots.sorted()
            let plan = RunAttachPlan.make(run: RunningProjectFixtures.run(slots.map { RunningProjectFixtures.running($0) }), terminals: [], arrangement: merged, savedLayout: nil)
            #expect(plan.tabs.map(\.slot).sorted() == slots && plan.layout != nil, "seed \(seed)")
            #expect(plan.layout?.panes.allSatisfy { $0.kind != .terminal || !$0.tabs.isEmpty } == true, "seed \(seed)")
        } }
    }

    /// Whichever Mac is first, the same Panes with the same Tabs are there. The
    /// Splits are the same too, unless both changed them: then those of the first stay.
    @Test func theOrderOfTwoMacsDecidesOnlyTheSplits() async {
        var same = 0
        // Without closed Tabs that come back in another Pane: where that leaves
        // the Pane they came from, the order does decide.
        // Ended Tabs and a terminal without a place leave open which Pane was meant.
        for (seed, round) in await Self.rounds(60, { Round($0, only: Array(0...8), endsSome: false, hasLate: false) }) {
            // Two equal views are one, and one view can't be closed and changed.
            let touched = [round.one, round.other].map { Set($0.closedViews + $0.addedViews) }
            if !touched[0].isDisjoint(with: touched[1]) { continue }
            let (first, last) = (round.applying(round.other, to: round.applying(round.one, to: round.start)), round.applying(round.one, to: round.applying(round.other, to: round.start)))
            #expect(Set(Mac.slots(first)) == Set(Mac.slots(last)), "seed \(seed)")
            #expect(groups(first) == groups(last), self.round(seed, round, first, last))
            #expect(first.root.leaves.flatMap { Mac.marks($0.json) }.sorted() == last.root.leaves.flatMap { Mac.marks($0.json) }.sorted(), "seed \(seed)")
            #expect(Set(Mac.views(first).keys) == Set(Mac.views(last).keys), "seed \(seed)")
            guard !round.one.changedPanes || !round.other.changedPanes else { continue }
            // Which of two equal views is which, only their order says.
            if Mac.views(round.start).keys.contains(where: touched[0].union(touched[1]).contains) { continue }
            same += 1
            #expect(shape(first.root) == shape(last.root), self.round(seed, round, first, last))
        }
        #expect(same > 4 || !Self.chosen.isEmpty)
    }

    /// Splits, views and Panes, without sizes and without the order of the Tabs.
    private func shape(_ node: RunArrangement.Node) -> [String] {
        switch node {
        case .split(let split): [split.direction.rawValue + "("] + split.children.flatMap(shape) + [")"]
        case .terminals(let pane): [pane.slots.sorted().joined(separator: " ")]
        case .view(let view): ["\(ShownArrangement.View(view))"]
        case .unknown(let object): ["\(ArrangementMac.marks(.object(object)))"]
        }
    }

    /// 64 Panes, and as many Tabs as fit into what a server takes.
    @Test func theLargestArrangementIsMerged() async throws {
        var random = RunningProjectRandom(state: 64)
        func node(_ panes: Range<Int>, _ direction: SplitDirection) -> RunArrangement.Node {
            if panes.count == 1 { return .terminals(.init(slots: (0..<23).map { _ in random.uuid().uuidString.lowercased() })) }
            let half = panes.lowerBound + panes.count / 2
            let across: SplitDirection = direction == .horizontal ? .vertical : .horizontal
            return .split(.init(direction: direction, children: [node(panes.lowerBound..<half, across), node(half..<panes.upperBound, across)]))
        }
        let start = RunArrangement(root: node(0..<64, .horizontal), saved: [:])
        let slots = Mac.slots(start)
        #expect(try #require(start.encoded()).utf8.count > 55_000)
        var mac = await ArrangementMac("mac", on: start, slots: slots, random: &random)
        mac.change(&random, times: 12, only: [0, 4, 5])
        let merged = start.applying(from: mac.base, to: mac.shown, keeping: Set(slots + mac.added))
        #expect(merged != start && Set(Mac.slots(merged)) == Set(slots + mac.added) && Mac.slots(merged).count == slots.count + mac.added.count)
        #expect(merged.encoded() != nil)
    }
}

private nonisolated extension ShownArrangement.Pane {
    var view: ShownArrangement.View? { if case .view(let view) = content { view } else { nil } }
}
