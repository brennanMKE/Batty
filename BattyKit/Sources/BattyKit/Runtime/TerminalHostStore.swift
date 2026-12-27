// TerminalHostStore.swift

import AppKit
import BelfryProtocol
import Foundation
import GhosttyTerminal
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "TerminalHostStore")

/// Where ``TerminalHostStore/startTerminal(for:windowID:seed:)`` takes a
/// never-sized terminal view's seed size from.
public enum TerminalSeedSource: Equatable, Sendable {
    /// A new Pane split from the Pane whose active Tab is `sourceTabID`.
    case split(sourceTabID: UUID, direction: SplitDirection)
    /// One of `count` new Panes in a column to the right of the Pane whose active Tab is `sourceTabID`.
    case column(sourceTabID: UUID, count: Int)
    /// A new Tab beside `tabID` in the same Pane.
    case sibling(tabID: UUID)
    /// No source: the host's bounds, else the fallback size.
    case none
}

/// Process-wide registry of per-window `TerminalHostView`s and every
/// `AppTerminalView` created for a still-living tab.
///
/// Lifetime: created lazily on first access via ``shared`` and lives for
/// the duration of the process.
///
/// One `TerminalHostView` is created per content window and held
/// permanently until that window closes and all of its tabs have been
/// released via ``releaseTerminalView(forTabID:)``. The single-window
/// case is therefore identical to the previous singleton-`hostView`
/// design; the map just happens to have one entry.
///
/// Responsibilities:
///   * Lazily create and permanently own one ``TerminalHostView`` per
///     ``WindowID`` via ``hostView(forWindowID:)``. The host is returned
///     directly by ``TerminalHostInstaller`` (Pattern 3 from
///     `nsviewrepresentable-state-persistence.md`).
///   * Lazily create one `AppTerminalView` per `TabRuntime.id` on first
///     request and add it to the owning window's host with `isHidden = true`.
///     A Tab created by an action while its window is on screen is created
///     and started right away by ``startTerminal(for:windowID:seed:)``, which
///     gives the view a seed size so its surface starts whether or not the
///     Tab is shown; every other view is created by its placeholder.
///   * Track which window each tab's view was installed into
///     (`tabWindowMap`) so occlusion and reconciles stay scoped to one window.
///   * Show a tab's view when two separately owned facts both hold: the
///     actions that change Tab, Session or Pane visibility have marked the
///     tab shown (``setTabShown(_:forTabID:)``, ``moveShown(from:to:)``), and
///     its placeholder has reported a frame (``reportFrame(_:forTabID:)``).
///     The placeholder only reports where it is; it never decides visibility,
///     and nothing called from SwiftUI's layout pass ever hides a view (#0605).
///   * Release a host only after every one of its tabs has gone through
///     ``releaseTerminalView(forTabID:)`` (teardown gating).
@MainActor
public final class TerminalHostStore {

    public static let shared = TerminalHostStore()

    /// `WindowID` → persistent host view for that window. Entries are
    /// created lazily in ``hostView(forWindowID:)`` and removed in
    /// ``releaseHost(forWindowID:)`` once all tabs have been released.
    private var hosts: [WindowID: TerminalHostView] = [:]

    /// `tab.id` → live terminal view. Each entry is created once and
    /// persists until `releaseTerminalView(forTabID:)` is called. A tab's
    /// `TabRuntime.terminalNSView` strong-references the view; the host
    /// also strong-references it as a subview. Both go away on close.
    private var terminalViews: [UUID: AppTerminalView] = [:]

    /// `tab.id` → the `WindowID` of the window whose host the view lives
    /// in. Established when the view is created and never changes — an
    /// `AppTerminalView` is never reparented across hosts (`view-hierarchy.md`
    /// §4 cross-window clause).
    private var tabWindowMap: [UUID: WindowID] = [:]

    /// `tab.id` → live ``TabRuntime``, held weakly so a tab disappearing
    /// from the model layer (without a paired `releaseTerminalView`) does
    /// not keep the runtime alive. Used by drag-and-drop routing in
    /// ``TerminalHostView`` to map a hit-tested terminal subview back to
    /// the runtime so we can send the dropped paths through its surface.
    private var tabRuntimes: [UUID: WeakTabRuntime] = [:]

    /// Tab id → its #0696 host bridge, weakly, from the moment the Tab is
    /// made, not when its view is. A Tab restored at launch whose view was
    /// never created (a background Tab, an unselected Session) still holds a
    /// Terminal Session in the helper, and closing it must end that.
    private var hostBridges: [UUID: WeakHostBridge] = [:]

    /// Tabs whose terminal the actions last marked as shown: the Tab is its
    /// Pane's active Tab, the Pane is not hidden, and its Session is the
    /// window's selected Session. Absent means not shown. Written only
    /// through ``setTabShown(_:forTabID:)``, ``releaseTerminalView(forTabID:)``
    /// and the test reconcile ``updatePlacements(_:forWindowID:)``.
    private var shownTabIDs: Set<UUID> = []

    /// `tab.id` → the last host-local frame its placeholder reported. Absent
    /// means no frame yet, so a shown Tab stays hidden until its placeholder
    /// reports one.
    private var frames: [UUID: CGRect] = [:]

    /// `tab.id` → the `SplitTree.arrangement` that `frames[id]`, or its
    /// absence after ``forgetFrame(forTabID:arrangement:)``, is from.
    private var frameArrangements: [UUID: Int] = [:]

    /// `tab.id` → the controller's grid an observer remote Tab draws at, and
    /// what fitting it has learned. Its view is placed at the grid's frame
    /// inside `frames[id]`, not at `frames[id]` itself.
    private var observerFits: [UUID: ObserverFit] = [:]

    /// `tab.id` → a remote Tab's last published surface metrics. libghostty
    /// publishes only on a change, and a surface usually has its size before
    /// any `geometry` arrives, so a new fit starts from these.
    private var remoteSurfaceMetrics: [UUID: TerminalGridMetrics] = [:]
    /// Remote Tabs whose last screen is dimmed while they reconnect.
    private var dimmedTabIDs: Set<UUID> = []
    static let remoteDimmedAlpha: CGFloat = 0.5

    /// Every `tab.id` passed to ``releaseTerminalView(forTabID:)``. A
    /// released tab never gets a view or placement again: SwiftUI can
    /// evaluate a closing Pane's ``TerminalPlaceholderView`` once more
    /// after the close, and without this record that evaluation would
    /// create a fresh view and PTY that nothing ever hides or releases
    /// (#0535). Tab ids are fresh `UUID()`s and never reused, so entries
    /// are never removed; growth is one UUID per closed tab.
    private var releasedTabIDs: Set<UUID> = []

    /// Whether `tabID` has been passed to ``releaseTerminalView(forTabID:)``,
    /// i.e. its Tab has closed.
    func isReleased(tabID: UUID) -> Bool { releasedTabIDs.contains(tabID) }

