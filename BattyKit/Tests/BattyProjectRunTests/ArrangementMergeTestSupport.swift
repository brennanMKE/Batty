// ArrangementMergeTestSupport.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation

/// A Mac that shows a running Project, with what its user can do to the Panes
/// and Tabs, as Batty does it.
nonisolated struct ArrangementMac {
    typealias Pane = ShownArrangement.Pane
    typealias Tree = ShownArrangement.Tree
    typealias Random = RunningProjectRandom

    /// What it showed when nothing of the user's was waiting.
    var base: ShownArrangement
    var shown: ShownArrangement
    /// The new places, which the run has now.
    private(set) var added: [String] = []
    /// Also what a view showed before it was changed.
    private(set) var closedViews: [ShownArrangement.View] = []
    /// Also what a view shows since it was changed.
    private(set) var addedViews: [ShownArrangement.View] = []
    /// It added, closed or swapped a Pane, or put a Tab somewhere else.
    private(set) var changedPanes = false
    private(set) var reopened: Set<String> = []
    private let name: String

    /// Attaches to `arrangement` through `RunAttachPlan`. `hidden` are the
    /// places that this Mac may not see.
    @MainActor
    init(_ name: String, on arrangement: RunArrangement, slots: [String], hidden: Set<String> = [], random: inout Random) {
        self.name = name
        let plan = RunAttachPlan.make(run: RunningProjectFixtures.run(slots.filter { !hidden.contains($0) }.map { RunningProjectFixtures.running($0) }),
                                      terminals: [], arrangement: arrangement, savedLayout: nil)
        base = ShownArrangement(root: plan.layout.flatMap { Self.tree($0, plan.tabs, &random) })
        shown = base
    }

    @MainActor
    static func tree(_ layout: ProjectLayout, _ tabs: [RunAttachPlan.Tab], _ random: inout Random) -> Tree? {
        let fractions = layout.validFractions()
        var (pane, split) = (0, 0)
        func node(_ saved: ProjectLayoutNode) -> Tree {
            switch saved {
            case .pane(let saved):
                defer { pane += 1 }
                let content: ShownArrangement.Content = saved.kind == .terminal
                    ? .terminals(slots: tabs.filter { $0.pane == pane }.map(\.slot)) : .view(.init(RunArrangement.View(saved, isFocused: false)))
                return .leaf(Pane(id: random.uuid(), content: content))
            case .split(let direction, let children):
                let sizes = fractions?[split] ?? RunArrangement.Node.equalShares(children.count)
                split += 1
                return .split(.init(direction: direction, children: children.map(node), sizes: sizes))
            }
        }
        return node(layout.root)
    }

    var panes: [Pane] { shown.root?.leaves ?? [] }

    // MARK: - What a user does

    mutating func change(_ random: inout Random, times: Int, only: [Int]? = nil, closed: [String] = []) {
        for _ in 0..<times {
            switch only.map({ $0.randomElement(using: &random) ?? 0 }) ?? Int.random(in: 0..<10, using: &random) {
            case 0, 1: addTab(&random)
            case 2: split(&random, with: .terminals(slots: [newSlot()]))
            case 3: split(&random, with: .view(Self.randomView(&random)))
            case 4: swap(&random)
            case 5: resize(&random)
            case 6: closeTabs(&random)
            case 7: closeView(&random)
            case 8: changeView(&random)
            default: reopen(&random)
            }
        }
    }

    private mutating func newSlot() -> String {
        added.append("\(name)-\(added.count)")
        return added[added.count - 1]
    }

    private mutating func addTab(_ random: inout Random) {
        guard let pane = panes.filter({ $0.isTerminal }).randomElement(using: &random) else { return }
        let slot = newSlot()
        update(pane.id) { if case .terminals(let slots) = $0 { .terminals(slots: slots + [slot]) } else { $0 } }
    }

    /// Beside a Pane, or along the whole Session. A chain in one direction
    /// gets equal sizes, as `SplitTree` gives it.
    private mutating func split(_ random: inout Random, with content: ShownArrangement.Content) {
        let new = Tree.leaf(Pane(id: random.uuid(), content: content))
        changedPanes = true
        if case .view(let view) = content { addedViews.append(view) }
        guard let root = shown.root, let target = panes.randomElement(using: &random)?.id else { shown.root = new; return }
        let direction: SplitDirection = random.chance(50) ? .horizontal : .vertical
        func insert(_ node: Tree) -> Tree {
            switch node {
            case .leaf(let pane): return pane.id == target ? .split(.init(direction: direction, children: [node, new], sizes: [0.5, 0.5])) : node
            case .split(var split):
                if split.direction == direction, let index = split.children.firstIndex(where: { if case .leaf(let pane) = $0 { pane.id == target } else { false } }) {
                    split.children.insert(new, at: index + 1)
                    split.sizes = RunArrangement.Node.equalShares(split.children.count)
                } else {
                    split.children = split.children.map(insert)
                }
                return .split(split)
            }
        }
        shown.root = random.chance(20) ? Tree.joined(.init(direction: direction, children: [root, new], sizes: [0.5, 0.5])) : insert(root)
    }

    private mutating func swap(_ random: inout Random) {
        let all = panes
        guard all.count > 1, let one = all.randomElement(using: &random), let other = all.filter({ $0.id != one.id }).randomElement(using: &random) else { return }
        changedPanes = true
        shown.root = shown.root?.compactMap { $0.id == one.id ? other : $0.id == other.id ? one : $0 }
    }

    mutating func resize(_ random: inout Random) {
        guard let count = shown.root?.splits.count, count > 0 else { return }
        let chosen = Int.random(in: 0..<count, using: &random)
        var index = -1
        shown.root = shown.root?.mapSplits { split in
            index += 1
            guard index == chosen else { return split }
            var split = split
            split.sizes = RunArrangement.Node.shares(split.children.map { _ in Double.random(in: 0.1...1, using: &random) })
            return split
        }
    }

    /// ⌘W: the terminals run on. A Pane goes with its last Tab.
    mutating func closeTabs(_ random: inout Random) {
        guard let pane = panes.filter({ $0.isTerminal }).randomElement(using: &random), case .terminals(var slots) = pane.content, panes.count > 1 || slots.count > 1 else { return }
        if random.chance(40) { slots = [] } else { slots.remove(at: Int.random(in: slots.indices, using: &random)) }
        if slots.isEmpty { remove(pane.id) } else { update(pane.id) { _ in .terminals(slots: slots) } }
    }

    mutating func closeView(_ random: inout Random) {
        guard panes.count > 1, let pane = panes.filter({ !$0.isTerminal }).randomElement(using: &random), case .view(let view) = pane.content else { return }
        closedViews.append(view)
        changedPanes = true
        remove(pane.id)
    }

    private mutating func changeView(_ random: inout Random) {
        guard let pane = panes.filter({ if case .view(let view) = $0.content { view.kind == "git-status" } else { false } }).randomElement(using: &random),
              case .view(var view) = pane.content else { return }
        closedViews.append(view)
        view.repositoryPath = ["web", "api", "docs", nil].randomElement(using: &random)!
        addedViews.append(view)
        update(pane.id) { _ in .view(view) }
    }

    /// A Tab that was closed here comes back in any Pane.
    private mutating func reopen(_ random: inout Random) {
        let there = Set(panes.flatMap(\.slots))
        let closed = ((base.root?.leaves ?? []).flatMap(\.slots) + added).filter { !there.contains($0) }
        guard let slot = closed.randomElement(using: &random), let pane = panes.filter({ $0.isTerminal }).randomElement(using: &random) else { return }
        reopened.insert(slot)
        changedPanes = true
        update(pane.id) { if case .terminals(let slots) = $0 { .terminals(slots: slots + [slot]) } else { $0 } }
    }

    private mutating func update(_ id: UUID, _ transform: (ShownArrangement.Content) -> ShownArrangement.Content) {
        shown.root = shown.root?.compactMap { $0.id == id ? Pane(id: id, content: transform($0.content)) : $0 }
    }

    /// Its neighbor takes all the room, as in a `SplitTree`.
    private mutating func remove(_ id: UUID) {
        func without(_ node: Tree) -> Tree? {
            guard case .split(var split) = node else { return node.leaves.first?.id == id ? nil : node }
            var shares = split.shares
            for (index, child) in split.children.enumerated().reversed() where child.leaves.contains(where: { $0.id == id }) {
                if let child = without(child) { split.children[index] = child; continue }
                split.children.remove(at: index)
                let share = shares.remove(at: index)
                if !shares.isEmpty { shares[max(index - 1, 0)] += share }
            }
            split.sizes = shares
            return .joined(split)
        }
        shown.root = shown.root.flatMap(without)
    }

    // MARK: - Arrangements

    static func randomView(_ random: inout Random) -> ShownArrangement.View {
        switch Int.random(in: 0..<4, using: &random) {
        case 0: .init(kind: "logs", predicate: "process == \"x\"", level: "debug")
        case 1: .init(kind: "system-metrics")
        default: .init(kind: "git-status", repositoryPath: ["web", "api", nil].randomElement(using: &random)!)
        }
    }

    /// With `strange`, also what only a newer Batty knows, each with a number of
    /// its own at `mark`.
    static func randomArrangement(_ random: inout Random, strange: Bool, depth: Int = 3) -> RunArrangement {
        var (slots, marks) = (0, 0)
        func others(_ percent: Int) -> [String: ProjectJSONValue] {
            guard strange, random.chance(percent) else { return [:] }
            marks += 1
            return ["mark": .int(marks)]
        }
        func terminals() -> RunArrangement.Node {
            let own = (0..<Int.random(in: 1...3, using: &random)).map { "s\(slots + $0)" }
            slots += own.count
            return .terminals(.init(slots: own, active: own.randomElement(using: &random), isHidden: random.chance(10), others: others(15)))
        }
        func node(_ depth: Int, _ around: SplitDirection?) -> RunArrangement.Node {
            if depth > 0, random.chance(65) {
                let count = Int.random(in: 2...4, using: &random)
                let direction: SplitDirection = around.map { $0 == .horizontal ? .vertical : .horizontal } ?? (random.chance(50) ? .horizontal : .vertical)
                let sizes = random.chance(70) ? RunArrangement.Node.shares((0..<count).map { _ in Double.random(in: 0.1...1, using: &random) }) : nil
                let children = (0..<count).map { _ in node(depth - 1, direction) }
                return .split(.init(direction: direction, children: children, sizes: sizes, others: others(15)))
            }
            switch Int.random(in: 0..<10, using: &random) {
            case 0, 1:
                var view = Self.randomView(&random).arranged
                view.others = others(20)
                return .view(view)
            case 2 where strange:
                marks += 1
                return random.chance(50) ? .unknown(["stack": .array([.string("x")]), "mark": .int(marks)])
                    : .view(.init(kind: "map", object: ["kind": .string("map"), "mark": .int(marks)]))
            default: return terminals()
            }
        }
        var root = node(depth, nil)
        if !root.leaves.contains(where: { !$0.slots.isEmpty }) { root = terminals() }
        var arrangement = RunArrangement(root: root, titles: ["s0": "Tests"], saved: random.chance(50) ? ["s0": .init(pane: 0, tab: 0)] : nil)
        if strange { arrangement.others = ["later": .bool(true)] }
        return arrangement
    }

    static func slots(_ arrangement: RunArrangement) -> [String] { arrangement.root.leaves.flatMap(\.slots) }

    static func views(_ arrangement: RunArrangement) -> [ShownArrangement.View: Int] {
        Dictionary(arrangement.root.leaves.compactMap { if case .view(let view) = $0 { (ShownArrangement.View(view), 1) } else { nil } }, uniquingKeysWith: +)
    }

    /// The numbers of everything that only a newer Batty knows.
    static func marks(_ value: ProjectJSONValue) -> [Int] {
        switch value {
        case .object(let object): object.flatMap { key, value in if key == "mark", case .int(let mark) = value { [mark] } else { marks(value) } }.sorted()
        case .array(let values): values.flatMap(marks).sorted()
        default: []
        }
    }
}

