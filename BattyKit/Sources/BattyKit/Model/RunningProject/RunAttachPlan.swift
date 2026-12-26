// RunAttachPlan.swift

import BelfryProtocol
import Foundation
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "RunAttachPlan")

/// The Panes and Tabs for a Project that runs on a server. What runs decides
/// the Tabs; the arrangement only says where they go. No saved Tab is ever
/// matched to a terminal, and nothing here starts one or runs a command.
struct RunAttachPlan: Sendable, Equatable {
    struct Tab: Sendable, Equatable {
        /// The place in `layout`.
        var pane: Int
        var tab: Int
        var slot: String
        /// Nil for a place that never got a terminal.
        var terminalID: String?
        /// Set for a terminal that has ended.
        var ended: Ended?

        struct Ended: Sendable, Equatable {
            var exitCode: Int32?
        }

        /// The terminal's id, or the place's without one.
        var key: String { terminalID ?? slot }
    }

    /// Slots without a Tab, for messages.
    struct NotShown: Sendable, Equatable {
        /// Running, but this Mac may not see them.
        var hiddenFromThisMac = 0
        /// Ended, and nothing of the Project runs or shows, or this Mac may
        /// not see them.
        var ended = 0
        var lost = 0
        var empty = 0
    }

    /// Nil when there is no terminal to show. It has no commands and no
    /// backgrounds, and its Tabs' folders aren't known here.
    var layout: ProjectLayout?
    /// In the order of `layout`.
    var tabs: [Tab] = []
    var notShown = NotShown()

    /// `terminals` is the server's list; it tells a name somebody gave from the
    /// title a program set. `savedLayout` is this Mac's saved Project, if it
    /// has one: its Panes count only when there is no arrangement at all. With
    /// one, it only gives back what a view that this version doesn't know holds.
    static func make(
        run: RunStatus, terminals: [TerminalInfo], arrangement: RunArrangement?, savedLayout: ProjectLayout?
    ) -> RunAttachPlan {
        make(slots: run.slots, terminals: terminals, arrangement: arrangement, savedLayout: savedLayout)
    }

