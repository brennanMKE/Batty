// KeptArrangementChanges.swift

import Foundation

/// The changes of a running Project's Panes and Tabs that wait for its server, as the terminal
/// layout file keeps them: as text, so that a damaged one costs only itself, when it is used.
nonisolated enum KeptArrangementChanges {
    static let maxBytes = 1 << 20

    /// Nil when they are too large to be kept.
    static func text(_ changes: [RunArrangementChange]) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(changes), data.count <= maxBytes else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// Nil for what no Session can have shown, or no server would take: one such change would cost
    /// those that are sent with it.
    static func read(_ text: String) -> [RunArrangementChange]? {
        guard text.utf8.count <= maxBytes, let changes = try? JSONDecoder().decode([RunArrangementChange].self, from: Data(text.utf8)),
              changes.allSatisfy({ isUsable($0.from) && isUsable($0.to) }) else { return nil }
        return changes
    }

    private static func isUsable(_ shown: ShownArrangement) -> Bool {
        guard let root = shown.root else { return true }
        let hasSizes = root.splits.allSatisfy { split in
            split.children.count > 1 && split.sizes.map { $0.count == split.children.count && $0.allSatisfy { $0 > 0 && $0 < 1e9 } } != false
        }
        return hasSizes && RunArrangement(root: node(root), titles: shown.titles).encoded() != nil
    }

    private static func node(_ tree: ShownArrangement.Tree) -> RunArrangement.Node {
        switch tree {
        case .leaf(let pane):
            switch pane.content {
            case .terminals(let slots): .terminals(.init(slots: slots))
            case .view(let view): .view(view.arranged)
            }
        case .split(let split):
            .split(.init(direction: split.direction, children: split.children.map(node), sizes: split.sizes, others: split.others))
        }
    }
}
