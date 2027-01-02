// SessionSidebarOutline.swift

import AppKit
import SwiftUI

/// The Sidebar's colors, from the window's Theme and see-through state.
struct SidebarRowStyle: Equatable {
    var accent: Color?
    var sidebarFill: Color?
    var selectionTint: Color?
    /// The Theme's divider; nil is the system's separator color.
    var divider: Color?
}

/// The Sidebar's sheet triggers, owned by `SessionSidebarView`'s `@State`.
struct SidebarRowActions {
    var onRename: (SessionRuntime) -> Void = { _ in }
    var onTheme: (UUID) -> Void = { _ in }
    var onSetColor: (UUID) -> Void = { _ in }
    var onSetSymbol: (UUID) -> Void = { _ in }
    var onBackground: (UUID) -> Void = { _ in }
    var onPaneBackground: (UUID) -> Void = { _ in }
}

/// The Sidebar's Session and Pane rows: an `NSOutlineView` with one
/// `NSHostingView` cell per row. A SwiftUI `List` or `Table` posts
/// update-constraints requests for every cell whenever its selection, any
/// row or an injected environment value changes, so a Session switch cost
/// grew with the number of Sessions (#0619). Here each cell is its own
/// SwiftUI root, so a switch re-renders only the two cells whose
/// `SessionRuntime.isSelected` flips, and the outline moves its native
/// selection. Arrow keys, type-select, disclosure and VoiceOver's selected
/// row stay native.
struct SessionSidebarOutline: NSViewRepresentable {
    static let dragType = NSPasteboard.PasteboardType("co.sstools.batty.sidebar-session")

    let windowRuntime: WindowRuntime
    let store: AppStateStore
    let style: SidebarRowStyle
    let actions: SidebarRowActions
    let separatesTopSessions: Bool

    func makeCoordinator() -> SessionSidebarCoordinator {
        SessionSidebarCoordinator(windowRuntime: windowRuntime, store: store, style: style, actions: actions)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let outline = SessionSidebarOutlineView()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("session"))
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.style = .sourceList
        outline.rowSizeStyle = .medium
        outline.indentationPerLevel = 12
        outline.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        outline.allowsEmptySelection = false
        outline.allowsMultipleSelection = false
        outline.allowsTypeSelect = true
        outline.autosaveExpandedItems = false
        outline.floatsGroupRows = false
        outline.backgroundColor = .clear
        outline.setAccessibilityIdentifier("session-sidebar")
        outline.registerForDraggedTypes([Self.dragType])
        outline.setDraggingSourceOperationMask(.move, forLocal: true)
        outline.dataSource = context.coordinator
        outline.delegate = context.coordinator
        outline.separatorLine.autoresizingMask = [.width]
        outline.addSubview(outline.separatorLine)

        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        context.coordinator.apply(outline: outline)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let outline = scroll.documentView as? SessionSidebarOutlineView else { return }
        context.coordinator.update(representable: self, outline: outline)
    }
}

final class SessionSidebarOutlineView: NSOutlineView {
    let separatorLine = SidebarSeparatorLine()
    /// The first Session below the top ones, or nil for no line.
    weak var sessionBelowSeparator: SessionRuntime?

    /// The outline moves its rows here when it enters a window or changes its
    /// style, after the coordinator's `apply`. An expand, collapse or move
    /// causes no layout, so `apply` places the line too.
    override func layout() {
        super.layout()
        placeSeparator()
    }

    /// Puts the line over the last point of the row above
    /// `sessionBelowSeparator`, which is that Session's last Pane row while it
    /// is expanded.
    func placeSeparator() {
        let row = sessionBelowSeparator.map { self.row(forItem: $0) } ?? -1
        guard row >= 0 else {
            if !separatorLine.isHidden { separatorLine.isHidden = true }
            return
        }
        let frame = NSRect(x: 0, y: rect(ofRow: row).minY - 1, width: bounds.width, height: 1)
        if separatorLine.frame != frame { separatorLine.frame = frame }
        if separatorLine.isHidden { separatorLine.isHidden = false }
    }
}

/// The line under the top Sessions (#0967). Decoration only: it is no row or
/// item, takes no clicks or drags and isn't read by VoiceOver.
final class SidebarSeparatorLine: NSView {
    var color: NSColor = .separatorColor {
        didSet {
            if color != oldValue { needsDisplay = true }
        }
    }
    var inset: CGFloat = 0 {
        didSet {
            if inset != oldValue { needsDisplay = true }
        }
    }

