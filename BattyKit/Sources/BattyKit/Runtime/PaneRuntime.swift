// PaneRuntime.swift

import Foundation
import Observation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "PaneRuntime")

@Observable
public final class PaneRuntime: Identifiable {
    public let id: UUID
    public var tabs: [TabRuntime] {
        didSet { tellTabsTheirPane() }
    }
    /// The Tab this Pane shows. The observer is the one choke point that
    /// moves the terminal's shown state to the incoming Tab
    /// (`TerminalHostStore.moveShown`), synchronously, so the outgoing
    /// terminal is hidden here rather than from a SwiftUI callback inside
    /// layout (#0605). It then reports the change to the owning tree, which
    /// requests focus for it when this is the focused Pane of the selected
    /// Session (`SplitTree.activeTabDidChange`). Every writer must therefore
    /// be event-origin (an action, a command, a gesture handler), never
    /// `body` or a layout-driven callback.
    public var activeTabID: UUID {
        didSet {
            guard oldValue != activeTabID else { return }
            if kind == .terminal {
                TerminalHostStore.shared.moveShown(from: oldValue, to: activeTabID)
            }
            tree?.activeTabDidChange(in: self)
        }
    }
    /// The tree this Pane is a leaf of. Set by `SplitTree.init(root:)` and
    /// `SplitTree.adopt`; used only to report active-Tab changes.
    @ObservationIgnored weak var tree: SplitTree?
    public internal(set) var unseenBellCount: Int = 0
    /// Whether this pane is hidden from view. The Ghostty surface (PTY +
    /// scrollback) keeps running; `WindowRuntime.hidePane` marks its Tabs
    /// not shown in `TerminalHostStore`. Tree structure is unchanged — hidden is a leaf property.
    public var isHidden: Bool = false

    /// The owning session, set by ``attachToSession(_:)`` once this pane
    /// joins a `SessionRuntime`'s `SplitTree`. `nil` for a pane not yet
    /// attached (see `TabRuntime.attachContext(paneID:sessionID:)` for why
    /// this is deferred rather than known at `init`).
    public internal(set) var sessionID: UUID?

    /// The kind of content this pane hosts (`docs/pane-kinds.md`). Set once
    /// at `init` and never mutated — there is no user-facing "convert this
    /// pane" operation. `.terminal` is the default so every existing call
    /// site (there are many, across `SplitTree`, `SessionRuntime.init`,
    /// tests) keeps constructing an ordinary terminal pane unchanged.
    ///
    /// Scope note (#0315): a non-terminal-kind `PaneRuntime` still holds one
    /// ordinary `TabRuntime`, exactly like a terminal pane — `tabs` does not
    /// become `[]` and `activeTabID` does not become optional, which is a
    /// deliberate narrowing of `docs/pane-kinds.md` §1's fuller design (that
    /// document itself calls the `tabs: []`/`activeTabID: UUID?` migration
    /// "real, mechanical churn across a double-digit number of call sites"
    /// and explicitly punts performing it to whichever issue wires the
    /// model in). `PaneView`'s non-terminal arm never reads or renders that
    /// tab — it never reaches `TerminalPlaceholderView`, so no PTY is ever
    /// spawned — so the only cost is one otherwise-inert `TerminalViewState`
    /// per non-terminal pane. This keeps the change surgical: every
    /// existing reader of `pane.tabs`/`pane.activeTabID` (there are
    /// double digits of them too — `WindowRuntime`, `AppStateStore`,
    /// `TopologyPayloadBuilder`, the sidebar pane row) keeps compiling and
    /// behaving unchanged, and the close cascade
    /// (`WindowRuntime.closePane`) tears the inert tab down through its
    /// existing, unmodified path with no kind-gated branch needed. Flagging
    /// for whoever implements the first real non-terminal view (most likely
    /// #0304): if that view needs the full `tabs: []` migration for its own
    /// reasons, it still has to happen then; it was not required to land
    /// the CLI plumbing this issue ships.
    public let kind: PaneContentKind