    /// `WindowID` → whether that content window is currently occlusion-visible
    /// (on screen, not minimized, not fully covered by another window, and
    /// not hidden via Cmd-H — see `NSWindow.occlusionState`). Absent entries
    /// are treated as visible, so a window whose occlusion hasn't been
    /// observed yet (or in unit tests, which never install a real
    /// `NSWindowDelegate`) never spuriously suppresses rendering. Driven by
    /// ``setWindowOcclusionVisible(_:forWindowID:)``, called from
    /// `WindowDelegate.windowDidChangeOcclusionState(_:)` in `RootWindowView`.
    private var windowOcclusionVisible: [WindowID: Bool] = [:]

    /// Drains queued libghostty actions (bell, title, desktop notification,
    /// ...) for occluded Tabs that `setSurfaceVisible(false)` would
    /// otherwise silence entirely — see ``OccludedSurfaceTicker`` for why
    /// this exists and why it has to poll. Wired in ``init()``, kept in
    /// sync by ``syncOccludedTicker()`` on every placement/occlusion
    /// change, and started once at app launch via
    /// ``startOccludedSurfaceTicking()``.
    private let occludedSurfaceTicker = OccludedSurfaceTicker()

    /// Creates the `AppTerminalView` backing a newly-registered tab.
    /// Overridable for tests: production always wants a
    /// ``HostedTerminalView``, but tests need to substitute a
    /// subclass of it that records calls to `setSurfaceVisible(_:)` (`open` on
    /// `AppTerminalView`) so the occlusion tests can assert the call
    /// sequence rather than only the derived `TerminalHostStore` bookkeeping.
    public var makeTerminalView: () -> AppTerminalView = { HostedTerminalView(frame: .zero) }

    public init() {
        occludedSurfaceTicker.onTick = { [weak self] id in
            self?.tabRuntime(forTabID: id)?.terminal.controller.tick()
        }
    }

    /// Starts the background tick loop that keeps occluded-but-live Tabs'
    /// queued libghostty actions flowing (#0288). Idempotent — a second
    /// call is a no-op. Call once at app launch
    /// (`BattyAppDelegate.applicationDidFinishLaunching`); never called
    /// from tests, which drive the tick set directly instead.
    public func startOccludedSurfaceTicking() {
        occludedSurfaceTicker.start()
    }

    // MARK: - Per-window host access

    /// Returns the persistent ``TerminalHostView`` for `windowID`, creating
    /// it on first call. The returned instance is the same object for the
    /// window's entire lifetime — ``TerminalHostInstaller`` calls this from
    /// `makeNSView` and returns it directly (Pattern 3).
    func hostView(forWindowID windowID: WindowID) -> TerminalHostView {
        if let existing = hosts[windowID] {
            return existing
        }
        let host = TerminalHostView(frame: .zero)
        host.windowID = windowID
        hosts[windowID] = host
        logger.debug("created host for window \(windowID.value, privacy: .public); total hosts=\(self.hosts.count, privacy: .public)")
        return host
    }

    /// Release the host for `windowID` if and only if no terminal views
    /// belonging to that window remain registered. Called by the window-close
    /// path **after** every tab in the window has gone through
    /// ``releaseTerminalView(forTabID:)``.
    ///
    /// If tabs are still present (teardown gating: the precondition was not
    /// met) the host is left in place and a warning is logged.
    func releaseHost(forWindowID windowID: WindowID) {
        let orphans = tabWindowMap.filter { $0.value == windowID }
        guard orphans.isEmpty else {
            logger.warning("releaseHost window=\(windowID.value, privacy: .public): \(orphans.count, privacy: .public) tab(s) still registered; host kept")
            return
        }
        guard hosts[windowID] != nil else { return }
        hosts.removeValue(forKey: windowID)
        windowOcclusionVisible.removeValue(forKey: windowID)
        logger.debug("released host for window \(windowID.value, privacy: .public); total hosts=\(self.hosts.count, privacy: .public)")
    }

    // MARK: - Terminal view lifecycle

    /// Vend the long-lived `AppTerminalView` for a tab within `windowID`,
    /// creating one on first request, unless the tab has been released
    /// (then it returns `nil` and creates nothing). The view is added to the window's
    /// host with `isHidden = true` so it's part of the window's view
    /// hierarchy from the moment it exists. libghostty's surface (PTY +
    /// scrollback) starts once the view has a window *and* a non-zero size;
    /// the view is created at `.zero`, so it starts when
    /// ``startTerminal(for:windowID:seed:)`` seeds its size or a shown Tab's
    /// placeholder reports its first frame.
    ///
    /// Two callers create views: ``startTerminal(for:windowID:seed:)``, from
    /// the action that creates a Tab, when the window's host is on screen;
    /// and `TerminalPlaceholderView`, the fallback for every other Tab
    /// (Tabs that exist before the window's host is on screen).
    ///
    /// After creation, the view's `windowID` association is permanently
    /// locked. Calling this again for the same tab in a *different*
    /// `windowID` is a programmer error (cross-window reparenting is
    /// forbidden; see `view-hierarchy.md` §4).
    @discardableResult
    public func terminalView(for tab: TabRuntime, windowID: WindowID) -> AppTerminalView? {
        if let existing = terminalViews[tab.id] {
            // Cross-window reparent guard: the view must already belong to
            // the expected window. A mismatch means the caller is wrong.
            if let registered = tabWindowMap[tab.id], registered != windowID {
                logger.error("terminalView(for:windowID:) tab=\(tab.id, privacy: .public) already registered in window \(registered.value, privacy: .public); ignoring windowID=\(windowID.value, privacy: .public)")
            }
            return existing
        }
        if releasedTabIDs.contains(tab.id) {
            logger.notice("refused terminal view for released tab \(tab.id, privacy: .public) in window \(windowID.value, privacy: .public): tab was closed; not re-creating (#0535)")
            return nil
        }
        let host = hostView(forWindowID: windowID)
        let view = makeTerminalView()
        // AppKit hands a drag to the deepest registered view; leave file drops
        // to TerminalHostView, which routes them to the Tab under the pointer.
        view.unregisterDraggedTypes()
        view.delegate = tab.terminalDelegate
        view.controller = tab.terminal.controller
        view.configuration = tab.terminal.configuration
        view.isHidden = true
        view.autoresizingMask = []
        // Off, and the view holds no constraints, so it stays out of the
        // window's constraint engine. `reportFrame` writes this view's frame
        // and may unhide it from SwiftUI's layout pass; with autoresizing-mask
        // constraints each write would mark the window as needing another
        // update-constraints pass (#0601).
        view.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(view)
        terminalViews[tab.id] = view
        tabWindowMap[tab.id] = windowID
        tabRuntimes[tab.id] = WeakTabRuntime(tab)
        if let bridge = tab.hostBridge { registerHostBridge(bridge, forTabID: tab.id) }
        if let bridge = tab.remoteBridge { registerHostBridge(bridge, remote: tab.remote, forTabID: tab.id) }
        tab.terminalNSView = view
        if dimmedTabIDs.contains(tab.id) { view.alphaValue = Self.remoteDimmedAlpha }
        logger.debug("created terminal view for tab \(tab.id, privacy: .public) in window \(windowID.value, privacy: .public); host has \(self.terminalViews.count, privacy: .public) view(s)")
        return view
    }