    /// `notStarted` are the places that the server just couldn't start.
    static func make(
        slots: [RunSlot], terminals: [TerminalInfo], arrangement: RunArrangement?, savedLayout: ProjectLayout?, notStarted: Set<String> = []
    ) -> RunAttachPlan {
        var plan = RunAttachPlan()
        // An adoption leaves places without a terminal too, for the saved Tabs that an older Batty
        // hadn't started. Those are in no arrangement.
        var shown = plan.sort(slots, showingEmpty: notStarted.union(arrangement?.root.leaves.flatMap(\.slots) ?? []))
        // Such a place never has a Tab without a terminal beside it.
        if !shown.contains(where: { $0.terminal != nil }) {
            plan.notShown.empty += shown.count
            shown = []
        }
        let base = arrangement ?? savedLayout.map { RunArrangement(layout: $0) { _ in [] } } ?? RunArrangement(root: .terminals(.init(slots: [])))
        guard let root = place(shown, in: base.root) else {
            plan.notShown.ended += shown.count
            return plan
        }

        let bySlot = Dictionary(shown.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let infos = Dictionary(terminals.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var savedUnknown = Dictionary(grouping: savedLayout?.panes.compactMap(\.unrecognized) ?? [], by: \.kind)
        var paneIndex = 0
        var focused: Int?
        var fractions: [[Double]] = []
        var hasSizes = false

        func pane(_ terminals: RunArrangement.Terminals) -> ProjectPane {
            let entries = terminals.slots.compactMap { bySlot[$0] }
            for (index, entry) in entries.enumerated() {
                plan.tabs.append(Tab(pane: paneIndex, tab: index, slot: entry.slot, terminalID: entry.terminal,
                                     ended: entry.isRunning || entry.terminal == nil ? nil : Tab.Ended(exitCode: entry.exitCode)))
            }
            return ProjectPane(
                kind: .terminal,
                tabs: entries.map { ProjectTab(title: title(of: $0, info: infos[$0.id], arranged: base.titles[$0.slot])) },
                isHidden: terminals.isHidden,
                activeTab: terminals.active.flatMap(terminals.slots.firstIndex))
        }

        func pane(_ view: RunArrangement.View) -> ProjectPane {
            if let kind = PaneContentKind(rawValue: view.kind), kind != .unavailable {
                return ProjectPane(kind: kind, repositoryPath: view.string("repositoryPath").flatMap(ProjectRemote.relativeFolder),
                                   isHidden: view.isHidden, logPredicate: view.string("predicate"), logLevel: view.string("level"))
            }
            var stored = UnrecognizedProjectPane(kind: view.kind, object: view.object)
            if let saved = savedUnknown[view.kind], !saved.isEmpty { stored = savedUnknown[view.kind]?.removeFirst() ?? stored }
            var pane = ProjectPane(unrecognized: stored)
            pane.isHidden = view.isHidden
            return pane
        }

        func node(_ arranged: RunArrangement.Node) -> ProjectLayoutNode {
            switch arranged {
            case .split(let split):
                fractions.append(split.sizes ?? RunArrangement.Node.equalShares(split.children.count))
                if split.sizes != nil { hasSizes = true }
                return .split(direction: split.direction, children: split.children.map(node))
            case .terminals(let terminals):
                defer { paneIndex += 1 }
                if terminals.isFocused { focused = focused ?? paneIndex }
                return .pane(pane(terminals))
            case .view(let view):
                defer { paneIndex += 1 }
                if view.isFocused { focused = focused ?? paneIndex }
                return .pane(pane(view))
            case .unknown:
                preconditionFailure("place(_:in:) leaves no unknown node")
            }
        }

        let layoutRoot = node(root)
        plan.layout = ProjectLayout(root: layoutRoot, focusedSlot: focused, splitFractions: hasSizes ? fractions : nil)
        plan.notShown.ended += shown.count - plan.tabs.count
        return plan
    }

    /// The same Tabs, all in one Pane, which needs no Split.
    mutating func putInOnePane() {
        guard let panes = layout?.panes else { return }
        let saved = tabs.map { panes[$0.pane].tabs[$0.tab] }
        layout = ProjectLayout(root: .pane(.terminal(tabs: saved)))
        for index in tabs.indices { (tabs[index].pane, tabs[index].tab) = (0, index) }
    }

    // MARK: - Which terminals

    private struct Entry {
        /// The terminal's, or the place's without one.
        var id: String { terminal ?? slot }
        var terminal: String?
        var slot: String
        var isRunning: Bool
        var exitCode: Int32?
        var title: String?
    }

    /// The terminals that can have a Tab, in the run's order, each once, and the
    /// places in `showingEmpty` that have none. Counts the other slots.
    private mutating func sort(_ slots: [RunSlot], showingEmpty: Set<String>) -> [Entry] {
        var entries: [Entry] = []
        for slot in slots {
            let isRunning: Bool
            switch slot.state {
            // The rest of the Project runs, so the user can start it again.
            case .lost where slot.visible && slot.terminal != nil: isRunning = false
            case .lost: notShown.lost += 1; continue
            case .empty where slot.visible && slot.terminal == nil && showingEmpty.contains(slot.slot):
                entries.append(Entry(slot: slot.slot, isRunning: false, title: slot.title))
                continue
            case .empty: notShown.empty += 1; continue
            case .exited: isRunning = false
            // A newer server's state says something about a terminal that is
            // there; hiding it would lose it.
            case .running, .unknown: isRunning = true
            }
            guard slot.visible, let terminal = slot.terminal else {
                if isRunning { notShown.hiddenFromThisMac += 1 } else { notShown.ended += 1 }
                continue
            }
            let entry = Entry(terminal: terminal, slot: slot.slot, isRunning: isRunning, exitCode: slot.exitCode, title: slot.title)
            if let first = entries.firstIndex(where: { $0.id == terminal }) {
                logger.error("run: two slots name terminal \(terminal, privacy: .public); showing one")
                if isRunning, !entries[first].isRunning { entries[first] = entry }
                continue
            }
            entries.append(entry)
        }
        return entries
    }

    /// With the server's own answer about the terminal, only a name that
    /// somebody gave: `RunSlot.title` is the program's title when there is
    /// none, and would freeze it in the Tab. The arrangement's copy is for a
    /// terminal the server no longer lists; for one it lists, no name means
    /// that nobody gave one or that somebody cleared it.
    private static func title(of entry: Entry, info: TerminalInfo?, arranged: String?) -> String? {
        if let info { return RunText.title(info.description) }
        return RunText.title(entry.title) ?? RunText.title(arranged)
    }

    // MARK: - Where they go

    /// `root` with each terminal's id in the place of its slot, without the
    /// Panes that have nothing to show here. Every running terminal is in it
    /// exactly once. Nil when there is no terminal.
    private static func place(_ entries: [Entry], in root: RunArrangement.Node) -> RunArrangement.Node? {
        var waiting = entries
        func take(_ slot: String) -> String? {
            waiting.firstIndex { $0.slot == slot }.map { waiting.remove(at: $0).id }
        }
        func byTerminal(_ node: RunArrangement.Node) -> RunArrangement.Node? {
            switch node {
            case .terminals(var terminals):
                let active = terminals.active
                terminals.active = nil
                terminals.slots = terminals.slots.compactMap { slot in
                    guard let id = take(slot) else { return nil }
                    if slot == active { terminals.active = id }
                    return id
                }
                return .terminals(terminals)
            case .view:
                return node
            case .split(let split):
                return kept(split, byTerminal)
            case .unknown:
                return nil
            }
        }
        var placed = byTerminal(root)

        // The arrangement is as old as the start: it lacks what was added or
        // adopted since. An ended one is still in the run until somebody closes
        // its Tab, so it is shown too, but never alone.
        let showsSomething = waiting.contains(where: \.isRunning) || placed?.leaves.contains { !$0.slots.isEmpty } == true
        let unplaced = showsSomething ? waiting.map(\.id) : []
        if !unplaced.isEmpty {
            let panes: [RunArrangement.Terminals] = placed?.leaves.compactMap { if case .terminals(let terminals) = $0 { terminals } else { nil } } ?? []
            // A Pane that shows something already, and never one the user can't see.
            let target = panes.firstIndex { !$0.isHidden && !$0.slots.isEmpty }
                ?? panes.firstIndex { !$0.isHidden } ?? panes.firstIndex { !$0.slots.isEmpty } ?? panes.indices.first
            if let target {
                var index = 0
                func add(_ node: RunArrangement.Node) -> RunArrangement.Node {
                    switch node {
                    case .terminals(var terminals):
                        defer { index += 1 }
                        guard index == target else { return node }
                        terminals.slots += unplaced
                        terminals.isHidden = false
                        return .terminals(terminals)
                    case .split(var split):
                        split.children = split.children.map(add)
                        return .split(split)
                    case .view, .unknown:
                        return node
                    }
                }
                placed = placed.map(add)
            } else {
                let pane = RunArrangement.Node.terminals(.init(slots: unplaced))
                placed = placed.flatMap { .joined(.horizontal, [pane, $0], sizes: [0.5, 0.5]) } ?? pane
            }
        }

        func withoutEmptyPanes(_ node: RunArrangement.Node) -> RunArrangement.Node? {
            switch node {
            case .terminals(let terminals): terminals.slots.isEmpty ? nil : node
            case .split(let split): kept(split, withoutEmptyPanes)
            case .view, .unknown: node
            }
        }
        placed = placed.flatMap(withoutEmptyPanes)
        return placed.flatMap { $0.leaves.contains { !$0.slots.isEmpty } ? $0 : nil }
    }

    /// `split` with what `transform` keeps of its children. The rest takes
    /// the room of what is gone, in proportion.
    private static func kept(_ split: RunArrangement.Split, _ transform: (RunArrangement.Node) -> RunArrangement.Node?) -> RunArrangement.Node? {
        let old = split.sizes.flatMap { $0.count == split.children.count ? $0 : nil }
        var children: [RunArrangement.Node] = []
        var sizes: [Double] = []
        for (index, child) in split.children.enumerated() {
            guard let child = transform(child) else { continue }
            children.append(child)
            if let old { sizes.append(old[index]) }
        }
        return .joined(split.direction, children, sizes: old == nil ? nil : sizes)
    }
}