    /// Model-owned non-terminal content, addressable by the pane's owner
    /// (`WindowRuntime.hidePane`/`showPane`/`closePane`) without depending
    /// on SwiftUI view identity — the same relationship
    /// `TabRuntime.terminal: TerminalViewState` has to its Tab
    /// (`docs/pane-view-lifecycle.md` §5, "the conformer is model-owned").
    /// `nil` for `.terminal` panes and for any non-terminal kind that
    /// hasn't wired a concrete conformer yet — `.systemMetrics` (#0314) and
    /// `.gitStatus` (#0304) are the only kinds with one today. Set at
    /// `init`, alongside `kind`, and replaced only by ``readFrom(_:contentFactory:)``.
    public private(set) var content: (any PaneContentLifecycle)?

    /// Where a view Pane reads its data. Set at `init`, alongside `kind`, and
    /// changed only by ``readFrom(_:contentFactory:)``, which rebuilds the
    /// content with it. A Pane with a server source is built with a matching
    /// `contentFactory` (`makeContent(for:source:)`).
    public private(set) var source: PaneSource

    /// Belfry's id of the remote terminal whose program opened this view (`pane.split`), which may
    /// close it again. In memory only.
    @ObservationIgnored var openedFor: String?
    /// The Logs predicate that program chose. Read from doesn't take it to another computer.
    /// In memory only.
    @ObservationIgnored var programPredicate: String?

    /// This Pane's terminal background. `nil` follows the Session's override,
    /// then the app-wide default; a non-nil value is complete and ignores later
    /// changes to either. `snapshot()` doesn't carry it; a Project restores it
    /// at open and Update Project captures it.
    public private(set) var backgroundOverride: TerminalBackgroundSettings?

    /// The image this Pane opened without, because it was missing, rejected or
    /// hadn't reached this Mac. Device state: a user write to this Pane's
    /// background clears it, but not one that changes only its other settings.
    /// Observed, because the background sheet shows it.
    var pendingImage: ProjectTabImage?
    /// The Project slot this Pane opened as and the value it gave it, so a
    /// Project save can tell an inherited value from the user's.
    @ObservationIgnored var projectBackgroundSeed: ProjectBackgroundSeed?
    /// Images that arrived since the Project opened, so a sheet's Cancel
    /// doesn't undo one that landed while it was open.
    @ObservationIgnored var arrivedImages: [ProjectTabImage: String] = [:]

    /// A mirror of the owning `SessionRuntime.backgroundOverride`, written only
    /// by `SplitTree`. Observed because `AppStateStore.isWindowSeeThrough` reads
    /// it through ``effectiveTerminalOpacity(appWide:)``. Stays `nil` on a
    /// non-terminal Pane.
    private(set) var sessionBackgroundOverride: TerminalBackgroundSettings?
    /// Whether the Session draws its image behind its Panes, for later Tabs.
    @ObservationIgnored private var isSessionPictureShown = false

    /// A mirror of the owning `SessionRuntime.themeOverride`, written only by
    /// `SplitTree`, so a Tab this Pane creates starts in the Session's Theme.
    @ObservationIgnored
    private(set) var sessionThemeOverride: ThemePair?

    /// Where a Tab this Pane creates reads the app-wide background. Production
    /// stays on `.live`; tests pass their own.
    @ObservationIgnored
    private let tabBackgroundGate: AppWideBackgroundGate