    /// The size given to a terminal view that has never been sized when
    /// ``startTerminal(for:windowID:seed:)`` has no recorded frame and no
    /// host bounds to derive one from.
    static let fallbackSeedSize = CGSize(width: 800, height: 600)

    /// Starts `tab`'s terminal in the action that created the Tab, without
    /// waiting for SwiftUI. libghostty creates the surface (and with it the
    /// PTY and any `--command`) only once the view has a window *and* a
    /// non-zero size, and only the placeholder's ``reportFrame(_:forTabID:)``
    /// for a shown Tab ever sizes a view, so without this a Tab that isn't
    /// shown (a background Session, `tab new --background`, a hidden Pane)
    /// would not start until it is first shown.
    ///
    /// Creates the view as ``terminalView(for:windowID:)`` does and gives a
    /// never-sized view a seed size from `seed`. It records no frame and
    /// reveals nothing: a shown Tab is still revealed at its placeholder's
    /// first reported frame, and a Tab that isn't shown keeps the seed size
    /// until it is shown. Does nothing when `windowID`'s host is not in a
    /// window yet (launch, windowless tests); the placeholder creates the
    /// view then, as before.
    ///
    /// Called only from model actions (`SplitTree`'s splits and
    /// `PaneRuntime.addTab`, through `SplitTree.terminalStarter`), never
    /// from a view, so the `addSubview` and the frame write happen outside
    /// SwiftUI's update and layout passes.
    public func startTerminal(for tab: TabRuntime, windowID: WindowID, seed: TerminalSeedSource) {
        guard !releasedTabIDs.contains(tab.id), hosts[windowID]?.window != nil,
              let view = terminalView(for: tab, windowID: windowID) else { return }
        guard view.frame.size == .zero else { return }
        let size = seedSize(seed, windowID: windowID)
        view.setFrameSize(size)
        applySurfaceVisibility(forTabID: tab.id, view: view, caller: "startTerminal")
        syncOccludedTicker()
        logger.info("started terminal for tab \(tab.id, privacy: .public) in window \(windowID.value, privacy: .public) seed=\(Int(size.width), privacy: .public)x\(Int(size.height), privacy: .public) shown=\(self.shownTabIDs.contains(tab.id), privacy: .public)")
    }

    /// The size ``startTerminal(for:windowID:seed:)`` gives a never-sized
    /// view: half the split source's reported frame along the split axis
    /// (`.horizontal` lays Panes side by side), a column's share of its source's, or a sibling Tab's reported
    /// size, else the host's bounds, else ``fallbackSeedSize``.
    func seedSize(_ seed: TerminalSeedSource, windowID: WindowID) -> CGSize {
        var size: CGSize?
        switch seed {
        case .split(let sourceTabID, let direction):
            if let frame = frames[sourceTabID], !frame.isEmpty {
                size = direction == .horizontal
                    ? CGSize(width: frame.width / 2, height: frame.height)
                    : CGSize(width: frame.width, height: frame.height / 2)
            }
        case .column(let sourceTabID, let count):
            if let frame = frames[sourceTabID], !frame.isEmpty {
                size = CGSize(width: frame.width / 2, height: frame.height / CGFloat(max(1, count)))
            }
        case .sibling(let tabID):
            if let frame = frames[tabID], !frame.isEmpty {
                size = frame.size
            }
        case .none:
            break
        }
        if size == nil, let bounds = hosts[windowID]?.bounds, !bounds.isEmpty {
            size = bounds.size
        }
        let resolved = size ?? Self.fallbackSeedSize
        return CGSize(width: max(1, resolved.width.rounded(.down)), height: max(1, resolved.height.rounded(.down)))
    }

    /// Look up the `tab.id` whose `AppTerminalView` is `view`. Returns
    /// `nil` if the view isn't currently registered (e.g. the tab was
    /// closed in the same runloop turn). Used by ``TerminalHostView`` to
    /// resolve which terminal a drop landed on.
    public func tabID(for view: AppTerminalView) -> UUID? {
        for (id, registered) in terminalViews where registered === view {
            return id
        }
        return nil
    }

    /// ``TabRuntime/foregroundPID`` of the Tab that owns `view`; what
    /// libghostty says for a view without a Tab.
    func foregroundPID(of view: AppTerminalView) -> pid_t? {
        guard let id = tabID(for: view), let tab = tabRuntime(forTabID: id) else { return view.foregroundPid }
        return tab.foregroundPID
    }

    /// Called when a Tab with a host bridge is made, so closing it reaches
    /// the helper even if it never gets a view.
    func registerHostBridge(_ bridge: any TabTerminalBridge, remote: RemoteTabModel? = nil, forTabID id: UUID) {
        hostBridges = hostBridges.filter { $0.value.bridge != nil }
        hostBridges[id] = WeakHostBridge(bridge: bridge, remote: remote)
    }

    /// The `TabRuntime` whose terminal is tracked under `id`, or `nil` if
    /// the runtime has been deallocated. Held weakly inside the store —
    /// callers should not assume the returned reference will outlive the
    /// current main-actor turn.
    public func tabRuntime(forTabID id: UUID) -> TabRuntime? {
        tabRuntimes[id]?.runtime
    }

    /// True iff a terminal view has already been created for this tab.
    /// Used by tests; production code goes through `terminalView(for:windowID:)`.
    func hasTerminalView(forTabID id: UUID) -> Bool {
        terminalViews[id] != nil
    }

    /// Every live `(tab.id, AppTerminalView)` pair, visible or hidden.
    /// Diagnostic-only accessor for ``TerminalMetalMetricsLogger`` (#0294)
    /// — real lookups should go through ``tabID(for:)`` /
    /// ``tabRuntime(forTabID:)`` instead.
    func debugAllTerminalViews() -> [(UUID, AppTerminalView)] {
        terminalViews.map { ($0.key, $0.value) }
    }

    /// The number of live Terminal Sessions across every window — one per
    /// registered `AppTerminalView`, visible or hidden in a background Tab.
    /// Used by the footprint warning to state how many are open alongside
    /// the memory number, so the user has something actionable to close.
    public var terminalSessionCount: Int {
        terminalViews.count
    }

    /// The recorded frame and shown state for `id`, or `nil` when neither is
    /// recorded. Used by unit tests; the frame is `.zero` when only the shown
    /// state is recorded.
    func placement(forTabID id: UUID) -> Placement? {
        let frame = frames[id]
        let shown = shownTabIDs.contains(id)
        guard frame != nil || shown else { return nil }
        return Placement(frame: frame ?? .zero, isVisible: shown)
    }