    init() {
        super.init(frame: .zero)
        isHidden = true
        setAccessibilityElement(false)
        // As a constraint, the autoresizing mask keeps the distance from the
        // line's right edge to the outline's, which is the outline's whole
        // width while the hidden line has none. The Sidebar's column could
        // then never get narrower than that.
        translatesAutoresizingMaskIntoConstraints = false
        // The outline adds its row views above this one, and a themed row
        // fills its whole background, so the line needs a higher layer.
        wantsLayer = true
        layer?.zPosition = 1
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        color.setFill()
        bounds.insetBy(dx: inset, dy: 0).fill(using: .sourceOver)
    }
}

final class SessionSidebarCoordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
    private static let sessionCellID = NSUserInterfaceItemIdentifier("session-cell")
    private static let paneCellID = NSUserInterfaceItemIdentifier("pane-cell")
    static let railCellID = NSUserInterfaceItemIdentifier("rail-cell")
    static let railRowHeight: CGFloat = 40
    static let slideDuration: TimeInterval = 0.25

    let windowRuntime: WindowRuntime
    let store: AppStateStore
    private(set) var style: SidebarRowStyle
    private(set) var actions: SidebarRowActions
    /// "Move sessions you work in into the top 5" is on.
    var separatesTopSessions = false
    /// What the outline shows: the Sessions and each Session's Panes as of
    /// the last reload or move. The data source answers from these, never from the
    /// live model, so the outline's row indices always match its own items.
    private var sessions: [SessionRuntime] = []
    private var panes: [ObjectIdentifier: [PaneRuntime]] = [:]
    /// Set while `apply` drives the outline, so the selection and expansion
    /// notifications AppKit posts for those calls are not read as the user's.
    private var applyingModelChange = false
    /// Set by a drop, which already showed the user where the row goes, so
    /// the next `apply` reorders without a slide.
    private var reorderedByDrop = false
    var reducesMotion: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    /// The `WindowRuntime.sidebarStyle` the outline is configured for.
    private(set) var presentedStyle: SidebarStyle = .names
    /// The names layout's row metrics, kept while the rail replaces them.
    private var namesRowMetrics: (sizeStyle: NSTableView.RowSizeStyle, height: CGFloat)?

    init(windowRuntime: WindowRuntime, store: AppStateStore, style: SidebarRowStyle, actions: SidebarRowActions) {
        self.windowRuntime = windowRuntime
        self.store = store
        self.style = style
        self.actions = actions
    }

    func update(representable: SessionSidebarOutline, outline: NSOutlineView) {
        actions = representable.actions
        separatesTopSessions = representable.separatesTopSessions
        apply(outline: outline, style: representable.style)
    }

    /// The model → AppKit direction, run only from the representable's
    /// make and update (and from a rejected user selection, to snap back).
    /// Its reads of observed state are what the update depends on. It writes
    /// no observed state and changes no responder, and calls AppKit only
    /// where the outline differs from the model: a Session switch is one
    /// `selectRowIndexes`. The structure calls run only when the Sessions or
    /// a Session's Panes change. A new order of the same Sessions slides the
    /// rows, unless it comes from a drop or Reduce Motion is on.
    func apply(outline: NSOutlineView, style newStyle: SidebarRowStyle? = nil) {
        applyingModelChange = true
        defer { applyingModelChange = false }
        let isDrop = reorderedByDrop
        reorderedByDrop = false

        let liveSessions = windowRuntime.sessions
        let livePanes = Dictionary(uniqueKeysWithValues: liveSessions.map {
            (ObjectIdentifier($0), $0.tree.panesSortedByColumnThenRow)
        })
        let liveStyle = windowRuntime.sidebarStyle
        if liveStyle != presentedStyle {
            presentedStyle = liveStyle
            configureOutline(outline, for: liveStyle)
            sessions = liveSessions
            panes = livePanes
            outline.reloadData()
        } else if !isDrop,
                  let moves = SidebarReorder.moves(from: sessions.map(ObjectIdentifier.init), to: liveSessions.map(ObjectIdentifier.init)),
                  livePanes.mapValues({ $0.map(ObjectIdentifier.init) }) == panes.mapValues({ $0.map(ObjectIdentifier.init) }),
                  !reducesMotion() {
            slideRows(of: outline, to: liveSessions, moves: moves)
        } else if liveSessions.map(ObjectIdentifier.init) != sessions.map(ObjectIdentifier.init) {
            sessions = liveSessions
            panes = livePanes
            outline.reloadData()
        } else {
            for session in sessions {
                let key = ObjectIdentifier(session)
                let live = livePanes[key] ?? []
                if live.map(ObjectIdentifier.init) != (panes[key] ?? []).map(ObjectIdentifier.init) {
                    panes[key] = live
                    outline.reloadItem(session, reloadChildren: true)
                }
            }
        }

        // The rail shows no Pane rows, so it leaves each Session's expanded
        // state alone; back in names this loop re-expands from the model.
        for session in sessions where !isRail && session.isPaneListExpanded != outline.isItemExpanded(session) {
            if session.isPaneListExpanded {
                outline.expandItem(session)
            } else {
                outline.collapseItem(session)
            }
        }

        if let newStyle, newStyle != style {
            style = newStyle
            outline.enumerateAvailableRowViews { rowView, row in
                if let rowView = rowView as? SidebarOutlineRowView {
                    self.styleRowView(rowView, isSessionRow: outline.item(atRow: row) is SessionRuntime)
                }
                if let cell = rowView.view(atColumn: 0) as? SidebarCellHostingView, let item = outline.item(atRow: row) {
                    self.configure(cell, for: item)
                }
            }
        }

        if let selected = windowRuntime.selectedSession {
            let row = outline.row(forItem: selected)
            if row >= 0, outline.selectedRow != row {
                outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            }
        }

        updateSeparator(of: outline)
    }

    private func updateSeparator(of outline: NSOutlineView) {
        guard let outline = outline as? SessionSidebarOutlineView else { return }
        outline.separatorLine.color = style.divider.map(NSColor.init) ?? .separatorColor
        outline.separatorLine.inset = isRail ? 8 : 12
        outline.sessionBelowSeparator = SessionPromotion
            .separatorIndex(sessionCount: sessions.count, isOn: separatesTopSessions)
            .map { sessions[$0 + 1] }
        outline.placeSeparator()
    }

    /// The outline asks the data source for children only after `endUpdates`,
    /// so `sessions` takes the final order inside the block. The duration is
    /// set because SwiftUI's update can run in a context with another one.
    private func slideRows(of outline: NSOutlineView, to liveSessions: [SessionRuntime], moves: [SidebarReorder.Move]) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.slideDuration
            outline.beginUpdates()
            sessions = liveSessions
            for move in moves {
                outline.moveItem(at: move.from, inParent: nil, to: move.to, inParent: nil)
            }
            outline.endUpdates()
        }
    }

    private var isRail: Bool { presentedStyle == .symbols }

    private func configureOutline(_ outline: NSOutlineView, for style: SidebarStyle) {
        switch style {
        case .symbols:
            if namesRowMetrics == nil {
                namesRowMetrics = (outline.rowSizeStyle, outline.rowHeight)
            }
            outline.style = .plain
            outline.indentationPerLevel = 0
            outline.rowSizeStyle = .custom
            outline.rowHeight = Self.railRowHeight
        case .names:
            outline.style = .sourceList
            if let metrics = namesRowMetrics {
                outline.rowSizeStyle = metrics.sizeStyle
                outline.rowHeight = metrics.height
                namesRowMetrics = nil
            }
            // After the row size: a source list re-derives its indentation
            // when the row size style changes.
            outline.indentationPerLevel = 12
        }
    }

    // MARK: - Data source

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let item else { return sessions.count }
        guard !isRail, let session = item as? SessionRuntime else { return 0 }
        return panes[ObjectIdentifier(session)]?.count ?? 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let session = item as? SessionRuntime else { return sessions[index] }
        return panes[ObjectIdentifier(session)]?[index] as Any
    }

    /// Every Session has a disclosure triangle, single-Pane ones included.
    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        !isRail && item is SessionRuntime
    }

    // MARK: - Rows and cells

    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
        let rowView = SidebarOutlineRowView()
        styleRowView(rowView, isSessionRow: item is SessionRuntime)
        return rowView
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        let identifier = isRail ? Self.railCellID : item is SessionRuntime ? Self.sessionCellID : Self.paneCellID
        let cell: SidebarCellHostingView
        if let reused = outlineView.makeView(withIdentifier: identifier, owner: nil) as? SidebarCellHostingView {
            cell = reused
        } else {
            cell = SidebarCellHostingView(rootView: SidebarCellRoot(content: AnyView(EmptyView()), emphasized: false, selected: false))
            cell.sizingOptions = []
            cell.identifier = identifier
        }
        configure(cell, for: item)
        return cell
    }

    private func styleRowView(_ rowView: SidebarOutlineRowView, isSessionRow: Bool) {
        rowView.fill = style.sidebarFill.map(NSColor.init)
        rowView.tint = isSessionRow ? style.selectionTint.map(NSColor.init) : nil
        rowView.isRail = isRail
    }

    private func configure(_ cell: SidebarCellHostingView, for item: Any) {
        if isRail, let session = item as? SessionRuntime {
            cell.content = SessionSidebarView.railCell(
                session: session,
                store: store,
                windowRuntime: windowRuntime,
                accent: style.accent,
                actions: { [weak self] in self?.actions ?? SidebarRowActions() }
            )
        } else if let session = item as? SessionRuntime {
            cell.content = SessionSidebarView.sessionCell(
                session: session,
                store: store,
                windowRuntime: windowRuntime,
                accent: style.accent,
                actions: { [weak self] in self?.actions ?? SidebarRowActions() }
            )
        } else if let pane = item as? PaneRuntime,
                  let session = sessions.first(where: { panes[ObjectIdentifier($0)]?.contains { $0 === pane } == true }) {
            cell.content = SessionSidebarView.paneCell(
                pane: pane,
                session: session,
                windowRuntime: windowRuntime,
                accent: style.accent,
                onBackgroundSettings: { [weak self] in self?.actions.onPaneBackground(pane.id) }
            )
        }
    }

    // MARK: - Selection

    /// Pane rows are never selected: a click on one selects its Session
    /// through `PaneRow`'s tap, and arrow keys skip them (#0258).
    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        item is SessionRuntime
    }

    func outlineView(_ outlineView: NSOutlineView, typeSelectStringFor tableColumn: NSTableColumn?, item: Any) -> String? {
        (item as? SessionRuntime)?.title
    }

    /// The AppKit → model direction: the user's click, arrow key or
    /// type-select, an event-origin write. `selectSessionFromSidebar` rejects
    /// anything that isn't a Session in this window, so while Sessions exist
    /// one is always selected (#0258). A rejected selection snaps the outline
    /// back to the model's.
    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !applyingModelChange, let outline = notification.object as? NSOutlineView else { return }
        let item = outline.item(atRow: outline.selectedRow)
        windowRuntime.selectSessionFromSidebar(id: (item as? SessionRuntime)?.id)
        if (item as? SessionRuntime)?.id != windowRuntime.selectedSessionID {
            apply(outline: outline)
        }
    }

    // MARK: - Disclosure

    func outlineViewItemDidExpand(_ notification: Notification) {
        setExpanded(true, from: notification)
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        setExpanded(false, from: notification)
    }

    /// The user's disclosure-triangle click.
    private func setExpanded(_ expanded: Bool, from notification: Notification) {
        guard !applyingModelChange,
              let session = notification.userInfo?["NSObject"] as? SessionRuntime,
              session.isPaneListExpanded != expanded else { return }
        session.isPaneListExpanded = expanded
    }

    // MARK: - Drag reorder

    /// Session promotion (#0960) holds off while a drag is in flight.
    func outlineView(_ outlineView: NSOutlineView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint, forItems draggedItems: [Any]) {
        windowRuntime.isSidebarDragActive = true
    }

    func outlineView(_ outlineView: NSOutlineView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        windowRuntime.isSidebarDragActive = false
    }

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        guard let session = item as? SessionRuntime else { return nil }
        let pasteboardItem = NSPasteboardItem()
        pasteboardItem.setString(session.id.uuidString, forType: SessionSidebarOutline.dragType)
        return pasteboardItem
    }

    /// Only this outline's own Session drags, always retargeted to a position
    /// between root rows: a drop on a Session goes before it, a drop among
    /// its Panes goes after it.
    func outlineView(
        _ outlineView: NSOutlineView,
        validateDrop info: NSDraggingInfo,
        proposedItem item: Any?,
        proposedChildIndex index: Int
    ) -> NSDragOperation {
        guard (info.draggingSource as? NSOutlineView) === outlineView, draggedSessionIndex(info) != nil else { return [] }
        let target: Int
        if let session = item as? SessionRuntime, let position = sessions.firstIndex(where: { $0 === session }) {
            target = index == NSOutlineViewDropOnItemIndex ? position : position + 1
        } else if let pane = item as? PaneRuntime,
                  let position = sessions.firstIndex(where: { panes[ObjectIdentifier($0)]?.contains { $0 === pane } == true }) {
            target = position + 1
        } else {
            target = index == NSOutlineViewDropOnItemIndex ? sessions.count : index
        }
        outlineView.setDropItem(nil, dropChildIndex: target)
        return .move
    }

    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        guard item == nil, index >= 0, let from = draggedSessionIndex(info) else { return false }
        moveSession(from: from, toRootIndex: index)
        return true
    }

    /// The root drop index counts positions before the dragged row is
    /// removed, as `moveSessions(fromOffsets:toOffset:)` does.
    func moveSession(from source: Int, toRootIndex destination: Int) {
        reorderedByDrop = true
        windowRuntime.moveSessions(fromOffsets: IndexSet(integer: source), toOffset: destination)
    }

    private func draggedSessionIndex(_ info: NSDraggingInfo) -> Int? {
        guard let string = info.draggingPasteboard.string(forType: SessionSidebarOutline.dragType),
              let id = UUID(uuidString: string) else { return nil }
        return windowRuntime.sessions.firstIndex { $0.id == id }
    }
}