    /// Builds the concrete `PaneContentLifecycle` conformer for `kind`, or
    /// `nil` for kinds with no conformer (yet). The default
    /// `contentFactory` `PaneRuntime.init` uses.
    ///
    /// A `.gitStatus` pane built through this default resolves its
    /// directory to `$HOME` — the resolution-order fallback of last resort
    /// (`docs/design/git-status-view.md` §1). A caller that has a better
    /// answer (the CLI's `--path`, or the source pane's cwd when splitting)
    /// passes its own `contentFactory` to `PaneRuntime.init` instead of
    /// relying on this default — see `SplitTree.makePane`.
    ///
    /// **Exhaustive, no `default:`** — adding a new `PaneContentKind` case
    /// without adding a matching arm here is a compile error, not a
    /// silently-resolved-to-`nil` gap. `#0305`/`#0313` land their own arms
    /// as each conformer ships; today they still resolve to `nil`
    /// explicitly, matched case-by-case, not through a catch-all that
    /// would also swallow a real future omission.
    public static func makeContent(for kind: PaneContentKind) -> (any PaneContentLifecycle)? {
        switch kind {
        case .terminal: return nil
        case .gitStatus: return GitStatusPaneContent(directoryPath: NSHomeDirectory())
        case .processStatus: return nil
        case .lmStudioDashboard: return LMStudioDashboardPaneContent()
        case .systemMetrics: return SystemMetricsPaneContent()
        case .logs: return LogsPaneContent()
        case .storage: return StoragePaneContent()
        case .unavailable: return nil
        }
    }

    /// `makeContent(for:)` for a Pane that reads `source`. The only place a
    /// server source builds remote content; pass it as `contentFactory`
    /// together with the same `source` to `init`. Exhaustive, like
    /// `makeContent(for:)`.
    ///
    /// A server's Git Status Pane built here reads `~`, the server's home. A
    /// caller that knows the folder (a `--path`, a remote Tab's folder, a
    /// restore) builds `GitStatusPaneContent(directoryPath:server:)` in its
    /// own `contentFactory` instead.
    public static func makeContent(for kind: PaneContentKind, source: PaneSource) -> (any PaneContentLifecycle)? {
        makeContent(for: kind, source: source, tabLookup: { _ in nil })
    }

    /// `makeContent(for:source:)` with the tree's Tab lookup, which a
    /// server's Process Status Pane needs to follow a remote Tab picked later
    /// from its menu. It starts with no process selected.
    public static func makeContent(for kind: PaneContentKind, source: PaneSource,
                                   tabLookup: @escaping (UUID) -> TabRuntime?) -> (any PaneContentLifecycle)? {
        guard case .server(let server) = source else { return makeContent(for: kind) }
        switch kind {
        case .systemMetrics: return SystemMetricsPaneContent(server: server)
        case .gitStatus: return GitStatusPaneContent(directoryPath: "~", server: server)
        case .processStatus: return ProcessStatusPaneContent(server: server, target: nil, tabLookup: tabLookup)
        case .logs: return LogsPaneContent(settings: LogsStreamSettings(predicate: ""), server: server)
        case .terminal, .lmStudioDashboard, .storage, .unavailable: return makeContent(for: kind)
        }
    }

    public init(
        id: UUID = UUID(),
        tabs: [TabRuntime]? = nil,
        unseenBellCount: Int = 0,
        isHidden: Bool = false,
        kind: PaneContentKind = .terminal,
        source: PaneSource = .thisMac,
        isSessionSelected: Bool = true,
        tabBackgroundGate: AppWideBackgroundGate = .live,
        contentFactory: @MainActor (PaneContentKind) -> (any PaneContentLifecycle)? = PaneRuntime.makeContent
    ) {
        self.id = id
        self.tabBackgroundGate = tabBackgroundGate
        let initial = tabs ?? [TabRuntime(backgroundGate: tabBackgroundGate)]
        precondition(!initial.isEmpty, "PaneRuntime must contain at least one Tab")
        self.tabs = initial
        self.activeTabID = initial[0].id
        self.unseenBellCount = unseenBellCount
        self.isHidden = isHidden
        // `contentFactory` is injectable specifically so test code that
        // constructs a `.systemMetrics` (or future non-terminal-kind)
        // `PaneRuntime` isn't forced to also start a real conformer's real
        // background work (a live 1 Hz sampling `Task` making real host/
        // IOKit calls, in this kind's case) as a side effect of
        // construction — `docs/pane-view-lifecycle.md` §5 still requires
        // `setUp` to run "at Pane creation," not from view-driven code; the
        // factory changes *who builds the conformer*, not *when `setUp`
        // runs*. Production call sites all use the default, unchanged
        // behavior (`PaneRuntime.makeContent`).
        let content = contentFactory(kind)
        self.content = content
        // The non-selected-Session visibility fact is delivered post-
        // construction by `WindowRuntime.selectedSessionID`'s `didSet` →
        // `applySelectionVisibility` (#0349) for every *later* selection
        // change, but a Pane can be *created* directly into a background
        // (non-selected) Session — `AppStateStore.splitPane(id:...)`'s XPC
        // `pane split` verb never touches `selectedSessionID` (#0257: a
        // mutation aimed at a background target must not switch the active
        // session), so construction time is the one moment that sweep can't
        // reach. `isSessionSelected` is how the caller supplies that fact
        // up front (effective visibility at creation: the selected Session
        // of a window that is not occluded), so a Pane created hidden *or* created into a background
        // Session goes straight to `.suspended` without ever passing through
        // `.active` — `docs/pane-view-lifecycle.md` §3's `notSetUp →
        // suspended` edge. Defaults to `true` here — unlike
        // `SplitTree.makePane`'s own `isSessionSelected` parameter, which
        // has no default (`#0359` applied the same rule to that function's
        // `tabLookup`) — because every production non-terminal Pane goes
        // through `makePane`, which already requires the flag; this
        // default only covers direct `PaneRuntime(kind:...)` construction,
        // overwhelmingly test code with no notion of "which Session is
        // selected" to supply.
        content?.setUp(visible: !isHidden && isSessionSelected)
        self.kind = kind
        self.source = source
        // An initializer doesn't run the observer.
        tellTabsTheirPane()
    }