    /// Whether the actions last marked `id`'s terminal as shown.
    func isTabShown(_ id: UUID) -> Bool {
        shownTabIDs.contains(id)
    }

    /// The last frame `id`'s placeholder reported, or `nil` when none is
    /// recorded. Used by tests.
    func reportedFrame(forTabID id: UUID) -> CGRect? {
        frames[id]
    }

    private var releaseObservers: [UUID: (tabID: UUID, handler: () -> Void)] = [:]

    /// Runs `handler` when ``releaseTerminalView(forTabID:)`` is called for
    /// `tabID`, the one path every way of closing a Tab goes through.
    @discardableResult
    public func addReleaseObserver(forTabID tabID: UUID, _ handler: @escaping () -> Void) -> UUID {
        let token = UUID()
        releaseObservers[token] = (tabID, handler)
        return token
    }

    public func removeReleaseObserver(_ token: UUID) {
        releaseObservers.removeValue(forKey: token)
    }

    /// Remove and release the terminal view for `tabID`. Called only when
    /// the tab is being closed for real — directly by every close path
    /// (`PaneRuntime.removeTab`, `PaneRuntime.closeOtherTabs`,
    /// `WindowRuntime.closePane`, `WindowRuntime.removeSession`,
    /// `RootWindowView`'s window-close cascade) so this is the single
    /// choke point for surface teardown.
    ///
    /// **Forces `ghostty_surface_free` synchronously (#0289).**
    /// `TerminalSurfaceCoordinator` — the type that actually owns
    /// `ghostty_surface_free` — is `internal` to `GhosttyTerminal`, so
    /// Batty can't call its `freeSurface()` directly. But
    /// `AppTerminalView.controller` (the property this store already
    /// uses to attach a view to its tab's `TerminalController`) is
    /// `open`, and its setter forwards to the coordinator's `controller`,
    /// whose `didSet` tears the surface down (`surface?.free()`, i.e.
    /// `ghostty_surface_free`) *before* checking whether the new value is
    /// non-nil. Setting it to `nil` here is therefore a real, synchronous
    /// teardown call, not a hint — this is the deterministic free the
    /// issue asks for, not a proxy for one. It's safe to call
    /// unconditionally: `TerminalSurface.free()` guards on `hasBeenFreed`,
    /// so a tab whose surface was never created (or already freed) is a
    /// no-op. The PTY dies as part of this same call — it belongs to the
    /// surface, not the ghostty app.
    ///
    /// **This does not free the ghostty app.** `TabRuntime.terminal` (a
    /// `TerminalViewState`) holds its own strong reference to the same
    /// `TerminalController` — independent of the view — and
    /// `TerminalController.deinit` is what calls `ghostty_app_free`,
    /// gated on `TabRuntime` itself deallocating. Batty creates one
    /// `ghostty_app_t` per Tab, owning its own glyph-atlas cache
    /// (`issues/0285/investigation-source.md`), so a SwiftUI reference
    /// that outlives this call (`TerminalPlaceholderView.tab`, a stuck
    /// rename sheet) still defers that free — same as before #0289, and
    /// out of this method's reach; #0287 is where a shared-controller
    /// design would close that gap. `terminalNSView` is still nil'd here
    /// for reference hygiene (no stale reads of a torn-down view through
    /// `TabRuntime`), not because it's what frees anything now.
    /// `verifyReferenceHygiene` below reports on both objects' lifetimes
    /// as a diagnostic, after the surface free above has already
    /// happened.
    ///
    /// Idempotent for the view: a tab whose view was never created, or one
    /// already released, frees nothing (the guard returns before touching
    /// it). Release observers still run on every call, a repeat included.
    /// A #0696 host bridge is closed (or detached while quitting) before
    /// that guard, so a Tab that never had a view still ends its Terminal
    /// Session in the helper.
    public func releaseTerminalView(forTabID id: UUID) {
        for (_, observer) in releaseObservers where observer.tabID == id {
            observer.handler()
        }
        releasedTabIDs.insert(id)
        // Before the early return: a Tab whose view was never created can
        // still have been marked shown (or, in tests, given a frame).
        shownTabIDs.remove(id)
        frames.removeValue(forKey: id)
        frameArrangements.removeValue(forKey: id)
        observerFits.removeValue(forKey: id)
        remoteSurfaceMetrics.removeValue(forKey: id)
        dimmedTabIDs.remove(id)
        let registered = hostBridges.removeValue(forKey: id)
        // Before the bridge closes, so a waiting program still gets its answer.
        registered?.remote?.cancelLinkChecks()
        if let bridge = registered?.bridge {
            if HostTerminalLifecycle.isTerminating {
                bridge.detach()
            } else {
                bridge.close()
            }
        }
        guard let view = terminalViews.removeValue(forKey: id) else {
            logger.debug("releaseTerminalView tab=\(id, privacy: .public): no view registered (already released, or never created)")
            return
        }
        let tab = tabRuntimes.removeValue(forKey: id)?.runtime
        tabWindowMap.removeValue(forKey: id)
        tab?.terminalDelegate.denyHeldClipboardRequests()
        view.controller = nil
        view.removeFromSuperview()
        tab?.terminalNSView = nil
        syncOccludedTicker()
        logger.debug("released terminal view for tab \(id, privacy: .public): surface and PTY freed synchronously; host has \(self.terminalViews.count, privacy: .public) view(s) remaining")
        Self.verifyReferenceHygiene(view: view, tab: tab, tabID: id)
    }