/// A cell's SwiftUI root. `emphasized` follows the row's selected-and-focused
/// state, so the selected row's text reads against the accent highlight;
/// `selected` bolds the selected row's text whether or not the window is key.
///
/// The full-height frame makes `NSHostingView` report the content's baseline
/// where it is drawn (centred in the row). AppKit places the disclosure
/// chevron from that baseline, so without it the chevron sits at the top.
struct SidebarCellRoot: View {
    let content: AnyView
    let emphasized: Bool
    let selected: Bool

    var body: some View {
        let base = content
            .bold(selected)
            .frame(maxHeight: .infinity)
        if emphasized {
            base
                .foregroundStyle(Color.white)
                .environment(\.backgroundProminence, .increased)
        } else {
            base
        }
    }
}

final class SidebarCellHostingView: NSHostingView<SidebarCellRoot> {
    var content = AnyView(EmptyView()) {
        didSet { render() }
    }

    /// Set by `SidebarOutlineRowView` when its selection or emphasis changes.
    var emphasized = false {
        didSet {
            if emphasized != oldValue { render() }
        }
    }

    /// Set by `SidebarOutlineRowView` when its selection changes.
    var selected = false {
        didSet {
            if selected != oldValue { render() }
        }
    }

    private func render() {
        rootView = SidebarCellRoot(content: content, emphasized: emphasized, selected: selected)
    }
}

