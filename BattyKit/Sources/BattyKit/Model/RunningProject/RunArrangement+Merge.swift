// RunArrangement+Merge.swift

import Foundation

nonisolated extension RunArrangement {
    /// This arrangement, the server's, with what this Mac's user changed: from
    /// `before` to `now`. `slots` are the run's places as the server just listed
    /// them, whatever their state; others go. The same arrangement when there is
    /// nothing to write.
    ///
    /// What isn't in `now` is never taken for removed, but for a view that was
    /// in `before`. While the server still has the Splits of `before`, those of
    /// `now` are taken, and what only the server has goes back beside its old
    /// neighbor. Otherwise the server's stay, and the change is made in them.
    /// Two views that show the same are one and the same to this.
    ///
    /// Whether the result can be written, `encoded()` tells.
    func applying(from before: ShownArrangement, to now: ShownArrangement, keeping slots: Set<String>) -> RunArrangement {
        guard before.root != now.root, let root = ArrangementMerge(theirs: root, before: before, now: now, keeping: slots).root else { return self }
        var result = self
        result.root = root
        // The places are the start's only until somebody else than the start writes.
        if saved == nil { result.saved = Self.placesAtStart(self.root) }
        // A Tab that isn't shown was closed with ⌘W, or can't be seen: its name stays.
        for slot in (now.root?.leaves ?? []).flatMap(\.slots) {
            let title = now.titles[slot]
            if before.titles[slot] != title || (titles[slot] == nil && title != nil) { result.titles[slot] = title }
        }
        result.titles = result.titles.filter { slots.contains($0.key) }
        return result
    }

    /// `places`, off the main actor.
    private static func placesAtStart(_ root: Node) -> [String: Place] {
        var places: [String: Place] = [:]
        for (pane, node) in root.panes.enumerated() {
            for (tab, slot) in node.ownSlots.enumerated() where places[slot] == nil { places[slot] = Place(pane: pane, tab: tab) }
        }
        return places
    }
}