    private func tellTabsTheirPane() {
        for tab in tabs { tab.pane = self }
    }

    /// Switches a view Pane between this Mac and a server in place: same id,
    /// same place in the tree. The old content is torn down before the new
    /// one is set up, so a switch never leaves two samplers or subscriptions
    /// alive. Returns false, changing nothing, for the current source, a kind
    /// not in `ReadFromMenu.switchableKinds`, a Process Status whose target
    /// can't switch (`ReadFromMenu.processTargetCanSwitch`), or a Pane
    /// without content. The
    /// gate is the caller's (`AppStateStore.readFrom(paneID:source:)`).
    /// Event-origin only: a menu action or a command, never `body`.
    @discardableResult
    func readFrom(
        _ newSource: PaneSource,
        contentFactory: @MainActor (PaneContentKind, PaneSource) -> (any PaneContentLifecycle)? = PaneRuntime.makeContent(for:source:)
    ) -> Bool {
        guard newSource != source, ReadFromMenu.switchableKinds.contains(kind), let old = content else { return false }
        if kind == .processStatus {
            guard let process = old as? ProcessStatusPaneContent, ReadFromMenu.processTargetCanSwitch(process.target) else { return false }
        }
        let visible = old.lifecyclePhase == .active
        old.tearDown()
        let new = contentFactory(kind, newSource)
        new?.setUp(visible: visible)
        content = new
        source = newSource
        return true
    }

    /// Replaces a restored view's placeholder (`RemoteViewRestoringPaneContent`)
    /// with the content `makeContent` builds for `server`, once the paired
    /// servers list it, and takes the server's name into `source`. The
    /// placeholder is torn down first and the new content set up with its
    /// visibility. False, changing nothing, when the content isn't such a
    /// placeholder for `server`'s pin. Event-origin only: the directory's
    /// `replace(with:)`, never `body`.
    @discardableResult
    func resolveRestoredSource(
        _ server: RemoteServerRef,
        makeContent: (RemoteViewRestoringPaneContent) -> (any PaneContentLifecycle)?
    ) -> Bool {
        guard let restoring = content as? RemoteViewRestoringPaneContent, restoring.pin == server.pin else { return false }
        let visible = restoring.lifecyclePhase == .active
        restoring.tearDown()
        let new = makeContent(restoring)
        new?.setUp(visible: visible)
        content = new
        source = .server(server)
        return true
    }

    /// A `Pane` value-type snapshot suitable for workspace persistence.
    public func snapshot() -> Pane {
        Pane(id: id, isHidden: isHidden, kind: kind)
    }

