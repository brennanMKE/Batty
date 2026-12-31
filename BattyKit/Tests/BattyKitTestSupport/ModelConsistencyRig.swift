// ModelConsistencyRig.swift

import Foundation
@testable import BattyKit

/// A seeded generator, so a failing run can be repeated.
nonisolated struct SplitMix: RandomNumberGenerator {
    var s: UInt64
    mutating func next() -> UInt64 {
        s &+= 0x9E3779B97F4A7C15
        var z = s
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

final class FakeContent: PaneContentLifecycle {
    private var m = PaneLifecycleStateMachine()
    var rejected: [String] = []
    var lifecyclePhase: PaneLifecyclePhase { m.phase }
    private func go(_ e: PaneLifecycleEvent) {
        if case .rejected = m.apply(e) { rejected.append("\(e) at \(m.phase)") }
    }
    func setUp(visible: Bool) { go(.setUp(visible: visible)) }
    func setVisible(_ visible: Bool) { go(visible ? .show : .hide) }
    func tearDown() { go(.tearDown) }
}

/// Does random operations on the Windows, Sessions, Panes, Tabs and bells of
/// a real `AppStateStore`, and checks the whole model, and a restore of it,
/// after each one.
@MainActor
final class Rig {
    let store: AppStateStore
    var rng: SplitMix
    var log: [String] = []
    var lastFocus: [WindowID: UUID] = [:]
    var contents: [(FakeContent, UUID)] = []
    var everTabs: Set<UUID> = []
    var problems: [String] = []
    /// The Tabs of the checked restores, by stored id. Making a Tab is most
    /// of a restore's cost, so each is made once and used by every restore.
    private var restoredTabs: [UUID: TabRuntime] = [:]
    private let testDefaults = TestDefaults()
    private let directory = TestTemporaryDirectory.directory("model-consistency")

    init(seed: UInt64) {
        rng = SplitMix(s: seed)
        testDefaults.defaults.set(true, forKey: SettingsPreference.autoPromoteSessionsKey)
        store = AppStateStore(
            nameCache: SessionNameCache(fileURL: nil, debounce: .zero),
            preferences: testDefaults.defaults,
            projectsFileURL: directory.appendingPathComponent("projects.json")
        )
        store.terminateHandler = {}
        wire(store.windows[0])
    }

    func done() {
        for window in store.windows { window.tearDownForWindowClose() }
        for tab in restoredTabs.values { TerminalHostStore.shared.releaseTerminalView(forTabID: tab.id) }
        testDefaults.tearDown()
        try? FileManager.default.removeItem(at: directory)
    }

    private func restoredTab(for stored: HostLayoutSnapshot.Tab) -> TabRuntime {
        if let tab = restoredTabs[stored.id] { return tab }
        let tab = TabRuntime(titleOverride: stored.titleOverride, hostBridgeFactory: .disabled)
        restoredTabs[stored.id] = tab
        return tab
    }

    func wire(_ w: WindowRuntime) {
        w.focusTerminal = { [weak self, weak w] tab in if let w { self?.lastFocus[w.id] = tab.id } }
        w.focusSelectedTerminal()
    }
    func pick<T>(_ a: [T]) -> T? { a.randomElement(using: &rng) }
    var allPanes: [PaneRuntime] { store.windows.flatMap(\.sessions).flatMap(\.tree.allPanes) }
    var allTabs: [TabRuntime] { allPanes.flatMap(\.tabs) }

    func step() {
        guard let w = pick(store.windows) else { return }
        guard let s = pick(w.sessions), let p = pick(s.tree.allPanes) else {
            log.append("empty window removed"); w.tearDownForWindowClose(); store.removeWindow(id: w.id)
            if store.windows.isEmpty { wire(store.openWindowRuntime(for: WindowID())) }
            return
        }
        let t = pick(p.tabs)!
        let dir: SplitDirection = Bool.random(using: &rng) ? .horizontal : .vertical
        func n(_ x: String) { log.append(x) }
        func sh(_ u: UUID) -> String { String(u.uuidString.prefix(4)) }
        switch Int.random(in: 0..<36, using: &rng) {
        case 0: n("addSession"); w.addSession()
        case 1: n("closeTab \(sh(t.id))"); store.closeTab(id: t.id)
        case 2: n("removeSession \(sh(s.id))"); w.requestRemoveSession(id: s.id, endsRemote: true)
        case 3: n("closePane \(sh(p.id)) \(p.kind)"); store.closePane(id: p.id, force: true)
        case 4: n("closeFocused"); w.requestCloseFocusedTab()
        case 5, 6: if let tr = w.selectedSession?.tree { n("split \(dir)"); tr.splitFocusedPane(direction: dir, inheritingFrom: tr.focusedPane) }
        case 7: if let tr = w.selectedSession?.tree { n("splitFull \(dir)"); tr.splitFullDimension(direction: dir, inheritingFrom: tr.focusedPane) }
        case 8, 9:
            n("createPane view \(dir)")
            let c = FakeContent()
            if let np = w.createPane(kind: .lmStudioDashboard, direction: dir, contentFactory: { _ in c }) { contents.append((c, np.id)) }
        case 10, 11, 12: n("hide \(sh(p.id))"); store.hidePane(id: p.id)
        case 13, 14: n("show \(sh(p.id))"); store.showPane(id: p.id)
        case 15: if let q = pick(s.tree.allPanes) { n("swap"); s.tree.swapPanes(id: p.id, with: q.id) }
        case 16: n("sidebarPane \(sh(p.id))"); w.activatePaneFromSidebar(sessionID: s.id, paneID: p.id)
        case 17: if !p.isHidden, w.selectedSessionID == s.id { n("focusPane \(sh(p.id))"); store.focusPane(id: p.id) }
        case 18, 19: if p.kind == .terminal, !p.isHidden { n("addTab in \(sh(p.id))"); store.addTab(toPaneID: p.id) }
        case 20: n("xpc newTab bg \(sh(p.id))"); _ = store.newTabForXPC(paneID: p.id, sourceTabID: nil, command: nil, workingDirectory: nil, background: Bool.random(using: &rng))
        case 21: n("selectSession"); w.selectSession(at: Int.random(in: 0..<9, using: &rng))
        case 22: n("sidebarSel"); w.selectSessionFromSidebar(id: s.id)
        case 23: n("move"); w.moveSessions(fromOffsets: IndexSet(integer: Int.random(in: 0..<w.sessions.count, using: &rng)), toOffset: Int.random(in: 0...w.sessions.count, using: &rng))
        case 24: n("dup"); w.duplicateSession(id: s.id)
        case 25: n("worked"); w.noteSessionWorked(id: s.id)
        case 26: if p.kind == .terminal { n("jumpTab \(sh(t.id))"); w.jumpToTab(sessionID: s.id, tabID: t.id) }
        case 27: n("focusTabXPC"); store.focusTabForXPC(id: t.id)
        case 28: n("closeOther"); if p.kind == .terminal { store.requestCloseOtherTabs(paneID: p.id, keepingTabID: t.id) }
        case 29:
            if store.windows.count < 3 { n("newWindow"); wire(store.openWindowRuntime(for: WindowID())) }
            else { n("closeWindow"); w.tearDownForWindowClose(); store.removeWindow(id: w.id) }
        case 30: n("windowVisible"); w.setWindowVisible(!w.isWindowVisible)
        case 31, 32: if p.kind == .terminal { n("bell \(sh(t.id))"); store.recordBell(forTabID: t.id, count: Int.random(in: 1...3, using: &rng), at: Date()) }
        case 33: if let e = pick(store.bellFeed.entries) { n("jumpBell"); store.jumpToBellEntry(e) }
        case 34: Bool.random(using: &rng) ? store.markAllBellsSeen() : store.clearReadBells(); n("bells seen/clear")
        case 35:
            n("cli split \(sh(p.id)) \(dir)")
            if Bool.random(using: &rng) { _ = store.splitPane(id: p.id, direction: dir, openedByAgent: true) } else {
                let c = FakeContent()
                if let id = store.splitPane(id: p.id, direction: dir, kind: .lmStudioDashboard, contentFactory: { _ in c }, keepsFocus: true) { contents.append((c, id)) }
            }
        default: break
        }
    }

    func check() {
        func bad(_ m: String) { problems.append(m) }
        everTabs.formUnion(allTabs.map(\.id))
        let live = Set(allTabs.map(\.id))
        if live.count != allTabs.count { bad("tab in two panes") }
        if Set(allPanes.map(\.id)).count != allPanes.count { bad("pane twice") }
        let hs = TerminalHostStore.shared
        for id in everTabs.subtracting(live) {
            if hs.isTabShown(id) { bad("closed tab shown") }
            if !hs.isReleased(tabID: id) { bad("closed tab not released") }
        }
        for w in store.windows {
            if w.sessions.isEmpty { if w.selectedSessionID != nil { bad("empty window has selection") }; continue }
            guard let sel = w.selectedSession else { bad("no selection with sessions"); continue }
            if w.sessions.filter(\.isSelected).map(\.id) != [sel.id] { bad("isSelected flags") }
            for s in w.sessions {
                let tr = s.tree
                if tr.allPanes.isEmpty { bad("empty session") }
                guard let f = tr.allPanes.first(where: { $0.id == tr.focusedPaneID }) else { bad("focused pane gone"); continue }
                if f.isHidden { bad("focused pane hidden") }
                if tr.visiblePanes.isEmpty { bad("no visible pane") }
                if tr.isInSelectedSession != (s === sel) { bad("isInSelectedSession") }
                if s.unseenBellCount != tr.allPanes.reduce(0, { $0 + $1.unseenBellCount }) { bad("session unseen \(s.unseenBellCount) != sum panes") }
                for p in tr.allPanes {
                    if p.tabs.isEmpty { bad("empty pane") }
                    if !p.tabs.contains(where: { $0.id == p.activeTabID }) { bad("active tab gone") }
                    if p.unseenBellCount != p.tabs.reduce(0, { $0 + $1.unseenBellCount }) { bad("pane unseen != sum tabs") }
                    for t in p.tabs {
                        let want = p.kind == .terminal && s === sel && !p.isHidden && t.id == p.activeTabID
                        if hs.isTabShown(t.id) != want { bad("shown=\(!want) want=\(want) kind=\(p.kind)") }
                        let rows = store.bellFeed.entries.filter { $0.tabID == t.id && !$0.seen }.reduce(0) { $0 + max(1, $1.repeatCount) }
                        if rows != t.unseenBellCount { bad("tab unseen \(t.unseenBellCount) rows \(rows)") }
                    }
                    if let c = p.content as? FakeContent {
                        let want = s === sel && !p.isHidden && w.isWindowVisible
                        if (c.lifecyclePhase == .active) != want { bad("view phase \(c.lifecyclePhase) want active=\(want)") }
                    }
                }
                // Every split with a divider has room on both sides. An even
                // share of a row of Panes can be under the 5 % limit of a drag.
                let smallest = min(1 / Double(tr.allPanes.count), 0.05) - 1e-9
                func checkRatios(_ n: SplitTreeNode) {
                    guard case .split(_, _, let r, let left, let right) = n else { return }
                    if !left.isEntirelyHidden, !right.isEntirelyHidden, min(r.value, 1 - r.value) < smallest {
                        bad("a visible side has no usable size")
                    }
                    checkRatios(left)
                    checkRatios(right)
                }
                checkRatios(tr.root)
            }
            if let want = sel.tree.focusedPane.activeTab?.id, lastFocus[w.id] != want { bad("focus request stale") }
        }
        for e in store.bellFeed.entries where !live.contains(e.tabID) { bad("bell row for closed tab") }
        let livePanes = Set(allPanes.map(\.id))
        for (c, id) in contents {
            if !livePanes.contains(id), c.lifecyclePhase != .tornDown { bad("view content leaked") }
            if !c.rejected.isEmpty { bad("rejected \(c.rejected)") }
        }
        // Relaunch.
        let snap = HostLayoutSnapshot.capture(windows: store.windows, frame: { _ in nil })
        let back = HostLayoutRestorer.makeWindows(snap, bellFeed: BellFeedStore(), firedReminders: FiredReminderStore(), nameCache: SessionNameCache(fileURL: nil, debounce: .zero), makeViewContent: { _, _ in FakeContent() }) { stored, _ in
            self.restoredTab(for: stored)
        }
        for w in back {
            if w.selectedSession == nil { bad("restore: no selection") }
            for s in w.sessions {
                if s.tree.visiblePanes.isEmpty { bad("restore: no visible pane") }
                if s.tree.focusedPane.isHidden { bad("restore: focused pane hidden") }
                // An active view may run programs, so only one on screen is.
                for p in s.tree.allPanes {
                    guard let c = p.content as? FakeContent else { continue }
                    let want = s === w.selectedSession && !p.isHidden
                    if (c.lifecyclePhase == .active) != want || !c.rejected.isEmpty { bad("restore: view phase \(c.lifecyclePhase) want active=\(want)") }
                }
            }
        }
        let keep = store.windows.compactMap { w in let k = w.sessions.filter(HostLayoutSnapshot.keepsSession); return k.isEmpty ? nil : k.map(\.id) }
        if back.map({ $0.sessions.map(\.id) }) != keep { bad("restore: sessions differ") }
    }
}