nonisolated extension ShownArrangement.Pane {
    var isTerminal: Bool { if case .terminals = content { true } else { false } }
    var slots: [String] { if case .terminals(let slots) = content { slots } else { [] } }
}

// MARK: - To read a failure

nonisolated extension ShownArrangement.Pane {
    var text: String {
        switch content {
        case .terminals(let slots): "[" + slots.joined(separator: " ") + "]"
        case .view(let view): "<" + view.kind + (view.repositoryPath.map { ":" + $0 } ?? "") + ">"
        }
    }
}

nonisolated extension ArrangementTree {
    func text(_ leaf: (Leaf) -> String) -> String {
        switch self {
        case .leaf(let value): return leaf(value)
        case .split(let split): return (split.direction == .horizontal ? "H(" : "V(") + zip(split.children, split.shares).map { "\($0.text(leaf)) \(Int(($1 * 100).rounded()))" }.joined(separator: " ") + ")"
        }
    }
}

nonisolated extension RunArrangement.Node {
    var text: String {
        switch self {
        case .terminals(let pane): return "[" + pane.slots.joined(separator: " ") + "]"
        case .view(let view): return "<" + view.kind + (ShownArrangement.View(view).repositoryPath.map { ":" + $0 } ?? "") + ">"
        case .unknown: return "?"
        case .split(let split):
            let sizes = split.sizes ?? RunArrangement.Node.equalShares(split.children.count)
            return (split.direction == .horizontal ? "H(" : "V(") + zip(split.children, sizes).map { "\($0.text) \(Int(($1 * 100).rounded()))" }.joined(separator: " ") + ")"
        }
    }
}