    public var activeTab: TabRuntime? {
        tabs.first { $0.id == activeTabID } ?? tabs.first
    }

    /// The terminal opacity this Pane renders at, given the app-wide default.
    func effectiveTerminalOpacity(appWide: Double) -> Double {
        guard kind == .terminal else { return (backgroundOverride ?? sessionBackgroundOverride)?.terminalOpacity ?? appWide }
        return tabs.map { ($0.backgroundOverride ?? backgroundOverride ?? sessionBackgroundOverride)?.terminalOpacity ?? appWide }.min() ?? appWide
    }

    /// Applies to every Tab here now, replacing their own values, and `addTab`
    /// carries it to later ones. A non-terminal Pane's one Tab is never
    /// rendered, so it has no background to set. Idempotent, so a re-asserted
    /// value doesn't re-push to the Tabs.
    public func setBackgroundOverride(_ newOverride: TerminalBackgroundSettings?) {
        setBackgroundOverride(newOverride, replacingOwnOf: tabs)
    }

    /// The other Tabs keep a value of their own, and the image that it waits for.
    func setBackgroundOverride(_ newOverride: TerminalBackgroundSettings?, replacingOwnOf replaced: [TabRuntime]) {
        guard kind == .terminal,
              newOverride != backgroundOverride || replaced.contains(where: { $0.backgroundOverride != nil })
        else { return }
        if newOverride != backgroundOverride { backgroundOverride = newOverride }
        pendingImage = nil
        pushOverridesToTabs(clearingOwnOf: Set(replaced.map(\.id)))
    }

    /// A Pane that follows can only follow its Session.
    func customizeBackground(from shown: EffectiveBackground) {
        guard kind == .terminal else { return }
        let waited = shown.source == .session && shown.value.imagePath == nil ? tree?.waitedSessionImage() : nil
        setBackgroundOverride(shown.value)
        if pendingImage != waited { pendingImage = waited }
    }

    /// The sheet starts from what the active Tab shows, so the Pane then takes
    /// over the image that Tab is waiting for.
    func adjustBackgroundOverride(_ newValue: TerminalBackgroundSettings, from shown: TerminalBackgroundSettings?) {
        guard kind == .terminal else { return }
        var waiting: ProjectTabImage?
        if newValue.imagePath == shown?.imagePath {
            if let tab = activeTab, tab.backgroundOverride == shown { waiting = tab.pendingTabImage }
            if waiting == nil, backgroundOverride == shown { waiting = pendingImage }
        }
        setBackgroundOverride(newValue)
        if pendingImage != waiting { pendingImage = waiting }
    }

    /// The same from this Pane's own value, whatever its active Tab shows.
    func adjustOwnBackgroundOverride(_ newValue: TerminalBackgroundSettings, replacingOwnOf replaced: [TabRuntime]? = nil) {
        guard kind == .terminal else { return }
        let waiting = newValue.imagePath == backgroundOverride?.imagePath ? pendingImage : nil
        setBackgroundOverride(newValue, replacingOwnOf: replaced ?? tabs)
        if pendingImage != waiting { pendingImage = waiting }
    }

    /// Of what the active Tab shows, as the sheet does.
    var missingImageName: String? {
        if let tab = activeTab, tab.backgroundOverride != nil { return tab.missingImageName }
        guard let own = backgroundOverride, own.imagePath == nil else { return nil }
        return pendingImage?.name
    }

    func removeBackgroundImage(from shown: TerminalBackgroundSettings) {
        guard kind == .terminal else { return }
        setBackgroundOverride(shown.withImagePath(nil))
        if pendingImage != nil { pendingImage = nil }
        projectBackgroundSeed?.imageRemoved = true
    }

    /// Sets this Pane's value without replacing the Tabs' own or ending their
    /// wait for an image: opening a Project, which restores the Tabs too, a
    /// sheet's Cancel, and removing an image, which is not a Pane edit.
    func restoreBackgroundOverride(_ value: TerminalBackgroundSettings?) {
        guard kind == .terminal, value != backgroundOverride else { return }
        backgroundOverride = value
        pushOverridesToTabs()
    }

