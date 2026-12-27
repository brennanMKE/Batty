// RunArrangement.swift

import BattyXPCCore
import BelfryProtocol
import Foundation

/// Where a running Project's terminals and views are: the text that Batty
/// keeps in the run's `arrangement` for every Mac that attaches to it.
///
/// ```json
/// {"v": 1,
///  "root": {"split": "horizontal", "sizes": [0.6, 0.4], "children": [
///    {"pane": ["<slot>", "<slot>"], "active": "<slot>"},
///    {"view": {"kind": "git-status", "repositoryPath": "web"}, "hidden": true}]},
///  "titles": {"<slot>": "Tests"},
///  "saved": {"<slot>": "0.1"}}
/// ```
///
/// Terminals go by their slot. A view has the members and kinds of a
/// `ProjectPane`. It holds no folder of a Mac, no image, no command and no
/// terminal's id. `active`, `hidden` and `focused` are how the saved Project
/// starts; a change to one of them alone is no reason to write.
///
/// `saved` is the Pane and Tab in the saved Project that a slot was started
/// from. Only the start writes it, and nothing changes it afterwards.
nonisolated struct RunArrangement: Sendable, Equatable {
    static let version = 1
    static let maxPanes = 64

    var root: Node
    /// By slot. Only for a terminal that the server no longer lists.
    var titles: [String: String] = [:]
    /// Nil in an arrangement from before this member. Read it with `origins`.
    var saved: [String: Place]?
    /// Members that this version doesn't know, written back as they were.
    var others: [String: ProjectJSONValue] = [:]

    /// A Tab's place in a `ProjectLayout`. A `batty.slot` label has the same text.
    struct Place: Sendable, Hashable {
        var pane: Int
        var tab: Int

        var text: String { "\(pane).\(tab)" }
    }

    indirect enum Node: Sendable, Equatable {
        case terminals(Terminals)
        case view(View)
        case split(Split)
        /// Something a newer Batty wrote, kept whole.
        case unknown([String: ProjectJSONValue])
    }

    struct Terminals: Sendable, Equatable {
        var slots: [String]
        var active: String?
        var isHidden = false
        var isFocused = false
        var others: [String: ProjectJSONValue] = [:]
    }

    struct View: Sendable, Equatable {
        /// A `PaneContentKind` raw value, or a newer Batty's.
        var kind: String
        /// The whole view, `kind` included.
        var object: [String: ProjectJSONValue]
        var isHidden = false
        var isFocused = false
        var others: [String: ProjectJSONValue] = [:]
    }

    struct Split: Sendable, Equatable {
        var direction: SplitDirection
        var children: [Node]
        /// One for each child, or nil for equal ones.
        var sizes: [Double]?
        var others: [String: ProjectJSONValue] = [:]
    }
}

// MARK: - From a saved layout

extension RunArrangement {
    /// The first arrangement of a Project that `definition` starts. `layout`
    /// is the saved one that `definition` was made from.
    @MainActor
    static func initial(for definition: ProjectRunDefinition, layout: ProjectLayout) -> RunArrangement {
        let byPane = Dictionary(grouping: definition.origins, by: \.pane)
        var arrangement = RunArrangement(layout: layout) { byPane[$0, default: []].map(\.slot) }
        for tab in definition.project.tabs { arrangement.titles[tab.id] = tab.title }
        arrangement.saved = Dictionary(definition.origins.map { ($0.slot, Place(pane: $0.pane, tab: $0.tab)) }, uniquingKeysWith: { first, _ in first })
        return arrangement
    }

