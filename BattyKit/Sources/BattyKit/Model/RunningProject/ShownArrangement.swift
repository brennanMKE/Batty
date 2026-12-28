// ShownArrangement.swift

import Foundation

/// What a Session shows of its running Project: the Panes with the run's Tabs
/// and the views of its server, nothing else that is in the Session. Two of
/// them, one before and one after, are what this Mac's user changed
/// (`RunArrangement.applying`).
///
/// It doesn't say which Tab is in front, which Pane has the focus and which are
/// hidden, so a change to those is no change here.
nonisolated struct ShownArrangement: Codable, Sendable, Equatable {
    typealias Tree = ArrangementTree<Pane>

    struct Pane: Codable, Sendable, Equatable {
        /// Batty's own id: a Pane that was swapped is still the same one.
        var id: UUID
        var content: Content
    }

    enum Content: Codable, Sendable, Equatable {
        case terminals(slots: [String])
        case view(View)
    }

    /// What a `RunArrangement.View` says that this version understands.
    struct View: Codable, Sendable, Hashable {
        var kind: String
        /// In the Project's folder; nil for that itself.
        var repositoryPath: String?
        var predicate: String?
        var level: String?
    }

    /// Nil when nothing of the Project is shown.
    var root: Tree?
    /// The names that somebody gave, by slot.
    var titles: [String: String] = [:]
}

extension ShownArrangement {
    /// `tree`'s Panes that belong to the run on the server with `pin`. `folder`
    /// is the Project's there, and `home` that server's home.
    ///
    /// Left out, and the Split around them closed: Tabs and views of this Mac or
    /// of another server, and a Tab whose terminal isn't there yet.
    @MainActor
    init(tree: SplitTree, pin: String, folder: String, home: String? = nil) {
        var taken: Set<String> = []
        var titles: [String: String] = [:]

        func content(_ pane: PaneRuntime) -> Content? {
            guard pane.kind == .terminal else {
                switch pane.kind {
                // None of them reads a server.
                case .lmStudioDashboard, .storage, .unavailable: break
                default: guard pane.source.server?.pin == pin else { return nil }
                }
                let repository = SessionProjectCapture.gitDirectory(of: pane).flatMap { SessionProjectCapture.remoteRelativePath(of: $0, in: folder, home: home) }
                return .view(View(RunArrangement.View(SessionProjectCapture.savedView(pane, repositoryPath: repository), isFocused: false)))
            }
            var slots: [String] = []
            for tab in pane.tabs where tab.remote?.server.pin == pin && (tab.remote?.terminalID ?? tab.remoteBridge?.snapshot.terminalID) != nil {
                guard let slot = tab.runSlot, taken.insert(slot).inserted else { continue }
                slots.append(slot)
                titles[slot] = RunText.title(tab.titleOverride)
            }
            return slots.isEmpty ? nil : .terminals(slots: slots)
        }

        func shown(_ node: SplitTreeNode) -> Tree? {
            switch node {
            case .leaf(let pane):
                return content(pane).map { .leaf(Pane(id: pane.id, content: $0)) }
            case .split(_, let direction, _, _, _):
                // The whole chain in one direction first: what is left out of it
                // gives its room to all the others, as it took it from them.
                var children: [Tree] = []
                var sizes: [Double] = []
                func collect(_ member: SplitTreeNode, share: Double) {
                    if case .split(_, direction, let ratio, let left, let right) = member {
                        collect(left, share: share * ratio.value)
                        collect(right, share: share * (1 - ratio.value))
                    } else if let child = shown(member) {
                        children.append(child)
                        sizes.append(share)
                    }
                }
                collect(node, share: 1)
                return .joined(.init(direction: direction, children: children, sizes: sizes))
            }
        }
        root = shown(tree.root)
        self.titles = titles
    }
}

nonisolated extension ShownArrangement.View {
    /// The members that each kind has here. What else a view holds, only a
    /// newer Batty knows.
    private static func members(of kind: String) -> [String] {
        switch PaneContentKind(rawValue: kind) {
        case .gitStatus: ["repositoryPath"]
        case .logs: ["predicate", "level"]
        default: []
        }
    }

    /// As an attach reads it (`RunAttachPlan`).
    init(_ view: RunArrangement.View) {
        kind = view.kind
        for member in Self.members(of: kind) {
            let text: String? = if case .string(let text)? = view.object[member] { text } else { nil }
            switch member {
            case "repositoryPath": repositoryPath = text.flatMap(ProjectRemote.relativeFolder)
            case "predicate": predicate = text.flatMap { $0.allSatisfy(\.isWhitespace) ? nil : $0 }
            default: level = text == "default" ? nil : text
            }
        }
    }

    /// `view` with these settings, and all else that it holds.
    func written(in view: RunArrangement.View) -> RunArrangement.View {
        var view = view
        for member in Self.members(of: kind) {
            let text = member == "repositoryPath" ? repositoryPath : member == "predicate" ? predicate : level
            view.object[member] = text.map(ProjectJSONValue.string)
        }
        return view
    }

    var arranged: RunArrangement.View { written(in: .init(kind: kind, object: ["kind": .string(kind)])) }
}