    /// Idempotent for the same reason as ``setBackgroundOverride(_:)``.
    func setSessionBackgroundOverride(_ newOverride: TerminalBackgroundSettings?) {
        guard kind == .terminal, newOverride != sessionBackgroundOverride else { return }
        sessionBackgroundOverride = newOverride
        pushOverridesToTabs()
    }

    func setSessionPictureShown(_ shown: Bool) {
        guard kind == .terminal, shown != isSessionPictureShown else { return }
        isSessionPictureShown = shown
        for tab in tabs { tab.setSessionPictureShown(shown) }
    }

    func setSessionThemeOverride(_ newOverride: ThemePair?) {
        sessionThemeOverride = newOverride
    }

    private func pushOverridesToTabs(clearingOwnOf replaced: Set<UUID> = []) {
        for tab in tabs {
            tab.setBackgroundOverrides(pane: backgroundOverride, session: sessionBackgroundOverride, clearingOwn: replaced.contains(tab.id))
        }
    }

    /// A Pane with an override, or in a Session with one, ignores app-wide
    /// changes, as does a Tab with its own value, and a non-terminal Pane's one
    /// Tab is never rendered.
    func refreshAppWideBackground(_ appWide: TerminalBackgroundSettings) {
        guard kind == .terminal, backgroundOverride == nil, sessionBackgroundOverride == nil else { return }
        for tab in tabs {
            tab.refreshAppWideBackground(appWide)
        }
    }

    /// Unlike ``refreshAppWideBackground(_:)``, this reaches a Pane with an
    /// override, which keeps it. A non-terminal Pane's one Tab is never rendered.
    func refreshAppearance(_ appearance: TerminalAppearance, appWide: TerminalBackgroundSettings) {
        guard kind == .terminal else { return }
        for tab in tabs {
            tab.refreshAppearance(appearance, appWide: appWide)
        }
    }

    /// Adds a new Tab to this Pane. **Gated on `kind == .terminal`** (#0332)
    /// — a non-terminal pane's one `TabRuntime` is a structural placeholder
    /// `PaneView` never renders (`kind`'s doc comment above); adding a
    /// second one would produce an invisible orphan tab no view can reach,
    /// the exact defect class `docs/pane-kinds.md`'s `#0315` implementation
    /// note catalogs. Gating here, at the mutation itself, means the
    /// invariant holds regardless of which accessor spelling a caller used
    /// to reach this pane — `SessionRuntime.focusedPaneAnyKind`'s rename
    /// only helps callers that go through it; this does not require that.
    /// Returns the existing active tab and logs rather than trapping: this
    /// guards a call-site bug, not a fatal invariant, and the caller is
    /// often shared UI dispatch code where a crash is worse than a no-op.
    @discardableResult
    public func addTab(inheritingCWDFrom source: TabRuntime? = nil, workingDirectory: String? = nil, command: String? = nil, notifyOnExit: Bool = false, select: Bool = true) -> TabRuntime {
        guard kind == .terminal else {
            let kindName = kind.rawValue
            logger.error("addTab called on a non-terminal pane (kind=\(kindName, privacy: .public)); ignoring")
            return activeTab ?? tabs[0]
        }
        let cwd = workingDirectory ?? source?.localFolder?.path
        let tab = TabRuntime(workingDirectory: cwd, command: command, notifyOnExit: notifyOnExit, backgroundGate: tabBackgroundGate, paneBackgroundOverride: backgroundOverride, sessionBackgroundOverride: sessionBackgroundOverride, isSessionPictureShown: isSessionPictureShown, sessionThemeOverride: sessionThemeOverride)
        if let title = source?.folderTitle, title.folder == cwd, !title.isFromPreviousFolder {
            tab.setFolderTitle(title)
        }
        let sibling = activeTabID
        tabs.append(tab)
        if select {
            activeTabID = tab.id
        }
        if let sessionID {
            tab.attachContext(paneID: id, sessionID: sessionID)
        }
        tree?.terminalTabAdded(tab, sibling: sibling)
        return tab
    }