    /// Diagnostic-only follow-up to ``releaseTerminalView(forTabID:)``.
    /// Nothing here gates or affects teardown — the surface and PTY are
    /// already gone by the time this runs, forced synchronously above.
    ///
    /// - The `AppTerminalView` probe is reference hygiene, not a teardown
    ///   signal: since `view.controller = nil` already ran, nothing
    ///   further depends on when (or whether) the view itself
    ///   deallocates.
    /// - The `TabRuntime` probe is the one that says something real: it's
    ///   what still owns `TerminalController` (the per-Tab `ghostty_app_t`
    ///   and its glyph atlas) after this call. A hit here shortly after
    ///   close is *expected*, not a bug — SwiftUI is documented to keep a
    ///   just-closed tab's `TabRuntime` alive for a render pass or two
    ///   (`TerminalPlaceholderView`, `PaneView`, a rename sheet), so this
    ///   checks after a half-second delay (several render passes, not
    ///   one runloop turn) and logs at `.notice`, not `.warning`, even
    ///   then — nothing here has enough information to distinguish
    ///   "still draining" from "actually stuck" off a single sample.
    ///   Repeated notices across *multiple, unrelated* tab closes is the
    ///   real signal to chase, not one line on one close.
    ///
    /// `weak` probes are required rather than checking inside
    /// `releaseTerminalView` itself: Swift's debug-build ARC keeps a
    /// local `let`/parameter alive until its *lexical* scope ends, so a
    /// same-function check would still see a live reference regardless
    /// of what's actually true. The delay also clears AppKit's
    /// autorelease pool, which briefly holds an extra reference to any
    /// layer-backed `NSView` as a side effect of `wantsLayer = true`
    /// (`AppTerminalView.commonInit`) — the same mechanism
    /// `StableTerminalSurfaceTests`'s explicit `autoreleasepool` works
    /// around in the synchronous unit-test harness, where nothing drains
    /// a pool between statements the way a live run loop does.
    private static func verifyReferenceHygiene(view: AppTerminalView, tab: TabRuntime?, tabID: UUID) {
        weak let viewProbe = view
        weak let tabProbe = tab
        let hadTabRuntime = tab != nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            if viewProbe != nil {
                logger.debug("AppTerminalView for tab \(tabID, privacy: .public) still referenced 0.5s after release — surface and PTY were already freed synchronously; this only affects when the NSView itself deallocates")
            }
            guard hadTabRuntime else { return }
            if tabProbe != nil {
                logger.notice("TabRuntime for tab \(tabID, privacy: .public) still referenced 0.5s after release — expected to clear shortly on its own (a rename sheet or SwiftUI placeholder can hold it briefly); repeated notices across unrelated tab closes would mean something is leaking a TabRuntime reference and keeping its ghostty app + glyph atlas alive")
            }
        }
    }

    // MARK: - Placement updates (per-window scoped)

    /// The single source of truth for whether a Tab's surface should be
    /// rendering: it takes Tab/Pane visibility and window occlusion, so
    /// every call site (``reportFrame(_:forTabID:)``,
    /// ``setTabShown(_:forTabID:)``, ``updatePlacements(_:forWindowID:)``,
    /// ``setWindowOcclusionVisible(_:forWindowID:)``, and
    /// ``syncOccludedTicker()``) computes the exact same answer from the
    /// exact same two inputs.
    ///
    /// Every call site passes `!view.isHidden` as `placementVisible`, not
    /// `shownTabIDs` membership: a shown Tab whose placeholder has not
    /// reported a frame yet is still hidden and must not render.
    static func effectiveSurfaceVisible(placementVisible: Bool, windowVisible: Bool) -> Bool {
        placementVisible && windowVisible
    }

    /// Records the frame `id`'s placeholder reported, in the host's
    /// coordinate space. **Only `TerminalPlaceholderView` calls this**, from
    /// `onGeometryChange`, so it runs inside SwiftUI's layout pass. It moves
    /// a shown Tab's view and reveals it on its first frame (first mount, or
    /// the remount after `showPane`), but it never hides a view: hiding the
    /// window's first responder changes the first responder, which must not
    /// happen inside layout (#0605). Unhiding never changes the first
    /// responder, and since #0601 neither write dirties constraints.
    ///
    /// A Tab that is not shown only has its frame recorded; its hidden view
    /// is not moved, so a window resize doesn't resize background PTYs. Every
    /// report still re-applies the view's effective surface visibility and
    /// the occluded tick set, so a background Tab's freshly created view is
    /// told it is not visible (a surface defaults to visible).
    ///
    /// `arrangement` is the `SplitTree.arrangement` the placeholder was made
    /// with. SwiftUI lays a replaced placeholder out once more, and keeps it
    /// while the change is animated, so it goes on reporting; an earlier
    /// number than the last one is ignored (#1319). A Tab never changes its
    /// `SplitTree`.
    public func reportFrame(_ frame: CGRect, forTabID id: UUID, arrangement: Int) {
        guard !releasedTabIDs.contains(id), takesReport(of: arrangement, forTabID: id) else { return }
        recordFrame(frame, forTabID: id)
        guard let view = terminalViews[id] else { return }
        applySurfaceVisibility(forTabID: id, view: view, caller: "reportFrame")
        syncOccludedTicker()
    }

    /// Marks whether `id`'s terminal is shown: its Session is the window's
    /// selected Session, its Pane is not hidden, and it is its Pane's active
    /// Tab. **Only the actions that change one of those facts call this**,
    /// synchronously in the event that changed the model (`PaneRuntime`'s
    /// `activeTabID` observer, `WindowRuntime`'s selection, `hidePane` and
    /// `showPane`, `SplitTree`'s new-Pane adoption), never SwiftUI. So
    /// hiding the view, and the first-responder change that comes with it,
    /// happen outside layout (#0605).
    ///
    /// Showing reveals the view at once when its placeholder has already
    /// reported a frame; otherwise ``reportFrame(_:forTabID:)`` reveals it.
    /// Idempotent: no change in membership is a no-op. The surface visibility
    /// pass runs only when the view's `isHidden` changed; a view that stays
    /// hidden gets it from its placeholder's ``reportFrame(_:forTabID:)``.
    public func setTabShown(_ shown: Bool, forTabID id: UUID) {
        guard !releasedTabIDs.contains(id), recordShown(shown, forTabID: id),
              let view = terminalViews[id] else { return }
        applySurfaceVisibility(forTabID: id, view: view, caller: "setTabShown")
        syncOccludedTicker()
    }

    /// The frame half of ``reportFrame(_:forTabID:)``, without the surface
    /// visibility pass. Never hides a view.
    private func recordFrame(_ frame: CGRect, forTabID id: UUID) {
        frames[id] = frame
        guard shownTabIDs.contains(id), let view = terminalViews[id] else { return }
        let placed = placedFrame(frame, forTabID: id, view: view)
        if view.frame != placed {
            view.frame = placed
        }
        if observerFits[id] != nil { updateHairline(view, paneRect: frame, forTabID: id) }
        if view.isHidden {
            view.isHidden = false
        }
    }

    /// The shown half of ``setTabShown(_:forTabID:)``, without the surface
    /// visibility pass. Returns whether the view's `isHidden` changed.
    private func recordShown(_ shown: Bool, forTabID id: UUID) -> Bool {
        guard shownTabIDs.contains(id) != shown else { return false }
        if shown {
            shownTabIDs.insert(id)
        } else {
            shownTabIDs.remove(id)
        }
        (hostBridges[id]?.bridge as? RemoteTerminalBridge)?.setOnScreen(shown)
        guard let view = terminalViews[id] else { return false }
        if shown {
            guard let frame = frames[id] else { return false }
            let placed = placedFrame(frame, forTabID: id, view: view)
            if view.frame != placed {
                view.frame = placed
            }
            guard view.isHidden else { return false }
            view.isHidden = false
            return true
        }
        guard !view.isHidden else { return false }
        resignFirstResponderIfHosting(view)
        view.isHidden = true
        return true
    }

    /// Moves "shown" from a Pane's outgoing active Tab to its incoming one. A
    /// Tab switch never changes whether the Pane is on screen, so the
    /// incoming Tab inherits the outgoing Tab's state.
    public func moveShown(from oldID: UUID, to newID: UUID) {
        let wasShown = shownTabIDs.contains(oldID)
        setTabShown(false, forTabID: oldID)
        setTabShown(wasShown, forTabID: newID)
    }

    /// Drops `id`'s recorded frame. For a placeholder that unmounts while its
    /// Tab can be shown again (`hidePane`): the reveal then waits for the
    /// remounted placeholder's first frame instead of flashing at a stale one.
    /// The leaving placeholder is from before `arrangement`, the number of the
    /// change that hides it, so it can't bring the frame back.
    public func forgetFrame(forTabID id: UUID, arrangement: Int) {
        frames.removeValue(forKey: id)
        frameArrangements[id] = max(arrangement, frameArrangements[id] ?? 0)
    }

    /// False for an earlier `arrangement` than the last one seen for `id`.
    /// Remembers a later one.
    private func takesReport(of arrangement: Int, forTabID id: UUID) -> Bool {
        let last = frameArrangements[id] ?? 0
        if arrangement > last { frameArrangements[id] = arrangement }
        return arrangement >= last
    }

    /// Resigns `view` (or a subview of it) as its window's first responder,
    /// making the window the first responder. AppKit would otherwise pick the
    /// next valid key view when the view is hidden, which can be another
    /// visible terminal. This only resigns; `TerminalSurfaceFocuser` is what
    /// promotes the incoming terminal. Reached only through
    /// ``setTabShown(_:forTabID:)``, which runs in actions, and the test
    /// reconcile ``updatePlacements(_:forWindowID:)``; never from layout.
    private func resignFirstResponderIfHosting(_ view: AppTerminalView) {
        guard let window = view.window,
              let responder = window.firstResponder as? NSView,
              responder === view || responder.isDescendant(of: view) else { return }
        window.makeFirstResponder(nil)
    }

    /// `windowID`'s window when one of its terminals is the first responder.
    /// Creates no host.
    func windowWithTerminalAsFirstResponder(_ windowID: WindowID) -> NSWindow? {
        guard let host = hosts[windowID], let window = host.window,
              let responder = window.firstResponder as? NSView,
              responder.isDescendant(of: host) else { return nil }
        return window
    }

    private func applySurfaceVisibility(forTabID id: UUID, view: AppTerminalView, caller: StaticString) {
        let windowVisible = tabWindowMap[id].flatMap { windowOcclusionVisible[$0] } ?? true
        let effective = Self.effectiveSurfaceVisible(placementVisible: !view.isHidden, windowVisible: windowVisible)
        logger.debug("occlusionApply[\(String(describing: caller), privacy: .public)] tab=\(id, privacy: .public) isHidden=\(view.isHidden, privacy: .public) windowVisible=\(windowVisible, privacy: .public) effective=\(effective, privacy: .public)")
        view.setSurfaceVisible(effective)
    }

    /// Test reconcile of every terminal view in `windowID`'s host against a
    /// whole placement map: each listed tab's shown state and frame are set
    /// as ``setTabShown(_:forTabID:)`` and ``reportFrame(_:forTabID:)`` would
    /// set them, and this window's tabs absent from the map are marked not
    /// shown. Tabs owned by other windows are untouched. No production
    /// caller.
    func updatePlacements(_ newPlacements: [UUID: Placement], forWindowID windowID: WindowID) {
        for (id, placement) in newPlacements where !releasedTabIDs.contains(id) {
            _ = recordShown(placement.isVisible, forTabID: id)
            recordFrame(placement.frame, forTabID: id)
        }
        for id in terminalViews.keys where tabWindowMap[id] == windowID && newPlacements[id] == nil {
            _ = recordShown(false, forTabID: id)
        }
        let windowVisible = windowOcclusionVisible[windowID] ?? true
        for (id, view) in terminalViews where tabWindowMap[id] == windowID {
            let effective = Self.effectiveSurfaceVisible(placementVisible: !view.isHidden, windowVisible: windowVisible)
            view.setSurfaceVisible(effective)
        }
        syncOccludedTicker()
    }

    // MARK: - Observer grid (#0845)

    /// What the host store knows about fitting one observer Tab's grid.
    struct ObserverFit {
        var grid: TerminalGrid
        /// The surface's last published metrics; nil until the first.
        var metrics: TerminalGridMetrics?
        /// The Tab's own font, captured before fitting changed it.
        var baseFont: Float?
        /// The font fitting last set; nil while it hasn't changed it.
        var appliedFont: Float?
        /// A font seen not to fit `ceilingPane`'s size, so growing stops below it.
        var ceiling: Float?
        var ceilingPane: CGSize?
        /// The cell size when fitting last set the font: metrics still
        /// showing it may predate the change, so they can't set `ceiling`.
        var cellAtFontChange: CGSize?
    }

    /// How the store changes an observer's font. A test seam; production
    /// always uses Ghostty's `set_font_size` binding action.
    var observerFontSetter: (AppTerminalView, Float) -> Void = { view, size in
        view.performBindingAction("set_font_size:\(size)")
    }

    /// Reads an observer's current font. A test seam for `fontSize`.
    var observerFontReader: (AppTerminalView) -> Float? = { $0.fontSize }

    /// Called when an observer's surface won't come closer to its grid, so
    /// a replay held for the grid is drawn. A test seam.
    var observerLayoutSettled: (UUID) -> Void = { id in
        TerminalHostStore.shared.tabRuntime(forTabID: id)?.remoteBridge?.observerLayoutSettled()
    }

    func observerFit(forTabID id: UUID) -> ObserverFit? { observerFits[id] }

    /// The frame `id`'s view goes at for the placeholder's `paneRect`: the
    /// observed grid's frame once the surface's cell size is known, else
    /// the rect itself.
    private func placedFrame(_ paneRect: CGRect, forTabID id: UUID, view: AppTerminalView) -> CGRect {
        guard let fit = observerFits[id], let metrics = fit.metrics, metrics.cellWidthPixels > 0, metrics.cellHeightPixels > 0 else { return paneRect }
        return ObserverGridLayout.frame(in: paneRect, grid: fit.grid, cellPixels: Self.cellPixels(metrics), scale: Self.scale(of: view))
    }

    private static func cellPixels(_ metrics: TerminalGridMetrics) -> CGSize {
        CGSize(width: CGFloat(metrics.cellWidthPixels), height: CGFloat(metrics.cellHeightPixels))
    }

    private static func scale(of view: AppTerminalView) -> CGFloat {
        view.window?.backingScaleFactor ?? 1
    }

    /// A hairline at the grid's edge while it leaves some of the Pane
    /// uncovered. A layer border draws above the Metal contents, inside the
    /// view's padding, and takes no subview or hit testing.
    private func updateHairline(_ view: AppTerminalView, paneRect: CGRect?, forTabID id: UUID) {
        guard let layer = view.layer else { return }
        let letterboxed = observerFits[id] != nil && paneRect.map { ObserverGridLayout.isLetterboxed(frame: view.frame, paneRect: $0) } == true
        let width = letterboxed ? 1 / Self.scale(of: view) : 0
        if layer.borderWidth != width { layer.borderWidth = width }
        if letterboxed {
            var color: CGColor?
            view.effectiveAppearance.performAsCurrentDrawingAppearance { color = NSColor.separatorColor.cgColor }
            layer.borderColor = color
        }
    }

    /// Puts `id`'s view where its fit says: a shown view at its placed
    /// frame, a hidden one only resized (it reveals nothing, like the seed
    /// size), and a view never sized not at all.
    private func applyObserverPlacement(forTabID id: UUID) {
        guard let view = terminalViews[id] else { return }
        guard let paneRect = frames[id] else {
            updateHairline(view, paneRect: nil, forTabID: id)
            return
        }
        let placed = placedFrame(paneRect, forTabID: id, view: view)
        if shownTabIDs.contains(id) {
            if view.frame != placed { view.frame = placed }
        } else if view.frame.size != .zero, view.frame.size != placed.size {
            view.setFrameSize(placed.size)
        }
        updateHairline(view, paneRect: paneRect, forTabID: id)
    }

    /// Dims a remote Tab's last screen while it reconnects. AppKit alpha,
    /// not a SwiftUI overlay, so clicks, selection and drops still reach the
    /// surface. Called only from `RemoteTabModel` (a stream event or the
    /// strip's delay), never from a view.
    func setRemoteDimmed(_ dimmed: Bool, forTabID id: UUID) {
        guard !releasedTabIDs.contains(id) else { return }
        if dimmed { dimmedTabIDs.insert(id) } else { dimmedTabIDs.remove(id) }
        let alpha: CGFloat = dimmed ? Self.remoteDimmedAlpha : 1
        if let view = terminalViews[id], view.alphaValue != alpha { view.alphaValue = alpha }
    }

    func isRemoteDimmed(tabID id: UUID) -> Bool { dimmedTabIDs.contains(id) }

    /// The grid an observer remote Tab draws at, or nil when it stops
    /// observing. Called only from `RemoteTabModel.apply` (a stream event),
    /// never from a view. Clearing puts the view back at its Pane's frame
    /// and the Tab's own font back.
    func setObservedGrid(_ grid: TerminalGrid?, forTabID id: UUID) {
        guard !releasedTabIDs.contains(id) else { return }
        guard let grid else {
            guard let fit = observerFits.removeValue(forKey: id) else { return }
            if let view = terminalViews[id], fit.appliedFont != nil, let base = fit.baseFont {
                observerFontSetter(view, base)
            }
            applyObserverPlacement(forTabID: id)
            return
        }
        var fit = observerFits[id] ?? ObserverFit(grid: grid, metrics: remoteSurfaceMetrics[id])
        if fit.grid != grid {
            fit.grid = grid
            fit.ceiling = nil
        }
        observerFits[id] = fit
        applyObserverPlacement(forTabID: id)
        fitObserverFont(forTabID: id)
    }

    /// A remote Tab's surface published new metrics (event-origin, from
    /// libghostty's delegate). Kept for every remote Tab; an observer's view
    /// is re-placed and takes the next font step. Never runs inside
    /// SwiftUI's update or layout.
    func surfaceMetricsChanged(_ metrics: TerminalGridMetrics?, forTabID id: UUID) {
        guard !releasedTabIDs.contains(id), let metrics else { return }
        remoteSurfaceMetrics[id] = metrics
        guard var fit = observerFits[id] else { return }
        fit.metrics = metrics
        observerFits[id] = fit
        applyObserverPlacement(forTabID: id)
        fitObserverFont(forTabID: id)
    }

    /// One font step towards the grid fitting the Pane, or, when none is
    /// left and the surface's grid still isn't the target, tells the bridge
    /// the layout has settled.
    private func fitObserverFont(forTabID id: UUID) {
        guard var fit = observerFits[id], let metrics = fit.metrics, let view = terminalViews[id] else { return }
        let scale = Self.scale(of: view)
        if fit.baseFont == nil { fit.baseFont = observerFontReader(view) }
        let current = fit.appliedFont ?? observerFontReader(view)
        if let paneRect = frames[id], let current, let base = fit.baseFont {
            let cell = Self.cellPixels(metrics)
            let fits = ObserverGridLayout.fits(grid: fit.grid, cellPixels: cell, in: paneRect.size, scale: scale)
            if fit.ceilingPane != paneRect.size {
                fit.ceiling = nil
                fit.ceilingPane = paneRect.size
            }
            if !fits, fit.appliedFont == current, fit.cellAtFontChange != cell {
                fit.ceiling = min(fit.ceiling ?? current, current)
            }
            if let next = ObserverGridLayout.nextFontSize(current: current, base: base, ceiling: fit.ceiling, grid: fit.grid, cellPixels: cell, available: paneRect.size, scale: scale), next != current {
                fit.appliedFont = next
                fit.cellAtFontChange = cell
                observerFits[id] = fit
                observerFontSetter(view, next)
                return
            }
        }
        observerFits[id] = fit
        let gridMatches = metrics.columns == fit.grid.columns && metrics.rows == fit.grid.rows
        let sizedForFrame = abs(CGFloat(metrics.widthPixels) - view.frame.width * scale) <= 1
            && abs(CGFloat(metrics.heightPixels) - view.frame.height * scale) <= 1
        // A view with no frame yet (a background Tab) hasn't been placed,
        // so it can still come closer; the bridge's fallback covers it.
        if !gridMatches, sizedForFrame, frames[id] != nil { observerLayoutSettled(id) }
    }

    // MARK: - Window occlusion (#0288)

    /// Updates `windowID`'s occlusion-visibility and re-applies the effective
    /// surface visibility (`!view.isHidden && windowVisible`) to every tab
    /// currently registered in that window's host. Called from
    /// `WindowDelegate.windowDidChangeOcclusionState(_:)` in `RootWindowView`
    /// on `NSWindow.didChangeOcclusionStateNotification` — covers full
    /// occlusion by another window, minimization, and Cmd-H app hide, none
    /// of which flip any Tab/Pane's own `isHidden`/placement state.
    ///
    /// Re-deriving from each view's own `isHidden` (rather than blindly
    /// setting every surface visible again, or trusting `shownTabIDs` — see
    /// `effectiveSurfaceVisible`'s doc comment for why not the latter) is
    /// the guard against un-hiding background tabs when the
    /// window returns: a tab that was already occluded by pane/tab
    /// visibility stays occluded; only tabs whose view is actually shown
    /// resume rendering.
    ///
    /// No-op when `visible` matches the currently tracked state, so repeated
    /// or redundant notifications (SwiftUI churn re-driving the same window)
    /// don't re-walk every terminal view in the window.
    public func setWindowOcclusionVisible(_ visible: Bool, forWindowID windowID: WindowID) {
        guard windowOcclusionVisible[windowID] != visible else { return }
        windowOcclusionVisible[windowID] = visible
        for (id, view) in terminalViews where tabWindowMap[id] == windowID {
            let effective = Self.effectiveSurfaceVisible(placementVisible: !view.isHidden, windowVisible: visible)
            logger.debug("occlusionApply[setWindowOcclusionVisible] tab=\(id, privacy: .public) isHidden=\(view.isHidden, privacy: .public) windowVisible=\(visible, privacy: .public) effective=\(effective, privacy: .public)")
            view.setSurfaceVisible(effective)
        }
        logger.debug("window occlusion changed window=\(windowID.value, privacy: .public) visible=\(visible, privacy: .public)")
        syncOccludedTicker()
    }

    /// The tracked occlusion-visibility for `windowID`, defaulting to `true`
    /// when unobserved. Used by tests; production code has no reason to read
    /// this back — occlusion only flows one way, into `setSurfaceVisible`.
    func isWindowOcclusionVisible(forWindowID windowID: WindowID) -> Bool {
        windowOcclusionVisible[windowID] ?? true
    }

    // MARK: - Occluded-surface ticking (#0288)

    /// Recomputes which tab ids belong in the background tick set and hands
    /// the result to ``occludedSurfaceTicker``. A tab qualifies when its
    /// effective surface visibility
    /// (``effectiveSurfaceVisible(placementVisible:windowVisible:)``) is
    /// `false` — a Tab that's on screen is already ticking itself through
    /// the normal wakeup path.
    ///
    /// Deliberately does **not** filter on whether the tab's libghostty
    /// surface has attached yet. An earlier version did (`hasLiveSurface`),
    /// which went stale: none of the call sites below re-run when a
    /// surface attaches asynchronously after `terminalView(for:windowID:)`
    /// creates the view (`viewDidMoveToWindow` → `layout()` →
    /// `rebuildIfReady()`), so a Tab mounting into an already-occluded
    /// window stayed occluded-with-a-live-surface but untracked — exactly
    /// the bell suppression this ticker exists to prevent. Every Tab has a
    /// real `ghostty_app_t` from construction
    /// (`TerminalController.init` → `createApp()`), and
    /// `TerminalController.tick()` opens with `guard let app else { return }`
    /// — so ticking a Tab whose surface hasn't attached yet just drains an
    /// empty mailbox, which is cheaper than the staleness bug was.
    ///
    /// Called at the end of every method that can change the two inputs
    /// (view visibility, window occlusion) or the view set itself:
    /// ``startTerminal(for:windowID:seed:)``, ``reportFrame(_:forTabID:)``,
    /// ``setTabShown(_:forTabID:)``, ``updatePlacements(_:forWindowID:)``,
    /// ``setWindowOcclusionVisible(_:forWindowID:)``, and
    /// ``releaseTerminalView(forTabID:)`` (so a closed tab's id drops out
    /// immediately rather than lingering until the next unrelated update).
    /// O(live terminal views) per call — cheap at the Tab counts this app
    /// deals with, and simpler to keep correct than incrementally patching
    /// a running set from every different call site's own delta.
    private func syncOccludedTicker() {
        var targets: Set<UUID> = []
        for (id, view) in terminalViews {
            let windowVisible = tabWindowMap[id].flatMap { windowOcclusionVisible[$0] } ?? true
            guard !Self.effectiveSurfaceVisible(placementVisible: !view.isHidden, windowVisible: windowVisible) else { continue }
            targets.insert(id)
        }
        occludedSurfaceTicker.setTargets(targets)
    }

    /// The tab ids currently scheduled for background ticking. Used by
    /// tests; production code never reads this back.
    func occludedTickTargets() -> Set<UUID> {
        occludedSurfaceTicker.targets
    }

    /// Synchronously fires one tick cycle against the current occluded-tick
    /// set, bypassing the real interval. Used by tests to verify tick
    /// delivery without starting (or waiting on) the background loop.
    func fireOccludedTickForTesting() {
        occludedSurfaceTicker.tickOnce()
    }

    /// Replaces the per-tick handler wired in ``init()``. Production always
    /// resolves the tab's real `TerminalController` and calls `tick()` on
    /// it, which has no observable effect on a surfaceless controller in a
    /// unit test — tests substitute a recording closure here instead, so
    /// ``fireOccludedTickForTesting()`` can assert *which* ids were ticked
    /// rather than only that calling it doesn't crash.
    func setOccludedTickHandlerForTesting(_ handler: @escaping (UUID) -> Void) {
        occludedSurfaceTicker.onTick = handler
    }

    // MARK: - Memory pressure (#0817)

    /// How ``redrawVisibleSurfaces()`` makes one view draw a new frame.
    /// `fitToSize()` with an unchanged size resizes nothing (no SIGWINCH)
    /// and asks for an immediate tick, whose `ghostty_surface_draw` always
    /// renders a whole new frame rather than re-presenting the last target.
    var redrawTerminalView: (AppTerminalView) -> Void = { $0.fitToSize() }

    /// Draws a new frame in every terminal that is on screen, so one whose
    /// backing store the system purged under memory pressure comes back.
    /// Hidden and occluded views can't draw; they draw on becoming visible.
    @discardableResult
    func redrawVisibleSurfaces() -> Int {
        var count = 0
        for (id, view) in terminalViews {
            let windowVisible = tabWindowMap[id].flatMap { windowOcclusionVisible[$0] } ?? true
            guard Self.effectiveSurfaceVisible(placementVisible: !view.isHidden, windowVisible: windowVisible) else { continue }
            redrawTerminalView(view)
            count += 1
        }
        return count
    }

    // MARK: - Types

    /// Host-local placement for a single terminal view, the input of the
    /// test reconcile ``updatePlacements(_:forWindowID:)`` and the output of
    /// ``placement(forTabID:)``. `frame` is in the host's own coordinate
    /// space (top-left origin because the host is `isFlipped == true`,
    /// matching SwiftUI). `isVisible` is the Tab's shown state.
    public struct Placement: Equatable, Sendable {
        public var frame: NSRect
        public var isVisible: Bool

        public init(frame: NSRect, isVisible: Bool) {
            self.frame = frame
            self.isVisible = isVisible
        }
    }

    private struct WeakHostBridge {
        weak var bridge: (any TabTerminalBridge)?
        weak var remote: RemoteTabModel?
    }

    private struct WeakTabRuntime {
        weak var runtime: TabRuntime?
        init(_ runtime: TabRuntime) { self.runtime = runtime }
    }
}

/// What the Tab-close path does to a Tab's bridge: `close()` normally,
/// `detach()` while quitting.
nonisolated protocol TabTerminalBridge: AnyObject, Sendable {
    func close()
    func detach()
}

nonisolated extension HostTerminalBridge: TabTerminalBridge {}
nonisolated extension RemoteTerminalBridge: TabTerminalBridge {}