    /// `layout`'s Splits, Panes and views, with `slots` of each Terminal Pane.
    @MainActor
    init(layout: ProjectLayout, slots: (_ pane: Int) -> [String]) {
        let fractions = layout.validFractions()
        var paneIndex = 0
        var splitIndex = 0
        func node(_ saved: ProjectLayoutNode) -> Node {
            switch saved {
            case .pane(let pane):
                defer { paneIndex += 1 }
                let isFocused = paneIndex > 0 && paneIndex == layout.focusedSlot
                guard pane.kind == .terminal else {
                    return .view(View(pane, isFocused: isFocused))
                }
                let slots = slots(paneIndex)
                let active = pane.activeTab.flatMap { slots.indices.contains($0) ? slots[$0] : nil }
                return .terminals(Terminals(slots: slots, active: active, isHidden: pane.isHidden, isFocused: isFocused))
            case .split(let direction, let children):
                let sizes = fractions?[splitIndex]
                splitIndex += 1
                return Node.joined(direction, children.map(node), sizes: sizes) ?? .terminals(Terminals(slots: []))
            }
        }
        root = node(layout.root)
    }
}

nonisolated extension RunArrangement {
    /// Where each slot is, as the places of a `ProjectLayout`.
    var places: [String: Place] {
        var places: [String: Place] = [:]
        var pane = 0
        func add(_ node: Node) {
            switch node {
            case .split(let split): split.children.forEach(add)
            case .terminals(let terminals):
                for (tab, slot) in terminals.slots.enumerated() where places[slot] == nil { places[slot] = Place(pane: pane, tab: tab) }
                pane += 1
            case .view, .unknown: pane += 1
            }
        }
        add(root)
        return places
    }

    /// Which saved Tab each slot was started from: for its look, its label and
    /// to tell an added Tab, never to find a terminal. Empty when nobody knows.
    ///
    /// Without `saved` nothing but the start wrote the arrangement, so there
    /// the places say it.
    var origins: [String: Place] { saved ?? places }
}

extension RunArrangement.View {
    @MainActor
    init(_ pane: ProjectPane, isFocused: Bool) {
        // What an unknown kind holds is unknown too, and could be a folder of
        // this Mac, so only its kind is written. Attaching looks it up again.
        kind = pane.unrecognized?.kind ?? pane.kind.rawValue
        object = ["kind": .string(kind)]
        if pane.kind == .gitStatus, let folder = pane.repositoryPath.flatMap(ProjectRemote.relativeFolder) { object["repositoryPath"] = .string(folder) }
        if let predicate = pane.logPredicate { object["predicate"] = .string(predicate) }
        if let level = pane.logLevel { object["level"] = .string(level) }
        isHidden = pane.isHidden
        self.isFocused = isFocused
    }

    func string(_ key: String) -> String? {
        if case .string(let value)? = object[key] { value } else { nil }
    }
}

// MARK: - Splits

nonisolated extension RunArrangement.Node {
    /// `children` as one node: nil for none, the child itself for one. A
    /// Split inside a Split of the same direction becomes part of it, as in a
    /// `ProjectLayout`, unless it holds something unknown. Sizes are shares of
    /// `sizes`, so what remains of a Split keeps its proportions.
    static func joined(_ direction: SplitDirection, _ children: [Self], sizes: [Double]?, others: [String: ProjectJSONValue] = [:]) -> Self? {
        guard children.count > 1 else { return children.first }
        var sizes = sizes.flatMap { $0.count == children.count ? shares($0) : nil }
        if sizes == nil, children.contains(where: { $0.part(of: direction)?.sizes != nil }) {
            sizes = equalShares(children.count)
        }
        var flat: [Self] = []
        var flatSizes: [Double] = []
        for (index, child) in children.enumerated() {
            let share = sizes?[index] ?? 0
            if let inner = child.part(of: direction) {
                flat += inner.children
                flatSizes += (inner.sizes.flatMap(shares) ?? equalShares(inner.children.count)).map { $0 * share }
            } else {
                flat.append(child)
                flatSizes.append(share)
            }
        }
        return .split(RunArrangement.Split(direction: direction, children: flat, sizes: sizes == nil ? nil : shares(flatSizes), others: others))
    }

    private func part(of direction: SplitDirection) -> RunArrangement.Split? {
        guard case .split(let split) = self, split.direction == direction, split.others.isEmpty, split.children.count > 1,
              split.sizes == nil || split.sizes?.count == split.children.count else { return nil }
        return split
    }

    static func equalShares(_ count: Int) -> [Double] { Array(repeating: 1 / Double(count), count: count) }

    /// `sizes` as parts of 1. None is so small that another rounds to 1.
    static func shares(_ sizes: [Double]) -> [Double] {
        func parts(_ sizes: [Double]) -> [Double] {
            let total = sizes.reduce(0, +)
            return abs(total - 1) < 1e-9 ? sizes : sizes.map { $0 / total }
        }
        let shares = parts(sizes)
        return shares.contains { $0 < 0.001 } ? parts(shares.map { max($0, 0.001) }) : shares
    }

    var leaves: [Self] {
        if case .split(let split) = self { split.children.flatMap(\.leaves) } else { [self] }
    }
}