    /// The remote twin of ``addTab(inheritingCWDFrom:workingDirectory:command:notifyOnExit:select:)``:
    /// a Tab whose Terminal Session lives on a Belfry server.
    @discardableResult
    func addRemoteTab(_ spec: RemoteTabSpec, select: Bool = true, at index: Int? = nil) -> TabRuntime? {
        guard kind == .terminal else {
            logger.error("addRemoteTab called on a non-terminal pane; ignoring")
            return nil
        }
        let tab = TabRuntime(backgroundGate: tabBackgroundGate, paneBackgroundOverride: backgroundOverride, sessionBackgroundOverride: sessionBackgroundOverride, isSessionPictureShown: isSessionPictureShown, sessionThemeOverride: sessionThemeOverride, remote: spec)
        let sibling = activeTabID
        if let index {
            tabs.insert(tab, at: min(max(index, 0), tabs.count))
        } else {
            tabs.append(tab)
        }
        if select {
            activeTabID = tab.id
        }
        if let sessionID {
            tab.attachContext(paneID: id, sessionID: sessionID)
        }
        tree?.terminalTabAdded(tab, sibling: sibling)
        return tab
    }

    /// Attaches this pane (and every tab it currently holds) to `sessionID`.
    /// Called by `SplitTree.attachToSession(_:)` for the tree's existing
    /// panes and by `SplitTree.adopt(_:)` for a freshly-created pane — both always run before this pane's tabs can
    /// have a live libghostty surface (see `TabRuntime.attachContext`).
    public func attachToSession(_ sessionID: UUID) {
        self.sessionID = sessionID
        for tab in tabs {
            tab.attachContext(paneID: id, sessionID: sessionID)
        }
    }

    /// Removes a tab by id. Allows the pane to become empty — callers
    /// must handle the empty case (typically by removing the pane).
    /// Use ``AppStateStore/closeTab(id:)`` for the full cascade.
    ///
    /// Also releases the tab's `AppTerminalView` from the
    /// ``TerminalHostStore``. This is the one place in the app where the
    /// long-lived terminal view is removed from the host — `closeTab` is
    /// the only legitimate trigger for tearing down a libghostty surface
    /// (which kills the PTY).
    public func removeTab(id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        tabs.remove(at: index)
        if !tabs.isEmpty, activeTabID == id {
            activeTabID = tabs[max(0, index - 1)].id
        }
        TerminalHostStore.shared.releaseTerminalView(forTabID: id)
    }

    /// Closes this pane's active Tab. **Gated on `kind == .terminal`**
    /// (#0332), for the same reason as `addTab(inheritingCWDFrom:)` above —
    /// a non-terminal pane's one Tab is the structural placeholder that
    /// keeps the pane's active-tab bookkeeping well-formed; removing it
    /// would leave the pane with zero tabs, which `removeTab(id:)`'s own
    /// doc comment says callers must handle by removing the pane instead
    /// (`WindowRuntime.requestCloseFocusedTab()`/`closePane` do that, and don't
    /// call this method — they call `closeNonTerminalPane` for a
    /// non-terminal focused pane). No production call site reaches this
    /// today, but it is public API, and the whole point of this gate is
    /// that the next caller does not have to already know that.
    public func closeActiveTab() {
        guard kind == .terminal else {
            let kindName = kind.rawValue
            logger.error("closeActiveTab called on a non-terminal pane (kind=\(kindName, privacy: .public)); ignoring")
            return
        }
        removeTab(id: activeTabID)
    }

    /// Removes every tab in the pane except the one with `id`. Used by the
    /// chip context menu's "Close Other Tabs". The kept tab becomes active.
    /// Does no Bell Feed cleanup; production callers go through
    /// `WindowRuntime.closeOtherTabs(in:keeping:)`.
    public func closeOtherTabs(keeping id: UUID) {
        guard let kept = tabs.first(where: { $0.id == id }) else { return }
        let removedIDs = tabs.filter { $0.id != id }.map(\.id)
        tabs = [kept]
        activeTabID = kept.id
        for removedID in removedIDs {
            TerminalHostStore.shared.releaseTerminalView(forTabID: removedID)
        }
    }

