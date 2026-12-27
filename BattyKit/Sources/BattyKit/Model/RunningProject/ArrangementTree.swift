// ArrangementTree.swift

import Foundation

/// Splits with something at their ends, as an arrangement nests them: any
/// number of children, and no Split directly in one of the same direction.
nonisolated indirect enum ArrangementTree<Leaf> {
    case leaf(Leaf)
    case split(Split)

    struct Split {
        var direction: SplitDirection
        var children: [ArrangementTree]
        /// One for each child, or nil for equal ones.
        var sizes: [Double]?
        /// A newer Batty's members (`RunArrangement.Split`).
        var others: [String: ProjectJSONValue] = [:]

        /// Parts of 1.
        var shares: [Double] { sizes.flatMap { $0.count == children.count ? $0 : nil } ?? ArrangementTree.equalShares(children.count) }
    }
}

extension ArrangementTree: Sendable where Leaf: Sendable {}
extension ArrangementTree.Split: Sendable where Leaf: Sendable {}
extension ArrangementTree: Equatable where Leaf: Equatable {}
extension ArrangementTree.Split: Equatable where Leaf: Equatable {}
extension ArrangementTree: Codable where Leaf: Codable {}
extension ArrangementTree.Split: Codable where Leaf: Codable {}

nonisolated extension ArrangementTree {
    /// `split` without needless nesting: nil without children, the child itself
    /// for one. A Split with members that nobody here knows stays a Split.
    static func joined(_ split: Split) -> Self? {
        if split.children.isEmpty { return nil }
        if split.children.count == 1, split.others.isEmpty { return split.children[0] }
        let sizes = split.sizes.flatMap { $0.count == split.children.count ? $0 : nil }
        let shares = sizes.map(settled) ?? equalShares(split.children.count)
        var hasSizes = sizes != nil
        var children: [Self] = []
        var flat: [Double] = []
        for (child, share) in zip(split.children, shares) {
            if case .split(let inner) = child, inner.direction == split.direction, inner.others.isEmpty {
                children += inner.children
                flat += inner.shares.map { $0 * share }
                hasSizes = true
            } else {
                children.append(child)
                flat.append(share)
            }
        }
        return .split(Split(direction: split.direction, children: children, sizes: hasSizes ? settled(flat) : nil, others: split.others))
    }

    static func equalShares(_ count: Int) -> [Double] { Array(repeating: 1 / Double(count), count: count) }

    /// `sizes` as parts of 1, as `RunArrangement.Node.shares` makes them. Doing it
    /// again changes nothing, not even the last digit.
    static func settled(_ sizes: [Double]) -> [Double] {
        func parts(_ sizes: [Double]) -> [Double] {
            let total = sizes.reduce(0, +)
            return abs(total - 1) < 1e-9 ? sizes : sizes.map { $0 / total }
        }
        let shares = parts(sizes)
        return shares.contains { $0 < 0.0009 } ? parts(shares.map { max($0, 0.001) }) : shares
    }

    var leaves: [Leaf] {
        switch self {
        case .leaf(let leaf): [leaf]
        case .split(let split): split.children.flatMap(\.leaves)
        }
    }

    /// Every Split, outer ones first.
    var splits: [Split] {
        switch self {
        case .leaf: []
        case .split(let split): [split] + split.children.flatMap(\.splits)
        }
    }

    /// Without the leaves that `transform` gives nothing for. What remains of a
    /// Split shares the room in proportion.
    func compactMap<Other>(_ transform: (Leaf) -> Other?) -> ArrangementTree<Other>? {
        switch self {
        case .leaf(let leaf):
            return transform(leaf).map(ArrangementTree<Other>.leaf)
        case .split(let split):
            var children: [ArrangementTree<Other>] = []
            var sizes: [Double] = []
            for (child, share) in zip(split.children, split.shares) {
                guard let child = child.compactMap(transform) else { continue }
                children.append(child)
                sizes.append(share)
            }
            return .joined(.init(direction: split.direction, children: children, sizes: split.sizes == nil ? nil : sizes, others: split.others))
        }
    }

    /// Each Split changed by `transform`, inner ones first.
    func mapSplits(_ transform: (Split) -> Split) -> Self {
        guard case .split(var split) = self else { return self }
        split.children = split.children.map { $0.mapSplits(transform) }
        return .split(transform(split))
    }

    /// Directions and nesting alone.
    var shape: ArrangementTree<Int> {
        switch self {
        case .leaf: .leaf(0)
        case .split(let split): .split(.init(direction: split.direction, children: split.children.map(\.shape)))
        }
    }
}