// MARK: - JSON

nonisolated extension RunArrangement {
    /// Nil for text that isn't an arrangement of this version. The text comes
    /// from a server, so nothing in it is taken on trust.
    init?(decoding text: String) {
        guard text.utf8.count <= ProjectRuns.maxArrangementBytes,
              DocumentsService.jsonProblem(text, depth: ProjectRuns.arrangementDepth) == nil,
              case .object(var object)? = try? JSONDecoder().decode(ProjectJSONValue.self, from: Data(text.utf8)),
              object.removeValue(forKey: "v") == .int(Self.version),
              let written = object.removeValue(forKey: "root"), let root = Node(written)
        else { return nil }
        let leaves = root.leaves
        let slots = leaves.flatMap(\.slots)
        guard leaves.count <= Self.maxPanes, Set(slots).count == slots.count, slots.allSatisfy(DocumentsService.isValidID) else { return nil }
        self.root = root
        if case .object(let written)? = object.removeValue(forKey: "titles") {
            for case (let slot, .string(let title)) in written { titles[slot] = RunText.title(title) }
        }
        saved = object.removeValue(forKey: "saved").map(Self.origins)
        others = object
    }

    /// Without the entries that make no sense. One place for two slots says
    /// nothing about either.
    private static func origins(_ written: ProjectJSONValue) -> [String: Place] {
        guard case .object(let written) = written else { return [:] }
        var origins: [String: Place] = [:]
        for case (let slot, .string(let text)) in written {
            guard DocumentsService.isValidID(slot), let (pane, tab) = ProjectSlotRequest.parseSlot(text) else { continue }
            let place = Place(pane: pane, tab: tab)
            guard place.text == text, pane < maxPanes, tab < BelfryProject.maxTabs else { continue }
            origins[slot] = place
        }
        let counts = Dictionary(origins.values.map { ($0, 1) }, uniquingKeysWith: +)
        return origins.filter { counts[$0.value] == 1 }
    }

    /// For the start. One that only fits without `saved` goes without: at the
    /// start the places say the same.
    func encodedForStart() -> String? {
        if let text = encoded() { return text }
        var smaller = self
        smaller.saved = nil
        return smaller.encoded()
    }

    /// Nil when a server or another Mac would refuse it: too large, nested
    /// too deeply, too many Panes, or a slot in two places.
    func encoded() -> String? {
        var object = others
        object["v"] = .int(Self.version)
        object["root"] = root.json
        object["titles"] = titles.isEmpty ? nil : .object(titles.mapValues(ProjectJSONValue.string))
        if let saved { object["saved"] = .object(saved.mapValues { .string($0.text) }) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(ProjectJSONValue.object(object)) else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        return RunArrangement(decoding: text) == nil ? nil : text
    }
}

nonisolated extension RunArrangement.Node {
    var slots: [String] {
        if case .terminals(let terminals) = self { terminals.slots } else { [] }
    }

    /// Nil for a value that isn't an object. An object that isn't one of the
    /// nodes known here is kept as it is.
    init?(_ value: ProjectJSONValue) {
        guard case .object(let object) = value else { return nil }
        self = Self.terminals(object) ?? Self.view(object) ?? Self.split(object) ?? .unknown(object)
    }

    private static func terminals(_ object: [String: ProjectJSONValue]) -> Self? {
        var others = object
        guard case .array(let written)? = others.removeValue(forKey: "pane"), others["view"] == nil, others["split"] == nil else { return nil }
        var slots: [String] = []
        for case .string(let slot) in written { slots.append(slot) }
        guard slots.count == written.count else { return nil }
        var terminals = RunArrangement.Terminals(slots: slots)
        if case .string(let active)? = others["active"] { (terminals.active, others["active"]) = (active, nil) }
        terminals.isHidden = take("hidden", from: &others)
        terminals.isFocused = take("focused", from: &others)
        terminals.others = others
        return .terminals(terminals)
    }

    private static func view(_ object: [String: ProjectJSONValue]) -> Self? {
        var others = object
        guard case .object(let written)? = others.removeValue(forKey: "view"), others["split"] == nil, others["pane"] == nil,
              // A Pane shows the name of a kind it doesn't know, so it has to be a plain one.
              case .string(let kind)? = written["kind"], DocumentsService.isValidID(kind), kind != PaneContentKind.terminal.rawValue else { return nil }
        var view = RunArrangement.View(kind: kind, object: written)
        view.isHidden = take("hidden", from: &others)
        view.isFocused = take("focused", from: &others)
        view.others = others
        return .view(view)
    }

    private static func split(_ object: [String: ProjectJSONValue]) -> Self? {
        var others = object
        guard case .string(let name)? = others.removeValue(forKey: "split"), let direction = SplitDirection(rawValue: name),
              case .array(let written)? = others.removeValue(forKey: "children"), others["view"] == nil, others["pane"] == nil else { return nil }
        let children = written.compactMap(Self.init)
        guard children.count == written.count else { return nil }
        var split = RunArrangement.Split(direction: direction, children: children)
        if case .array(let sizes)? = others.removeValue(forKey: "sizes") {
            let numbers = sizes.compactMap { size -> Double? in
                switch size {
                case .int(let value): Double(value)
                case .double(let value): value
                default: nil
                }
            }
            if numbers.count == children.count, numbers.allSatisfy({ $0 > 0 && $0 < 1e9 }) { split.sizes = numbers }
        }
        split.others = others
        return .split(split)
    }

    private static func take(_ key: String, from object: inout [String: ProjectJSONValue]) -> Bool {
        guard case .bool(let value)? = object[key] else { return false }
        object[key] = nil
        return value
    }

    var json: ProjectJSONValue {
        switch self {
        case .terminals(let terminals):
            var object = terminals.others
            object["pane"] = .array(terminals.slots.map(ProjectJSONValue.string))
            if let active = terminals.active { object["active"] = .string(active) }
            Self.mark(&object, isHidden: terminals.isHidden, isFocused: terminals.isFocused)
            return .object(object)
        case .view(let view):
            var object = view.others
            object["view"] = .object(view.object)
            Self.mark(&object, isHidden: view.isHidden, isFocused: view.isFocused)
            return .object(object)
        case .split(let split):
            var object = split.others
            object["split"] = .string(split.direction.rawValue)
            object["children"] = .array(split.children.map(\.json))
            if let sizes = split.sizes { object["sizes"] = .array(sizes.map(ProjectJSONValue.double)) }
            return .object(object)
        case .unknown(let object):
            return .object(object)
        }
    }

    private static func mark(_ object: inout [String: ProjectJSONValue], isHidden: Bool, isFocused: Bool) {
        if isHidden { object["hidden"] = .bool(true) }
        if isFocused { object["focused"] = .bool(true) }
    }
}