    public func selectTab(at index: Int) {
        guard tabs.indices.contains(index) else { return }
        activeTabID = tabs[index].id
    }

    public func selectNextTab() {
        guard tabs.count > 1,
              let current = tabs.firstIndex(where: { $0.id == activeTabID })
        else { return }
        let next = (current + 1) % tabs.count
        activeTabID = tabs[next].id
    }

    public func selectPreviousTab() {
        guard tabs.count > 1,
              let current = tabs.firstIndex(where: { $0.id == activeTabID })
        else { return }
        let prev = (current - 1 + tabs.count) % tabs.count
        activeTabID = tabs[prev].id
    }
}

extension PaneRuntime: BackgroundOverrideHolder {
    /// The Pane counts as customized while any Tab in it has its own value, so
    /// the sheet and the gear never say "following" over a Tab's image.
    var isCustomized: Bool {
        backgroundOverride != nil || tabs.contains { $0.backgroundOverride != nil }
    }

    var showsCustomBackground: Bool { kind == .terminal && isCustomized }

    /// What the active Tab shows, since that is the terminal the user sees.
    func effectiveBackground(appWide: TerminalBackgroundSettings) -> EffectiveBackground {
        if let tab = activeTab { return tab.effectiveBackground(appWide: appWide) }
        return .first([(backgroundOverride, .pane), (sessionBackgroundOverride, .session)], appWide: appWide)
    }

    var narrowerLevelsNote: String? {
        let shown = activeTab?.backgroundOverride ?? backgroundOverride
        let differs = tabs.contains { tab in
            guard let own = tab.backgroundOverride else { return false }
            return own != shown
        }
        return differs
            ? String(localized: "Other Tabs in this Pane have their own backgrounds. A change here replaces them.")
            : nil
    }

    func replacedOverrides() -> [UUID: TerminalBackgroundSettings] {
        tabs.reduce(into: [:]) { result, tab in
            if let own = tab.backgroundOverride { result[tab.id] = own }
        }
    }

    func pendingSnapshot() -> BackgroundPendingSnapshot {
        BackgroundPendingSnapshot(
            pane: pendingImage,
            tabs: tabs.reduce(into: [:]) { result, tab in
                if let image = tab.pendingTabImage { result[tab.id] = image }
            }
        )
    }

    /// A Tab missing from `replaced` had no own value at open, and any it got
    /// since came from this sheet. Skips Tabs closed since the open.
    func cancelRestore(_ value: TerminalBackgroundSettings?, replaced: [UUID: TerminalBackgroundSettings], pending: BackgroundPendingSnapshot) {
        guard kind == .terminal else { return }
        let resolved = resolvedForCancel(value, pending: pending.pane, arrived: arrivedImages)
        restoreBackgroundOverride(resolved.value)
        if pendingImage != resolved.pending { pendingImage = resolved.pending }
        for tab in tabs {
            let tabResolved = resolvedForCancel(replaced[tab.id], pending: pending.tabs[tab.id], arrived: tab.arrivedImages)
            tab.restoreBackgroundOverride(tabResolved.value, pendingImage: tabResolved.pending)
        }
    }

    /// Skips Tabs closed since the values were captured.
    func restoreReplacedOverrides(_ overrides: [UUID: TerminalBackgroundSettings]) {
        for tab in tabs {
            if let own = overrides[tab.id] { tab.setBackgroundOverride(own) }
        }
    }
}

/// An image that arrived while the sheet was open ends the open-time wait.
func resolvedForCancel(
    _ value: TerminalBackgroundSettings?,
    pending: ProjectTabImage?,
    arrived: [ProjectTabImage: String]
) -> (value: TerminalBackgroundSettings?, pending: ProjectTabImage?) {
    guard let pending, let path = arrived[pending] else { return (value, pending) }
    return (value?.withImagePath(path), nil)
}