/// Paints the themed or see-through sidebar fill, and on a selected Session
/// row a subtle tint instead of the system's selection block, which ignores
/// the themed sidebar (#0135). With no fill the row is the native source
/// list row.
final class SidebarOutlineRowView: NSTableRowView {
    var fill: NSColor? {
        didSet {
            needsDisplay = true
            syncCellEmphasis()
        }
    }
    var tint: NSColor? {
        didSet { needsDisplay = true }
    }
    /// The symbols-only rail draws its own rounded selection with a ring,
    /// since the bold name that marks the selected row is gone.
    var isRail = false {
        didSet {
            guard isRail != oldValue else { return }
            needsDisplay = true
            syncCellEmphasis()
        }
    }

    override var isSelected: Bool {
        didSet { syncCellEmphasis() }
    }
    override var isEmphasized: Bool {
        didSet { syncCellEmphasis() }
    }

    override var interiorBackgroundStyle: NSView.BackgroundStyle {
        fill == nil && !isRail ? super.interiorBackgroundStyle : .normal
    }

    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        syncCellEmphasis()
    }

    private func syncCellEmphasis() {
        let emphasized = isSelected && interiorBackgroundStyle == .emphasized
        for case let cell as SidebarCellHostingView in subviews {
            cell.emphasized = emphasized
            cell.selected = isSelected
        }
    }

    override func drawBackground(in dirtyRect: NSRect) {
        guard let fill else {
            super.drawBackground(in: dirtyRect)
            return
        }
        fill.setFill()
        dirtyRect.fill()
    }

    override func drawSelection(in dirtyRect: NSRect) {
        if isRail {
            let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 6, dy: 2), xRadius: 8, yRadius: 8)
            let color = tint ?? NSColor.controlAccentColor.withAlphaComponent(0.25)
            color.setFill()
            shape.fill()
            (tint ?? NSColor.controlAccentColor).withAlphaComponent(0.8).setStroke()
            let ring = NSBezierPath(roundedRect: bounds.insetBy(dx: 6.5, dy: 2.5), xRadius: 7.5, yRadius: 7.5)
            ring.lineWidth = 1
            ring.stroke()
            return
        }
        guard fill != nil else {
            super.drawSelection(in: dirtyRect)
            return
        }
        if let tint {
            tint.setFill()
            bounds.fill(using: .sourceOver)
        }
    }
}
