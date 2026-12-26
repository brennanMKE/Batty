// RunSavedLook.swift

import Foundation

/// Which saved Tab and Pane give a running Project's Tabs and Panes their
/// backgrounds, on any Mac that has the Project saved. For the look only:
/// nothing here finds a terminal, and a doubt costs the background.
struct RunSavedLook {
    /// A shown Tab, as the server describes it.
    struct Tab {
        var slot: String
        /// The Pane that shows it.
        var pane: Int
        /// Nil for none, and from a server that doesn't tell this Mac.
        var command: String?
        /// In the Project's folder, "" for that itself. Nil when the server doesn't say.
        var folder: String?
        var name: String?
    }

    /// By slot, its place in the saved layout.
    private(set) var tabs: [String: RunArrangement.Place] = [:]
    /// By shown Pane, the saved one.
    private(set) var panes: [Int: Int] = [:]
    private let saved: ProjectLayout
    private let shown: [Tab]

    /// `origins` are the places when the Project started. `saved` can have
    /// changed since: a Tab has the look of the one that is there now if that
    /// still has its command, folder and name, otherwise of the only one with
    /// the same three. One that no saved Tab is named as was renamed here or
    /// there, so then its place counts, with the same command and folder.
    init(_ shown: [Tab], origins: [String: RunArrangement.Place], saved: ProjectLayout) {
        self.saved = saved
        self.shown = shown
        let candidates = saved.panes.enumerated().flatMap { index, pane in
            pane.kind == .terminal ? pane.tabs.enumerated().map { (place: RunArrangement.Place(pane: index, tab: $0), tab: $1) } : []
        }
        func there(_ origin: RunArrangement.Place) -> ProjectTab? { candidates.first { $0.place == origin }?.tab }
        let started = shown.compactMap { tab in origins[tab.slot].map { (tab: tab, origin: $0) } }
        for (tab, origin) in started {
            if let there = there(origin), Self.isAsStarted(there, tab), Self.hasSameName(there, tab) { tabs[tab.slot] = origin }
        }
        var taken = Set(tabs.values)
        var found: [RunArrangement.Place: [String]] = [:]
        var renamed: [(slot: String, origin: RunArrangement.Place)] = []
        for (tab, origin) in started where tabs[tab.slot] == nil {
            let same = tab.folder == nil ? [] : candidates.filter { Self.isAsStarted($0.tab, tab) && Self.hasSameName($0.tab, tab) }
            if same.count == 1, !taken.contains(same[0].place) { found[same[0].place, default: []].append(tab.slot) }
            if same.isEmpty, let there = there(origin), Self.isAsStarted(there, tab) { renamed.append((tab.slot, origin)) }
        }
        for (place, slots) in found where slots.count == 1 { tabs[slots[0]] = place }
        taken.formUnion(found.keys)
        for (slot, origin) in renamed where !taken.contains(origin) { tabs[slot] = origin }

        for (pane, own) in Dictionary(grouping: shown, by: \.pane) {
            let sources = Set(own.compactMap { origins[$0.slot]?.pane })
            let places = Set(own.compactMap { tabs[$0.slot]?.pane })
            if sources.count == 1, places.count == 1 { panes[pane] = places.first }
        }
    }

    /// The saved Tab that gives the one at `slot` its background.
    func source(of slot: String) -> ProjectTab? { tabs[slot].map { saved.panes[$0.pane].tabs[$0.tab] } }

    /// `layout`, which shows the Tabs in their order, with the saved backgrounds.
    func dressing(_ layout: ProjectLayout) -> ProjectLayout {
        let sources = saved.panes
        var order = Dictionary(grouping: shown, by: \.pane)
        var result = layout
        result.root = layout.root.mappingPanes { index, pane in
            guard pane.kind == .terminal else { return pane }
            var pane = pane
            if let source = panes[index] { (pane.background, pane.image) = (sources[source].background, sources[source].image) }
            for (tab, known) in zip(pane.tabs.indices, order.removeValue(forKey: index) ?? []) {
                guard let source = source(of: known.slot) else { continue }
                (pane.tabs[tab].background, pane.tabs[tab].image) = (source.background, source.image)
            }
            return pane
        }
        return result
    }

    /// `folder` as a Tab's in `project`, both as the server names them. Nil when it isn't in there.
    static func relativeFolder(_ folder: String, in project: String) -> String? {
        if folder == project { return "" }
        let start = project.hasSuffix("/") ? project : project + "/"
        return folder.hasPrefix(start) ? String(folder.dropFirst(start.count)) : nil
    }

    /// The same command and folder. Where the server names one of them not at
    /// all, the name has to be the same as well.
    private static func isAsStarted(_ saved: ProjectTab, _ tab: Tab) -> Bool {
        let (own, command) = (commandText(saved.startupCommand), commandText(tab.command))
        if let folder = tab.folder, folder != ProjectRunDefinition.folder(saved.workingDirectory) ?? "" { return false }
        if own == command, tab.folder != nil { return true }
        return (own == command || command == nil) && hasSameName(saved, tab)
    }

    private static func hasSameName(_ saved: ProjectTab, _ tab: Tab) -> Bool { RunText.title(saved.title) == RunText.title(tab.name) }

    private static func commandText(_ command: String?) -> String? {
        let text = StartupCommandDelivery.lines(from: command ?? "").joined(separator: "\n")
        return text.isEmpty ? nil : text
    }
}