/// One merge. Every Pane of either side is a number: the server's in their
/// order, then those that only this Mac has.
private nonisolated struct ArrangementMerge {
    typealias Tree = ArrangementTree<Int>
    typealias Shown = ArrangementTree<ShownArrangement.Pane>

    /// Nil when there is nothing to write.
    private(set) var root: RunArrangement.Node?

    /// Shares that differ by less are the same.
    private static let tolerance = 0.005

    private var panes: [RunArrangement.Node] = []
    private var theirs: Tree?
    private var before: Tree?
    private var now: Tree?
    /// `before` and `now` with all that was and is shown, for the sizes. What
    /// the server doesn't have has a number of its own. Swapped Panes are at
    /// their new places in both.
    private var allBefore: Tree?
    private var allNow: Tree?
    /// The Pane of `before` at a place, and the one that is there in `now`.
    private var swaps: [Int: Int] = [:]
    /// The server's Panes that this Mac's user closed for good or took the last
    /// Tab from.
    private var removed: Set<Int> = []
    /// Something was added, moved or changed, or a view closed. Without it the
    /// sizes are all that can be different.
    private var hasNews = false
    /// The server has every Pane of `before`.
    private var hasAllOfBefore = true

    init(theirs node: RunArrangement.Node, before: ShownArrangement, now: ShownArrangement, keeping slots: Set<String>) {
        theirs = tidied(node, keeping: slots)
        let tidy = theirs.map(written)
        // A place that only a node of a newer Batty has is there, not here as well.
        let own = slots.subtracting(node.unknownTexts.subtracting(panes.flatMap(\.ownSlots)))
        let old = Self.kept(before.root, own)
        let new = Self.kept(now.root, own)
        pair(old, new)
        guard let merged = merged() else { return }
        let result = written(merged)
        if result != tidy { root = result }
    }

    // MARK: - The server's Panes

    private mutating func add(_ pane: RunArrangement.Node) -> Tree {
        panes.append(pane)
        return .leaf(panes.count - 1)
    }

    /// Without the places that the run no longer has, and Panes that have none.
    private mutating func tidied(_ node: RunArrangement.Node, keeping slots: Set<String>) -> Tree? {
        switch node {
        case .terminals(var terminals):
            let kept = terminals.slots.filter(slots.contains)
            if kept.isEmpty, !terminals.slots.isEmpty || terminals.others.isEmpty { return nil }
            terminals.slots = kept
            return add(.terminals(terminals.withoutStrayActive))
        case .view, .unknown:
            return add(node)
        case .split(let split):
            if split.children.isEmpty { return split.others.isEmpty ? nil : add(node) }
            var children: [Tree] = []
            var sizes: [Double] = []
            let written = split.sizes.flatMap { $0.count == split.children.count ? $0 : nil }
            for (index, child) in split.children.enumerated() {
                guard let child = tidied(child, keeping: slots) else { continue }
                children.append(child)
                sizes.append(written?[index] ?? 1)
            }
            return .joined(.init(direction: split.direction, children: children, sizes: written == nil ? nil : sizes, others: split.others))
        }
    }

    private func written(_ tree: Tree) -> RunArrangement.Node {
        switch tree {
        case .leaf(let pane): panes[pane]
        case .split(let split): .split(.init(direction: split.direction, children: split.children.map(written), sizes: split.sizes, others: split.others))
        }
    }

    /// Each place once: `shown` can come from a damaged file.
    private static func kept(_ shown: Shown?, _ slots: Set<String>) -> Shown? {
        var slots = slots
        return shown?.compactMap { pane in
            guard case .terminals(let own) = pane.content else { return pane }
            return .init(id: pane.id, content: .terminals(slots: own.filter { slots.remove($0) != nil }))
        }
    }

    // MARK: - Which Pane is which

    /// Finds the server's Pane for each of this Mac's, by its places or by what
    /// the view shows, and puts this Mac's Tabs and settings into it.
    private mutating func pair(_ old: Shown?, _ new: Shown?) {
        let (oldPanes, newPanes) = (old?.leaves ?? [], new?.leaves ?? [])
        let origins = Self.origins(of: newPanes, in: oldPanes)
        var successors: [Int?] = Array(repeating: nil, count: oldPanes.count)
        for (index, origin) in origins.enumerated() { if let origin { successors[origin] = index } }

        var place: [String: Int] = [:]
        for (index, pane) in panes.enumerated() { for slot in pane.ownSlots { place[slot] = index } }
        let known = Set(place.keys)
        var home: [String: Int] = [:]
        for (index, pane) in oldPanes.enumerated() { for slot in pane.slots { home[slot] = index } }
        var moved: Set<String> = []
        for (index, pane) in newPanes.enumerated() { for slot in pane.slots where origins[index] == nil || home[slot] != origins[index] { moved.insert(slot) } }

        var free = Set(panes.indices)
        var oldLeaf: [Int?] = Array(repeating: nil, count: oldPanes.count)
        var newLeaf: [Int?] = Array(repeating: nil, count: newPanes.count)

        /// A free Pane of the server is the one here that has the first of its
        /// places: one that came from another Pane is behind those. Where both
        /// name the same place first, no other claim counts, so that moved Panes
        /// are found again.
        func claim(_ home: [String: Int], _ leaves: inout [Int?], _ own: [ShownArrangement.Pane]) {
            for (owner, pane) in own.enumerated() where leaves[owner] == nil {
                guard let slot = pane.slots.first(where: { home[$0] == owner && place[$0] != nil }), let leaf = place[slot], free.contains(leaf),
                      panes[leaf].ownSlots.first(where: { home[$0] != nil }) == slot else { continue }
                leaves[owner] = leaf
                free.remove(leaf)
            }
            for leaf in panes.indices where free.contains(leaf) {
                guard let owner = panes[leaf].ownSlots.lazy.compactMap({ home[$0] }).first(where: { leaves[$0] == nil }) else { continue }
                leaves[owner] = leaf
                free.remove(leaf)
            }
        }
        claim(home.filter { !moved.contains($0.key) }, &oldLeaf, oldPanes)
        for view in Set(oldPanes.compactMap(\.view)) {
            let own = oldPanes.indices.filter { oldPanes[$0].view == view }
            let shown = newPanes.indices.filter { newPanes[$0].view == view }
            let there = panes.indices.filter { free.contains($0) && panes[$0].shownView == view }
            // The new ones are there already.
            if shown.count > own.count, there.count >= shown.count {
                for (index, leaf) in zip(shown, there) {
                    newLeaf[index] = leaf
                    if let origin = origins[index] { oldLeaf[origin] = leaf }
                    free.remove(leaf)
                }
                continue
            }
            // With too few, those that this Mac still shows come first: the
            // others are gone there already.
            let claims = own.count <= there.count ? own : own.sorted { rank($0) < rank($1) }.prefix(there.count).sorted()
            func rank(_ index: Int) -> (Int, Int) {
                guard let successor = successors[index] else { return (2, index) }
                return (newPanes[successor].view == view ? 0 : 1, index)
            }
            for (index, leaf) in zip(claims, there) { oldLeaf[index] = leaf; free.remove(leaf) }
        }
        for (index, origin) in origins.enumerated() { newLeaf[index] = newLeaf[index] ?? origin.flatMap { oldLeaf[$0] } }
        var next: [String: Int] = [:]
        for (index, pane) in newPanes.enumerated() where newLeaf[index] == nil { for slot in pane.slots { next[slot] = index } }
        claim(next, &newLeaf, newPanes)
        for (index, pane) in newPanes.enumerated() where newLeaf[index] == nil {
            guard let view = pane.view, let leaf = panes.indices.first(where: { free.contains($0) && panes[$0].shownView == view }) else { continue }
            newLeaf[index] = leaf
            free.remove(leaf)
        }
        // A Pane that is there only with Tabs of now wasn't there before.
        for (index, origin) in origins.enumerated() where newPanes[index].view != nil { if let origin { oldLeaf[origin] = newLeaf[index] } }
        let isOld = Set(oldPanes.map(\.id))
        // Another Mac can have changed what a view shows. That is enough for its
        // place, and too little to change or to close it.
        var alike: Set<Int> = []
        for kind in Set(oldPanes.compactMap(\.view?.kind)) {
            let own = oldPanes.indices.filter {
                oldLeaf[$0] == nil && oldPanes[$0].view?.kind == kind && successors[$0].map { isOld.contains(newPanes[$0].id) } ?? true
            }
            let there = panes.indices.filter { free.contains($0) && panes[$0].shownView?.kind == kind }
            guard own.count == there.count else { continue }
            for (index, leaf) in zip(own, there) {
                oldLeaf[index] = leaf
                if let successor = successors[index] { newLeaf[successor] = leaf }
                alike.insert(leaf)
                free.remove(leaf)
            }
        }
        for (index, pane) in newPanes.enumerated() where newLeaf[index] == nil {
            guard pane.view != nil || !pane.slots.isEmpty else { continue }
            // Of what was here before, only a Tab that never got its place is
            // new to the server. Another Mac closed or changed a view.
            guard origins[index] == nil || !isOld.contains(pane.id) || theirs == nil || pane.slots.contains(where: { !known.contains($0) }) else { continue }
            newLeaf[index] = panes.count
            panes.append(pane.view.map { .view($0.arranged) } ?? .terminals(.init(slots: [])))
        }

        var left: Set<Int> = []
        for (index, pane) in newPanes.enumerated() {
            guard let leaf = newLeaf[index] else { continue }
            if let view = pane.view {
                if let origin = origins[index], oldPanes[origin].view != view, !alike.contains(leaf), case .view(let there) = panes[leaf] { panes[leaf] = .view(view.written(in: there)) }
                continue
            }
            for slot in pane.slots {
                if let there = place[slot] {
                    guard moved.contains(slot), there != leaf else { continue }
                    panes[there].removeSlot(slot)
                    left.insert(there)
                }
                panes[leaf].appendSlot(slot)
                place[slot] = leaf
            }
        }

        removed = left.filter { panes[$0].ownSlots.isEmpty }
        for (index, pane) in oldPanes.enumerated() {
            if let leaf = oldLeaf[index] {
                if pane.view != nil, successors[index] == nil, !alike.contains(leaf) { removed.insert(leaf) }
            } else if pane.view != nil || pane.slots.contains(where: { known.contains($0) && !moved.contains($0) }) {
                hasAllOfBefore = false
            }
        }
        before = Self.numbered(old, oldLeaf)
        now = Self.numbered(new, newLeaf)
        if let before, let now, let from = before.plain(Set(now.leaves)), let to = now.plain(Set(before.leaves)), from.shape == to.shape {
            for (one, other) in zip(from.leaves, to.leaves) where one != other { swaps[one] = other }
        }
        hasNews = !moved.isEmpty || !swaps.isEmpty || newPanes.indices.contains { origins[$0] == nil && (newPanes[$0].view != nil || !newPanes[$0].slots.isEmpty) }
            || oldPanes.indices.contains { oldPanes[$0].view != nil && successors[$0].flatMap { newPanes[$0].view } != oldPanes[$0].view }
        let closed = panes.count
        allBefore = Self.numbered(old, oldLeaf.enumerated().map { index, leaf in leaf ?? successors[index].flatMap { newLeaf[$0] } ?? closed + index }).map(renamed)
        allNow = Self.numbered(new, newLeaf.enumerated().map { index, leaf in leaf ?? closed + (origins[index] ?? oldPanes.count + index) })
    }

    /// Which of `old` each Pane of `new` is. Two views that show the same can't
    /// be told apart on the server, so they aren't here: they keep their order.
    private static func origins(of new: [ShownArrangement.Pane], in old: [ShownArrangement.Pane]) -> [Int?] {
        let byID = Dictionary(old.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        var ids: Set<UUID> = []
        var origins: [Int?] = new.map { pane in
            // Two with one id, only a damaged file has.
            guard ids.insert(pane.id).inserted, let source = byID[pane.id] else { return nil }
            return old[source].view == nil && pane.view == nil ? source : nil
        }
        var isFree = old.map { $0.view != nil }
        for view in Set(new.compactMap(\.view)) {
            let shown = new.indices.filter { new[$0].view == view }
            let own = old.indices.filter { old[$0].view == view }
            let same = Set(shown.map { new[$0].id }).intersection(own.map { old[$0].id })
            // First those that are the same, and new ones last.
            func rank(_ pane: ShownArrangement.Pane) -> Int { same.contains(pane.id) ? 0 : byID[pane.id] != nil ? 1 : 2 }
            let count = min(own.count, shown.count)
            let sources = own.sorted { (rank(old[$0]), $0) < (rank(old[$1]), $1) }.prefix(count).sorted()
            let targets = shown.sorted { (rank(new[$0]), $0) < (rank(new[$1]), $1) }.prefix(count).sorted()
            for (target, source) in zip(targets, sources) { origins[target] = source; isFree[source] = false }
        }
        // The rest shows something else now.
        for (index, pane) in new.enumerated() where pane.view != nil && origins[index] == nil {
            guard let source = byID[pane.id], isFree[source] else { continue }
            origins[index] = source
            isFree[source] = false
        }
        return origins
    }

    private static func numbered(_ shown: Shown?, _ leaves: [Int?]) -> Tree? {
        var index = -1
        return shown?.compactMap { _ in
            index += 1
            return leaves[index]
        }
    }

    private func renamed(_ tree: Tree) -> Tree { tree.compactMap { swaps[$0] ?? $0 } ?? tree }

    // MARK: - Where they go

    /// Nil when nothing is left, or nothing changed.
    private func merged() -> Tree? {
        // Closed with ⌘W: the terminals run on, and nothing is written.
        if !hasNews, let allBefore, let allNow, allNow.isLike(allBefore.plain(Set(allNow.leaves))),
           now?.splits.contains(where: { change(of: $0) == .sizes }) != true { return nil }
        let rest = theirs?.compactMap { removed.contains($0) ? nil : $0 }
        guard let now else { return rest }
        guard let rest else { return now }
        let own = Set(now.leaves)
        if rest.plain(own)?.isLike(now) == true { return resized(rest) }
        guard let before else { return resized(grafting(rest, from: now, own.subtracting(rest.leaves))) }

        let old = Set(before.leaves)
        let isRearranged = !own.isSubset(of: old) || before.plain(own)?.isLike(now.plain(old)) != true
        let inPlace = resized(grafting(swapped(rest), from: now, own.subtracting(rest.leaves)))
        // New Panes alone find their place in the server's Splits.
        if swaps.isEmpty, inPlace.plain(own)?.isLike(now) == true { return inPlace }
        if isRearranged, hasAllOfBefore, theirs?.plain(old)?.isLike(before) == true, let mine = taking(now, over: rest) {
            return grafting(mine, from: rest, Set(rest.leaves).subtracting(own))
        }
        return inPlace
    }

    /// `now` with the sizes that only the server changed, and with the members of
    /// its Splits. Nil when one of those isn't in `now`, so that it isn't lost.
    private func taking(_ now: Tree, over rest: Tree) -> Tree? {
        let rest = renamed(rest)
        let shared = Set(now.leaves).intersection(rest.leaves)
        for split in rest.splits where !split.others.isEmpty && !shared.isDisjoint(with: split.leaves) {
            guard now.counterpart(of: split, among: shared) != nil else { return nil }
        }
        return now.mapSplits { split in
            guard let there = rest.counterpart(of: split, among: shared) else { return split }
            var split = split
            split.others = there.others
            if change(of: split) == .none {
                let sizes = zip(there.children, there.shares).filter { !shared.isDisjoint(with: $0.0.leaves) }.map(\.1)
                if sizes.count == split.children.count { split.sizes = there.sizes == nil ? nil : Tree.settled(sizes) }
            }
            return split
        }
    }

    private enum Change { case none, sizes, splits }

    /// What this Mac's user did to a Split of `now`.
    private func change(of split: Tree.Split) -> Change {
        guard let allBefore, let allNow, let now, let split = allNow.counterpart(of: split, among: Set(now.leaves)) else { return .splits }
        let shared = Set(allBefore.leaves).intersection(allNow.leaves)
        let isGrown = split.children.contains { shared.isDisjoint(with: $0.leaves) }
        // With a view closed in it, a Split can be another one than before.
        guard let old = allBefore.counterpart(of: split, among: shared) else { return isGrown || !removed.isEmpty ? .sizes : .splits }
        if isGrown { return .sizes }
        let lost = old.children.filter { shared.isDisjoint(with: $0.leaves) }
        // Closed with its Tabs, a Pane is still in the Project, and so is its room.
        if !lost.isEmpty { return lost.contains { !removed.isDisjoint(with: $0.leaves) } ? .sizes : .none }
        return Self.areSame(old.shares, split.shares) ? .none : .sizes
    }

    private static func areSame(_ one: [Double], _ other: [Double]) -> Bool {
        zip(one, other).allSatisfy { abs($0 - $1) <= tolerance }
    }

    /// The sizes that were changed here, where a Split still has the same Panes.
    private func resized(_ tree: Tree) -> Tree {
        guard let now else { return tree }
        let own = Set(now.leaves)
        return tree.mapSplits { split in
            let shown = split.children.map { own.intersection($0.leaves) }
            let indices = shown.indices.filter { !shown[$0].isEmpty }
            guard indices.count > 1, let mine = now.splits.first(where: { $0.direction == split.direction && $0.children.map { Set($0.leaves) } == indices.map { shown[$0] } }),
                  change(of: mine) == .sizes else { return split }
            var shares = split.shares
            let room = indices.reduce(0) { $0 + shares[$1] }
            guard !Self.areSame(indices.map { shares[$0] / room }, mine.shares) else { return split }
            for (index, share) in zip(indices, mine.shares) { shares[index] = share * room }
            var split = split
            split.sizes = Tree.settled(shares)
            return split
        }
    }

    /// The Panes that were swapped here, unless they are already in that order.
    private func swapped(_ tree: Tree) -> Tree {
        guard !swaps.isEmpty, let before, let now else { return tree }
        let to = (now.plain(Set(before.leaves)) ?? now).leaves
        var order = tree.leaves
        var done: Set<Int> = []
        for start in to where swaps[start] != nil && !done.contains(start) {
            var ring: Set<Int> = []
            var pane = start
            while ring.insert(pane).inserted { pane = swaps[pane] ?? start }
            done.formUnion(ring)
            let places = order.indices.filter { ring.contains(order[$0]) }
            for (place, pane) in zip(places, to.filter(ring.contains)) { order[place] = pane }
        }
        var index = -1
        return tree.compactMap { _ in
            index += 1
            return order[index]
        } ?? tree
    }

    /// `tree` with the Panes `missing` of `source`, each beside the neighbor that
    /// it has there, and with the share that it has there.
    private func grafting(_ tree: Tree, from source: Tree, _ missing: Set<Int>) -> Tree {
        guard !missing.isEmpty else { return tree }
        guard !missing.isSuperset(of: source.leaves) else {
            return .joined(.init(direction: .horizontal, children: [tree, source])) ?? tree
        }
        let known = Set(source.leaves)
        var result = tree
        func visit(_ node: Tree) {
            guard case .split(let split) = node else { return }
            let members = zip(split.children, split.shares).map { (node: $0, leaves: $0.leaves, share: $1) }
            let isNew = members.map { missing.isSuperset(of: $0.leaves) }
            for (member, isNew) in zip(members, isNew) where !isNew { visit(member.node) }
            let old = members.indices.filter { !isNew[$0] }
            guard let first = old.first else { return }
            func insert(_ index: Int, beside anchor: Int, after: Bool) {
                let graft = Graft(node: members[index].node, share: members[index].share, direction: split.direction, isAfter: after,
                                  anchor: members[anchor].leaves, siblings: old.map { (Set(members[$0].leaves), members[$0].share) }, known: known, missing: missing)
                result = graft.inserted(in: result)
            }
            for index in 0..<first { insert(index, beside: first, after: false) }
            for index in members.indices.reversed() where isNew[index] {
                if let anchor = old.last(where: { $0 < index }) { insert(index, beside: anchor, after: true) }
            }
        }
        visit(source)
        return result.mapSplits { split in
            // The new part can be a Split in the direction of the one around it.
            guard case .split(let joined)? = Tree.joined(split) else { return split }
            return joined
        }
    }

    private struct Graft {
        var node: Tree
        var share: Double
        var direction: SplitDirection
        var isAfter: Bool
        var anchor: [Int]
        var siblings: [(leaves: Set<Int>, share: Double)]
        /// All Panes of where `node` comes from.
        var known: Set<Int>
        var missing: Set<Int>

        func inserted(in tree: Tree) -> Tree {
            let all = Set(anchor)
            // The whole of what it was beside, also with something that only the
            // other side has in it; else its nearest Pane.
            let whole = Set(tree.smallest(holding: all).leaves)
            let target = whole.intersection(known).isSubset(of: all) ? whole : Set([isAfter ? anchor[anchor.count - 1] : anchor[0]])
            return insert(in: tree, beside: target)
        }

        private func insert(in tree: Tree, beside target: Set<Int>) -> Tree {
            guard case .split(var split) = tree else { return wrapped(tree) }
            if Set(tree.leaves) == target {
                return split.direction == direction ? .split(adding(to: split, at: isAfter ? split.children.count : 0)) : wrapped(tree)
            }
            guard let index = split.children.firstIndex(where: { target.isSubset(of: $0.leaves) }) else { return wrapped(tree) }
            let child = split.children[index]
            if split.direction == direction, Set(child.leaves) == target { return .split(adding(to: split, at: isAfter ? index + 1 : index)) }
            split.children[index] = insert(in: child, beside: target)
            return .split(split)
        }

        private func wrapped(_ tree: Tree) -> Tree {
            .split(adding(to: .init(direction: direction, children: [tree]), at: isAfter ? 1 : 0))
        }

        private func adding(to split: Tree.Split, at index: Int) -> Tree.Split {
            var (split, shares) = (split, split.shares)
            let there = Set(split.children.flatMap(\.leaves))
            let room = zip(split.children, shares).filter { !missing.isSuperset(of: $0.0.leaves) }.reduce(0) { $0 + $1.1 }
            let beside = siblings.filter { !$0.leaves.isDisjoint(with: there) }.reduce(0) { $0 + $1.share }
            shares.insert(room > 0 && beside > 0 ? share / beside * room : share, at: index)
            split.children.insert(node, at: index)
            split.sizes = Tree.settled(shares)
            return split
        }
    }
}

// MARK: - Helpers

private nonisolated extension ArrangementTree<Int> {
    /// With only these Panes, and as Batty shows it: a Split in the direction of
    /// the one around it is part of that.
    func plain(_ panes: Set<Int>) -> Self? {
        func bare(_ tree: Self) -> Self? {
            guard case .split(let split) = tree else { return tree }
            return .joined(.init(direction: split.direction, children: split.children.compactMap(bare), sizes: split.sizes))
        }
        return bare(self)?.compactMap { panes.contains($0) ? $0 : nil }
    }

    /// The same Panes in the same Splits, whatever their sizes.
    func isLike(_ other: Self?) -> Bool { leaves == other?.leaves && shape == other?.shape }

    /// The Split that divides `panes` as `split` does.
    func counterpart(of split: Split, among panes: Set<Int>) -> Split? {
        let parts = split.parts(among: panes)
        return parts.count < 2 ? nil : splits.first { $0.direction == split.direction && $0.parts(among: panes) == parts }
    }

    func smallest(holding panes: Set<Int>) -> Self {
        guard case .split(let split) = self, let child = split.children.first(where: { panes.isSubset(of: $0.leaves) }) else { return self }
        return child.smallest(holding: panes)
    }
}

private nonisolated extension ArrangementTree<Int>.Split {
    var leaves: [Int] { children.flatMap(\.leaves) }

    func parts(among panes: Set<Int>) -> [Set<Int>] { children.map { panes.intersection($0.leaves) }.filter { !$0.isEmpty } }
}

private nonisolated extension ShownArrangement.Pane {
    var slots: [String] { if case .terminals(let slots) = content { slots } else { [] } }
    var view: ShownArrangement.View? { if case .view(let view) = content { view } else { nil } }
}

private nonisolated extension RunArrangement.Terminals {
    var withoutStrayActive: Self {
        guard let active, !slots.contains(active) else { return self }
        var terminals = self
        terminals.active = nil
        return terminals
    }
}

private nonisolated extension RunArrangement.Node {
    var panes: [Self] { if case .split(let split) = self { split.children.flatMap(\.panes) } else { [self] } }

    var ownSlots: [String] { if case .terminals(let terminals) = self { terminals.slots } else { [] } }

    var shownView: ShownArrangement.View? { if case .view(let view) = self { ShownArrangement.View(view) } else { nil } }

    /// The texts in nodes that this version doesn't know. Some can be places.
    var unknownTexts: Set<String> {
        switch self {
        case .split(let split): split.children.reduce(into: []) { $0.formUnion($1.unknownTexts) }
        case .unknown(let object): ProjectJSONValue.object(object).texts
        case .terminals, .view: []
        }
    }

    mutating func appendSlot(_ slot: String) {
        guard case .terminals(var terminals) = self else { return }
        terminals.slots.append(slot)
        self = .terminals(terminals)
    }

    mutating func removeSlot(_ slot: String) {
        guard case .terminals(var terminals) = self else { return }
        terminals.slots.removeAll { $0 == slot }
        self = .terminals(terminals.withoutStrayActive)
    }
}

private nonisolated extension ProjectJSONValue {
    /// Every text in it, members' names too.
    var texts: Set<String> {
        switch self {
        case .string(let text): [text]
        case .array(let values): values.reduce(into: []) { $0.formUnion($1.texts) }
        case .object(let object): object.reduce(into: Set(object.keys)) { $0.formUnion($1.value.texts) }
        case .null, .bool, .int, .double: []
        }
    }
}
