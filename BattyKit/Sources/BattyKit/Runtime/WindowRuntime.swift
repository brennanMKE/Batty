// WindowRuntime.swift

import Foundation
import Observation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "WindowRuntime")

/// Result of `WindowRuntime.closePane(id:refuseIfAppsLastPane:)` /
/// `AppStateStore.closePane(id:)` (#0283).
public enum PaneCloseOutcome: Equatable, Sendable {
    /// The pane was closed: every Tab's Terminal Session in it ended, and
    /// its region left the split tree with the sibling subtree taking over
    /// the space.
    case closed
    /// No pane with that id exists in any window.
    case unknownPane
    /// At least one Tab in the pane reports `TabRuntime.needsConfirmClose`
    /// (today: a command Batty tracks, `-c` / `--wait`, is running; #0779).
    /// There is no UI to confirm in over XPC, so the close is refused
    /// unless the caller passed `force`.
    case needsConfirmation
    /// Closing would leave the app with zero sessions across every
    /// window — the exact condition that walks into #0217's silent-quit
    /// cascade (`onAllSessionsClosed` → window close → app termination,
    /// with no confirmation dialog since `applicationShouldTerminate` finds
    /// no tabs left by the time it runs). Refused so an unattended XPC
    /// caller cannot chain a single command into quitting Batty.
    case refusedLastPane
}

/// Per-window state and behavior. One instance per content window;
/// with a single window, `AppStateStore.shared.windows[0]` is the
/// unique instance. Follows the `SessionRuntime`/`PaneRuntime`/`TabRuntime`
/// naming family.
///
/// `AppStateStore` keeps the per-instance strong reference and exposes
/// `windows: [WindowRuntime]` plus forwarding shims so existing call
/// sites continue to resolve to the single runtime in this phase (#0235).
@Observable
public final class WindowRuntime {
    public let id: WindowID
    public private(set) var sessions: [SessionRuntime] {
        didSet {
            wireTerminalStarters()
            wireTabSignals(of: sessions.filter { session in !oldValue.contains { $0 === session } })
        }
    }
    /// The model-level choke point for a selection change. Every write —
    /// `setSelectedSession(id:)` (sidebar click, and the CLI focus verbs),
    /// `selectSession(at:)` (Cmd-1..9), `addSession`/`addProjectSession`/
    /// `removeSession`/`duplicateSession`, and `jumpToTab`/`jumpToBellEntry`
    /// — funnels through this one property, so `didSet` is the single place
    /// that delivers, synchronously in the writer's event-origin context:
    ///
    /// - which terminals are shown, and each Session's `isSelected`, to the
    ///   two Sessions the change crosses (#0605, `applyTerminalVisibility`),
    ///   first, so the focus below targets an already revealed terminal,
    /// - `setVisible` to the two Sessions the change crosses (#0349,
    ///   `applySelectionVisibility`), and
    /// - the selection effects (`applySelectionEffects`): deny the previous
    ///   Session's pending clipboard request, focus the selected Session's
    ///   focused Tab, mark it seen, and apply the Session's Theme, and
    /// - the Session-promotion reset (#0960, `resetWorkDwell`): cancel the
    ///   pending 10 s dwell. Only the user's own selection paths re-arm it
    ///   (`noteUserSelection`), never this property, and
    /// - the change itself, to `selectionChangedHandler` (#1307).
    ///
    /// Focus moves *within* the selected Session are requested by the model
    /// setters (`SplitTree.focusedPaneID`, `PaneRuntime.activeTabID`)
    /// through `requestTerminalFocus`; a non-selected Session's tree issues
    /// none (#0611).
    ///
    /// **Arrange first, select last.** The effects read the target Session's
    /// focused Pane and active Tab at the moment of the write, so a path that
    /// also moves focus inside the target Session must do that before it
    /// writes this property. Arranging in a non-selected Session issues no
    /// focus request, so the selection write issues the one request.
    ///
    /// Not fired for the initial assignment inside `init` (Swift suppresses
    /// observers for a property's first set within its own type's
    /// initializer). `init` calls `applyTerminalVisibility` itself, so the
    /// initial Session's terminals are marked shown and its tree reports
    /// focus moves. The rest is harmless, since `PaneRuntime.init` already
    /// starts a freshly-constructed Session's panes in the right phase,
    /// `AppStateStore.registerNSWindow` focuses the selected Session's
    /// focused Tab when the window's content first registers, and the
    /// window's chrome is derived from its selection
    /// (`AppStateStore.themeChrome(for:)`). The multi-Session
    /// `init(sessions:)` overload has no production call site (every
    /// production `WindowRuntime` is created with `sessions: []`); test
    /// code that constructs one directly with several non-empty Sessions
    /// does not get this sweep for Sessions beyond the first.
    ///
    /// Settable only inside BattyKit, and only from event-origin code: never
    /// from `body`, an `onChange`/`onAppear`, a representable update, or a
    /// `Binding` setter that SwiftUI or AppKit can call during an update.
    /// Production code outside this type selects through
    /// `setSelectedSession(id:)`. Direct writes are for `WindowRuntime`'s own
    /// actions and for unit tests (which also write `nil`).
    public internal(set) var selectedSessionID: UUID? {
        didSet {
            guard oldValue != selectedSessionID else { return }
            applyTerminalVisibility(deselecting: oldValue, selecting: selectedSessionID)
            applySelectionVisibility(deselecting: oldValue, selecting: selectedSessionID)
            applySelectionEffects(deselecting: oldValue)
            resetWorkDwell()
            selectionChangedHandler?(self, oldValue)
        }
    }
    public var pendingCloseRequest: PendingCloseRequest?
    /// End Remote Terminal waiting for the user, since other clients may
    /// be viewing the terminal.
    public var pendingRemoteEnd: PendingRemoteEnd?
    public var pendingTakeOver: PendingTakeOver?
    /// Whether the window can be seen: false while it is fully occluded,
    /// minimized, or the app is hidden (AppKit folds ⌘H into occlusion, so
    /// no separate `NSApplication` hide observer feeds it). Written only by
    /// `setWindowVisible(_:)`. No view reads it, so it is not observed.
    @ObservationIgnored public private(set) var isWindowVisible = true
    /// Written only by `WindowDelegate`'s full-screen callbacks.
    public private(set) var isNativeFullScreen = false

    // Session promotion (#0960). No view reads any of this, so none of it is
    // observed. The hooks default to inert: a Window without
    // `AppStateStore.installWindowHooks` never promotes.
    @ObservationIgnored var sessionPromotionEnabled: () -> Bool = { false }
    /// Whether this Window's dwell counts: Batty active, this the default
    /// target Window, and visible.
    @ObservationIgnored var isWorkTarget: () -> Bool = { true }
    @ObservationIgnored var workClock: any SchedulingClock = SystemClock()
    @ObservationIgnored private(set) var lastWorkedAt: [UUID: Date] = [:]
    /// The pending dwell, exposed so tests can await it.
    @ObservationIgnored private(set) var workDwellTask: Task<Void, Never>?
    /// The Session the user selected whose dwell is armed. Survives a
    /// suspension (Batty inactive, Window hidden) so `resumeWorkDwell`
    /// restarts the full interval.
    @ObservationIgnored private(set) var dwellSessionID: UUID?
    /// Set by the Sidebar outline's drag-session callbacks.
    @ObservationIgnored var isSidebarDragActive = false
    /// The selected Session the user just dragged; not promoted until the
    /// user selects another Session.
    @ObservationIgnored private var manuallyPlacedSessionID: UUID?

    func setNativeFullScreen(_ isFullScreen: Bool) {
        guard isNativeFullScreen != isFullScreen else { return }
        isNativeFullScreen = isFullScreen
    }

    /// Window occlusion for non-terminal Pane content, the counterpart of
    /// `TerminalHostStore.setWindowOcclusionVisible` for terminals. Called
    /// only from `WindowDelegate.windowDidChangeOcclusionState`; a window
    /// starts visible and its first order-in is an occlusion transition.
    /// Suspends or resumes the selected Session's visible Panes; hidden Panes
    /// and other Sessions are already suspended and stay so. The sweep reaches
    /// every content kind, so a remote view's `setVisible(false)` becomes a
    /// gateway pause; the gateway pauses Belfry only once every subscriber to
    /// a shared subscription, in any Window, is paused.
    ///
    /// Never call this from a SwiftUI view callback (`onChange` of
    /// `scenePhase` or `controlActiveState`, `onAppear`, `onGeometryChange`):
    /// resuming can publish observed state synchronously, which is allowed
    /// only from an event origin such as the delegate callback.
    public func setWindowVisible(_ visible: Bool) {
        guard isWindowVisible != visible else { return }
        isWindowVisible = visible
        if visible { resumeWorkDwell() } else { suspendWorkDwell() }
        if visible { becameVisibleHandler?(self) }
        guard let selected = selectedSession else { return }
        for pane in selected.tree.allPanes where !pane.isHidden {
            pane.content?.setVisible(visible)
        }
    }

    /// Whether this window's Open Project picker sheet is up. Set by
    /// `AppStateStore.presentProjectPicker(in:)` (the Command Palette's direct
    /// present, the Sidebar footer button); cleared by the picker's
    /// onAction/onCancel and the sheet binding's setter.
    public var projectPickerShown: Bool = false
    /// The picker was presented by Open Project on Server…, so Return opens
    /// on a server. Set with `projectPickerShown`; reset when the picker acts
    /// or is cancelled.
    public var projectPickerOnServer: Bool = false
    /// The remote-terminals sheet up on this window. Set only by the File
    /// menu and Command Palette actions; cleared by the sheet's dismissal.
    public var remoteSheet: RemoteSheet?
    /// Whether this window's Session Sidebar shows names or the symbols-only
    /// rail. Written only by
    /// `SidebarSplitBridgeView`, from the style command and the end of a
    /// divider drag; the outline, footer and menu title read it. Not persisted.
    public internal(set) var sidebarStyle: SidebarStyle = .names
    /// The Session whose Quick Reminder bar is up in this window. Written by
    /// the event-origin entry points (`ReminderActions.openBar`: ⇧⌘R, the
    /// Session menu, the Sidebar context menu, the
    /// Command Palette), the sheet binding's setter, and the bar's close.
    public var reminderBarSessionID: UUID?
    /// Projects waiting on the user's answer to the startup-command trust
    /// sheet, oldest first; the sheet shows the first. Written only by
    /// `AppStateStore`: appended by an open request, removed when a sheet
    /// button answers it, when the sheet is dismissed
    /// (`SessionDetailView.startupTrustBinding` calls `cancelStartupTrust`),
    /// or when this window is removed (`AppStateStore.removeWindow`).
    public internal(set) var pendingStartupTrusts: [ProjectStartupTrustRequest] = []
    /// Projects that already run in this Mac's own Belfry and wait for the user
    /// to cancel or to open a separate copy, oldest first; the dialog shows the
    /// first. Written only by `AppStateStore`, as `pendingStartupTrusts` is.
    public internal(set) var pendingRunningProjects: [ProjectRunningRequest] = []
    /// Projects whose server hasn't answered for a second, with Cancel, oldest
    /// first; the sheet shows the first. Written only by `AppStateStore`.
    public internal(set) var pendingProjectOpenings: [ProjectOpeningRequest] = []
    /// The questions before running Projects end, oldest first; the sheet shows
    /// the first. Written only by `AppStateStore`, as `pendingStartupTrusts` is.
    var pendingProjectEnds: [EndProjectRequest] = []
    /// The questions before a Tab's command runs again on its server, as `pendingProjectEnds`.
    var pendingRestarts: [RestartTabRequest] = []
    /// The questions before a lost Project's commands run again, as `pendingProjectEnds`.
    var pendingStartsAgain: [StartAgainRequest] = []
    /// The questions of Opens which start is meant, as `pendingProjectEnds`.
    var pendingChangedProjects: [ProjectChangedRequest] = []
    /// Called when `removeSession` empties `sessions`. Set by `AppStateStore`
    /// on new runtimes to close the owning window; `RootWindowView` replaces
    /// it with a closure that calls `NSWindow.performClose` on the live window.
    @ObservationIgnored public var onAllSessionsClosed: (() -> Void)?
    /// Called by `onAllSessionsClosed` to close the owning NSWindow.
    /// Set by `RootWindowView` once the NSWindow is known. The level of
    /// indirection (closure vs. direct NSWindow reference) keeps NSWindow
    /// out of the pure-model layer. `nil` until the window's view tree is
    /// live, so a very early session close does not close the window.
    @ObservationIgnored public var closeWindowCallback: (() -> Void)?
    /// Called by `removeSession` with the id of a Session that held a
    /// Reminder, so the app-wide scheduler stops tracking it. Set by
    /// `AppStateStore`; nil for a bare `WindowRuntime` in a unit test.
    @ObservationIgnored var reminderCancelHandler: ((UUID) -> Void)?
    /// The clock and calendar Reminder wording is formatted against; the
    /// scheduler's, once `AppStateStore` wires it.
    @ObservationIgnored var reminderTimeContext: () -> (now: Date, calendar: Calendar) = { (Date(), .current) }
    /// Called by `tearDownClosingTabs(_:)` with the ids of Tabs about to
    /// close, so their in-flight AI Tab-name suggestions are cancelled. Set
    /// by `AppStateStore`; nil for a bare `WindowRuntime` in a unit test.
    @ObservationIgnored var tabsClosingHandler: ((Set<UUID>) -> Void)?
    /// `tabsClosingHandler` runs for whole Sessions, not for Tabs that the user
    /// closed one by one.
    @ObservationIgnored private(set) var isClosingSessions = false
    /// Called at the end of `closeTab`, `closeOtherTabs(in:keeping:)` and
    /// `closePane` with the Session the Tabs left, when it survives: another
    /// Tab may now be its first. Set by `AppStateStore`; nil for a bare
    /// `WindowRuntime` in a unit test.
    @ObservationIgnored var tabsClosedHandler: ((SessionRuntime) -> Void)?
    /// Ends a remote Tab's terminal once the user confirms
    /// `pendingRemoteEnd`. Set by `AppStateStore`.
    @ObservationIgnored var remoteEndHandler: ((PendingRemoteEnd) -> Void)?
    /// Closes a remote Tab for the user, which may end its terminal. Set by
    /// `AppStateStore`; without it a close only closes.
    @ObservationIgnored var remoteCloseHandler: ((UUID) -> Void)?
    /// The user chose to end the terminal that `pendingCloseRequest` asked about.
    @ObservationIgnored var remoteCloseConfirmHandler: ((PendingCloseRequest) -> Void)?
    /// Closes several Tabs for the user when that may end a remote terminal.
    /// False when it can't, and then this Window closes them. Set by
    /// `AppStateStore`; without it a close only closes.
    @ObservationIgnored var closeSeveralHandler: ((CloseList) -> Bool)?
    /// The user answered a `pendingCloseRequest` whose Tabs have terminals to end.
    @ObservationIgnored var closeSeveralAnswerHandler: ((PendingCloseRequest, CloseGroupDecision.Answer) -> Void)?
    /// Closes of several Tabs that are being checked or carried out.
    @ObservationIgnored var closesSeveral: [CloseSeveralRun] = []
    /// What closing a remote Tab does (`AppStateStore.closeEffect`), without
    /// asking its server.
    @ObservationIgnored var remoteCloseEffect: (TabRuntime) -> RemoteCloseEffect = {
        $0.remote?.keepsRunningOnServer == true ? .disconnects : .onlyCloses
    }
    /// Takes over an agent terminal once the user confirms
    /// `pendingTakeOver`. Set by `AppStateStore`.
    @ObservationIgnored var takeOverHandler: ((PendingTakeOver) -> Void)?
    /// Called by `removeSession` and `tearDownForWindowClose()` with the id
    /// of a Session about to close, so its in-flight AI Session-name
    /// suggestion is cancelled. Set by `AppStateStore`; nil for a bare
    /// `WindowRuntime` in a unit test.
    @ObservationIgnored var sessionClosingHandler: ((UUID) -> Void)?
    /// Whether closing a Session detaches a running Project
    /// (`AppStateStore.canDetach`). Set by `AppStateStore`.
    @ObservationIgnored var detachesProject: (SessionRuntime) -> Bool = { _ in false }

    /// Puts the keyboard where the focused Pane is. Called only by
    /// `requestTerminalFocus`, for a Pane of any kind. `init` sets it to
    /// `TerminalSurfaceFocuser.focusWhenReady`, or `releaseKeyboard` when the
    /// focused Pane isn't a terminal, keyed by this window. Both defer the
    /// responder change; tests replace it to record the target.
    @ObservationIgnored var focusTerminal: (TabRuntime) -> Void = { _ in }
    /// Applies the selected Session's Theme after a selection change. Set by
    /// `AppStateStore`; nil for a bare `WindowRuntime` in a unit test.
    @ObservationIgnored var selectionThemeHandler: ((WindowRuntime) -> Void)?
    /// Called last after a selection change, with the Session selected before.
    /// Set by `AppStateStore` for `sessionRecency`; nil for a bare
    /// `WindowRuntime`.
    @ObservationIgnored var selectionChangedHandler: ((WindowRuntime, UUID?) -> Void)?
    /// Connects a terminal Tab's signals to the app
    /// (`AppStateStore.wireTerminalSignals(for:)`), for the Tabs this Window has
    /// and for each one it gets, on screen or not. Set by `AppStateStore`; nil
    /// for a bare `WindowRuntime`.
    @ObservationIgnored var tabSignalWirer: ((TabRuntime) -> Void)? {
        didSet { wireTabSignals(of: sessions) }
    }
    /// Marks the newly focused Tab seen after a selection change, or a close
    /// or hide, moved focus. Set by `AppStateStore` so only a window the user
    /// is looking at, with Batty active, marks; nil for a bare `WindowRuntime`, which then marks
    /// itself.
    @ObservationIgnored var passiveFocusHandler: ((WindowRuntime) -> Void)?
    /// Called when the window can be seen again. Set by `AppStateStore`; nil
    /// for a bare `WindowRuntime`.
    @ObservationIgnored var becameVisibleHandler: ((WindowRuntime) -> Void)?
    /// Whether a view split may read a server (the remote views gate). Set by
    /// `AppStateStore`; closed for a bare `WindowRuntime` in a unit test.
    @ObservationIgnored var remoteViewsGate: @MainActor () -> Bool = { false }

    // Injected from AppStateStore — global services shared across windows.
    @ObservationIgnored let bellFeed: BellFeedStore
    @ObservationIgnored let firedReminders: FiredReminderStore
    @ObservationIgnored let nameCache: SessionNameCache
    @ObservationIgnored let localFolders: LocalFolders

    /// Palette index most recently handed out by `nextColorIndex()`, so
    /// consecutive Session creations keep walking `SessionColor`'s palette
    /// in order even after a closure frees up an earlier index (#0335). Not
    /// a Session's color — Sessions never lose their assigned index; this
    /// is purely the assigner's own cursor.
    @ObservationIgnored private var lastAssignedColorIndex = SessionColor.allCases.count - 1

    public init(
        id: WindowID = WindowID(),
        sessions: [SessionRuntime] = [],
        bellFeed: BellFeedStore,
        firedReminders: FiredReminderStore = FiredReminderStore(),
        nameCache: SessionNameCache,
        localFolders: LocalFolders = LocalFolders()
    ) {
        self.id = id
        self.bellFeed = bellFeed
        self.firedReminders = firedReminders
        self.nameCache = nameCache
        self.localFolders = localFolders
        if sessions.isEmpty {
            // First-ever Session in an empty window: least-used-with-no-
            // usage always resolves to palette index 0, the same result
            // `nextColorIndex()` would compute from a fresh cursor — spelled
            // out directly here because `self.sessions` can't be read by
            // an instance method until phase-1 init finishes.
            let initial = SessionRuntime(title: String(localized: "Session 1"), colorIndex: 0)
            self.sessions = [initial]
            self.selectedSessionID = initial.id
            self.lastAssignedColorIndex = 0
        } else {
            self.sessions = sessions
            self.selectedSessionID = sessions.first?.id
        }
        focusTerminal = { [id, weak self] tab in
            if let pane = self?.selectedSession?.focusedPaneAnyKind, pane.kind != .terminal {
                TerminalSurfaceFocuser.releaseKeyboard(in: id)
            } else {
                TerminalSurfaceFocuser.focusWhenReady(tab: tab, in: id)
            }
        }
        applyTerminalVisibility(deselecting: nil, selecting: selectedSessionID)
        wireTerminalStarters()
    }

    /// Points every held Session's `SplitTree.terminalStarter` at this
    /// window, so a Tab a split or `addTab` creates starts its terminal in
    /// that action, selected Session or not. Rewires all of them on each
    /// change to `sessions`; assigning the closure again is harmless.
    private func wireTerminalStarters() {
        for session in sessions {
            session.tree.terminalStarter = { [weak self] tab, seed in
                guard let self else { return }
                TerminalHostStore.shared.startTerminal(for: tab, windowID: self.id, seed: seed)
            }
            session.tree.terminalWirer = { [weak self] tab in self?.tabSignalWirer?(tab) }
        }
    }

    /// Connecting delivers alerts that came before, which writes observed state.
    /// Every caller is an action. A Window can also be made while a view is
    /// built, but its Tabs are new then and have nothing waiting.
    private func wireTabSignals(of joined: [SessionRuntime]) {
        guard let tabSignalWirer else { return }
        for pane in joined.flatMap({ $0.tree.allPanes }) where pane.kind == .terminal {
            pane.tabs.forEach(tabSignalWirer)
        }
    }

    /// The single writer of model-initiated terminal focus (#0611). Reached
    /// from `SplitTree.focusIntentHandler` (focused Pane and active Tab
    /// changes) and `focusSelectedTerminal()` (selection changes and first
    /// registration of a content window). Issues nothing unless
    /// `sessionID` is this window's selected Session. Writes no observed
    /// state; the responder change is deferred by `focusTerminal`.
    func requestTerminalFocus(_ tab: TabRuntime, inSession sessionID: UUID?) {
        guard let sessionID, sessionID == selectedSessionID else { return }
        focusTerminal(tab)
    }

    /// Requests focus for the selected Session's focused Tab.
    ///
    /// Deliberately `focusedPaneAnyKind`, not `focusedTerminalPane`
    /// (#0332 B4): gating this on `.terminal` kind would skip the window's
    /// generation bump in `TerminalSurfaceFocuser`, leaving a still-live
    /// retry ladder from a previously focused Tab free to keep firing after
    /// focus moved to a non-terminal Pane, the stale-retry / isFocused-echo
    /// ping-pong the generation exists to prevent (#0229, #0230). For such a
    /// Pane `focusTerminal` takes the keyboard from the old terminal.
    func focusSelectedTerminal() {
        guard let session = selectedSession, let tab = session.focusedPaneAnyKind.activeTab else { return }
        requestTerminalFocus(tab, inSession: session.id)
    }

    /// Least-used round-robin palette assignment, scoped to this window
    /// (#0335). Picks the palette index used by the fewest live Sessions;
    /// ties break by palette order starting just after the last index this
    /// assigner handed out, so a run of creations spreads across the
    /// palette instead of piling onto whatever index a recent closure freed.
    private func nextColorIndex() -> Int {
        let paletteCount = SessionColor.allCases.count
        var counts = [Int](repeating: 0, count: paletteCount)
        for session in sessions where counts.indices.contains(session.colorIndex) {
            counts[session.colorIndex] += 1
        }
        let minCount = counts.min() ?? 0
        var chosen = (lastAssignedColorIndex + 1) % paletteCount
        for step in 0..<paletteCount {
            let candidate = (lastAssignedColorIndex + 1 + step) % paletteCount
            if counts[candidate] == minCount {
                chosen = candidate
                break
            }
        }
        lastAssignedColorIndex = chosen
        return chosen
    }

    /// Explicit per-Session color choice (#0336), routed here rather than
    /// as a direct `SessionRuntime` write because the automatic assigner's
    /// bookkeeping is Window-scoped — `nextColorIndex()`'s usage tally
    /// already counts every live Session's `colorIndex` regardless of
    /// `colorOverride`, so an explicit pick composes with the assigner for
    /// free and needs no change there. No-op for an out-of-range index or a
    /// redundant write, per the store idempotence rule (`setSelectedSession`'s
    /// pattern).
    ///
    /// A real change on a plain Session is remembered for its anchor
    /// folder (#0723). Project-backed Sessions record nothing: every Project
    /// path sets `projectID` before calling this. `remembering: false`, here and
    /// in the other mutators that take it, leaves the folder's memory as it is.
    public func setSessionColor(id: UUID, to colorIndex: Int, remembering: Bool = true) {
        guard SessionColor.allCases.indices.contains(colorIndex) else {
            logger.warning("setSessionColor: rejected out-of-range colorIndex=\(colorIndex, privacy: .public)")
            return
        }
        guard let session = sessions.first(where: { $0.id == id }) else { return }
        session.formerProjectLook.remove(.color)
        guard session.colorIndex != colorIndex || !session.colorOverride else { return }
        session.colorIndex = colorIndex
        session.colorOverride = true
        if remembering, session.projectID == nil, let folder = session.anchorLocalFolder {
            nameCache.recordColor(path: folder.path, colorIndex: colorIndex)
        }
    }

    /// Pure read for the context menu: whether this Session's folder has a
    /// remembered color (#0723).
    public func hasRememberedColor(forSessionID id: UUID) -> Bool {
        guard let session = sessions.first(where: { $0.id == id }),
              session.projectID == nil,
              let folder = session.anchorLocalFolder else { return false }
        return nameCache.hasRememberedColor(forPath: folder.path)
    }

    /// Returns a Session to automatic assigner control (#0336). Leaves
    /// `colorIndex` untouched — the Session keeps the color it currently
    /// shows rather than jumping to a freshly re-derived one the instant
    /// the user resets it (#0336's Open questions). No-op if the Session
    /// isn't explicitly colored.
    public func resetSessionColor(id: UUID, remembering: Bool = true) {
        guard let session = sessions.first(where: { $0.id == id }) else { return }
        if remembering, session.projectID == nil, let folder = session.anchorLocalFolder {
            nameCache.removeColor(forPath: folder.path)
        }
        session.formerProjectLook.remove(.color)
        guard session.colorOverride else { return }
        session.colorOverride = false
    }

    /// Pins a plain Session's SF Symbol and records it for the anchor folder
    /// (#0724). Project-backed Sessions are refused: Edit Project owns theirs.
    @discardableResult
    public func setSessionSymbol(id: UUID, to name: String, remembering: Bool = true) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let session = sessions.first(where: { $0.id == id }),
              session.projectID == nil, !trimmed.isEmpty else { return false }
        if session.sessionSymbolName == trimmed && session.symbolOverride { return true }
        session.sessionSymbolName = trimmed
        session.symbolOverride = true
        if remembering, let folder = session.anchorLocalFolder {
            nameCache.recordSymbol(path: folder.path, symbolName: trimmed)
        }
        return true
    }

    /// Returns a plain Session to the dot and forgets its folder's symbol.
    @discardableResult
    public func resetSessionSymbol(id: UUID, remembering: Bool = true) -> Bool {
        guard let session = sessions.first(where: { $0.id == id }),
              session.projectID == nil else { return false }
        if remembering, let folder = session.anchorLocalFolder {
            nameCache.removeSymbol(forPath: folder.path)
        }
        session.declinedAISymbolCWD = session.anchorLocalFolder?.path
        session.pickedSymbolName = nil
        if session.sessionSymbolName != nil { session.sessionSymbolName = nil }
        if session.symbolOverride { session.symbolOverride = false }
        return true
    }

    /// Pure read for the context menu.
    public func hasRememberedSymbol(forSessionID id: UUID) -> Bool {
        guard let session = sessions.first(where: { $0.id == id }),
              session.projectID == nil,
              let folder = session.anchorLocalFolder else { return false }
        return nameCache.hasRememberedSymbol(forPath: folder.path)
    }

    public var selectedSession: SessionRuntime? {
        guard let id = selectedSessionID else { return nil }
        return sessions.first { $0.id == id }
    }

    // MARK: - Session CRUD

    @discardableResult
    public func addSession(title: String? = nil, workingDirectory: String? = nil) -> SessionRuntime {
        // `focusedTerminalPane`, not `focusedPaneAnyKind` (#0332 B3): this
        // reads `.activeTab` to inherit its cwd, and a non-terminal pane's
        // placeholder Tab never has a real `workingDirectory` to inherit
        // anyway (`PaneRuntime.kind`'s doc comment) — resolving through the
        // kind-aware accessor makes "nothing to inherit" explicit instead
        // of an accident of the placeholder never being spawned.
        let sourceTab = selectedSession?.focusedTerminalPane?.activeTab
        // An explicit workingDirectory overrides CWD inheritance. A remote
        // Tab's folder isn't inherited: it is on its server.
        let folder = LocalFolder(onThisMac: workingDirectory) ?? sourceTab?.localFolder
        let cachedName = title == nil ? folder.flatMap { nameCache.lookup(path: $0.path) } : nil
        let resolvedTitle = title ?? cachedName ?? String(localized: "Session \(sessions.count + 1)")
        let firstPane = PaneRuntime(tabs: [TabRuntime(workingDirectory: folder?.path)])
        let tree = SplitTree(root: .leaf(firstPane))
        let rememberedColor = folder.flatMap { nameCache.rememberedColorIndex(forPath: $0.path) }
        let session = SessionRuntime(title: resolvedTitle, tree: tree, colorIndex: rememberedColor ?? nextColorIndex())
        if title != nil {
            session.titleOverride = true
        }
        if let folder {
            session.sessionSymbolName = nameCache.rememberedSymbolName(forPath: folder.path)
            session.titleFolder = folder.path
            if let kept = localFolders.keptNames(of: folder.path) {
                firstPane.tabs[0].setFolderTitle(FolderTitle(folder: folder.path, text: kept.projectName))
            }
        }
        sessions.append(session)
        selectedSessionID = session.id
        return session
    }

    /// Adds a Session for terminals that kept running without one, at the end
    /// and without selecting it. The caller passes unused ids and at least
    /// one Tab. Named, colored and given a symbol from
    /// `folder` as a new Session is.
    func adoptRecoveredSession(id: UUID, paneID: UUID, tabs: [TabRuntime], folder: String?) {
        let folder = LocalFolder(onThisMac: folder)
        let session = SessionRuntime(
            id: id,
            title: folder.flatMap { nameCache.lookup(path: $0.path) } ?? String(localized: "Session \(sessions.count + 1)"),
            tree: SplitTree(root: .leaf(PaneRuntime(id: paneID, tabs: tabs))),
            colorIndex: folder.flatMap { nameCache.rememberedColorIndex(forPath: $0.path) } ?? nextColorIndex()
        )
        if let folder {
            session.sessionSymbolName = nameCache.rememberedSymbolName(forPath: folder.path)
        }
        sessions.append(session)
    }

    /// Adds a Session with one Tab that is ready, at the end. It starts no shell and looks up nothing
    /// for a folder of this Mac, so that a server learns nothing from its name, color or symbol.
    func addSession(tab: TabRuntime, selects: Bool) -> SessionRuntime {
        let session = SessionRuntime(
            title: String(localized: "Session \(sessions.count + 1)"),
            tree: SplitTree(root: .leaf(PaneRuntime(tabs: [tab]))),
            colorIndex: nextColorIndex()
        )
        sessions.append(session)
        if selects { selectedSessionID = session.id }
        return session
    }

    /// Adds and selects a Session built from a Project: titled with the
    /// Project name (`titleOverride` pinned, so cwd auto-naming leaves it
    /// alone) and colored with the Project color via `setSessionColor`. Does
    /// not touch `SessionNameCache`. Without `selects` the Session in front stays.
    @discardableResult
    func addProjectSession(_ project: Project, tree: SplitTree, background: TerminalBackgroundSettings? = nil, selects: Bool = true) -> SessionRuntime {
        let session = SessionRuntime(
            title: project.name,
            tree: tree,
            titleOverride: true,
            colorIndex: project.color.rawValue
        )
        session.setBackgroundOverride(background)
        sessions.append(session)
        applyProjectIdentity(project, to: session)
        let panes = tree.allPanes
        for (slot, stored) in project.layout.panes.enumerated() where stored.isHidden && panes.indices.contains(slot) {
            hidePane(id: panes[slot].id)
        }
        if let slot = project.layout.focusedSlot, panes.indices.contains(slot), !panes[slot].isHidden {
            tree.focusedPaneID = panes[slot].id
        }
        tree.restartFocusHistory()
        // After the Panes are hidden, because hiding a Pane expands the list.
        session.isPaneListExpanded = project.paneListExpanded
        // Arrange first, select last (see `selectedSessionID`).
        if selects { selectedSessionID = session.id }
        return session
    }

    /// Makes `session` show `project`'s identity: link, symbol, name, color,
    /// Theme and mute. The background is the caller's, since opening and
    /// linking check images differently. `session` must already be in
    /// `sessions` so the color write reaches it.
    func applyProjectIdentity(_ project: Project, to session: SessionRuntime) {
        if session.projectID != project.id { session.projectID = project.id }
        session.formerProjectLook = []
        if session.projectSymbol != project.symbol { session.projectSymbol = project.symbol }
        if session.projectSymbolName != project.customSymbolName { session.projectSymbolName = project.customSymbolName }
        if session.title != project.name { session.title = project.name }
        if !session.titleOverride { session.titleOverride = true }
        // `themeOverride`'s didSet pushes to the whole tree.
        if session.themeOverride != project.theme { session.themeOverride = project.theme }
        if session.notificationsMuted != project.notificationsMuted { session.notificationsMuted = project.notificationsMuted }
        setSessionColor(id: session.id, to: project.color.rawValue)
    }

    /// `fromCli` marks the emitted `session_destroyed` event as XPC-driven
    /// (#0396), matching `focusSessionForXPC`/`focusPaneForXPC`/
    /// `focusTabForXPC`'s `fromCli: true`. Per caller: Sidebar close (via
    /// `requestRemoveSession`) and the `closeTab` cascade keep the default
    /// `false` — no XPC verb reaches `closeTab` (`XPCVerb` has no tab-close
    /// verb), so every route into it (menu ⌘W, the NSEvent monitor, the
    /// Command Palette, the tab-chip close button, the confirmation
    /// dialog, and libghostty's `onClose`) is GUI or PTY. The `closePane`
    /// cascade is **not** exclusively GUI-origin the way `closeTab`'s is:
    /// `WindowRuntime.closePane` has two production entry points —
    /// `closeNonTerminalPane` (⌘W on a non-terminal pane and #0378's
    /// non-terminal Pane close button, both GUI-origin) and
    /// `AppStateStore.closePane(id:)`, the XPC `batty pane close` verb (see
    /// that method's own doc comment) — so `closePane` threads its own
    /// `fromCli` through from its caller rather than hard-coding either
    /// value.
    public func removeSession(id: UUID, fromCli: Bool = false) {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else {
            logger.warning("removeSession id=\(id, privacy: .public) not found in window \(self.id.value, privacy: .public)")
            return
        }
        defer { dropAnsweredCloseQuestion() }
        let session = sessions[index]
        logger.info("removeSession id=\(id, privacy: .public) title='\(session.title, privacy: .public)' sessionsAfter=\(self.sessions.count - 1)")
        // #0145/#0396: notify the active XPC watchers before mutating — the
        // single choke point every removal path funnels through (Sidebar's
        // "Close", the closeTab/closePane cascades when their tree empties,
        // and AppStateStore.removeSession/closeSessionForXPC), so
        // session_destroyed now fires regardless of which hand destroyed
        // the Session. Placed after the existence guard above rather than
        // before it (unlike the emission this replaces, at the old
        // AppStateStore.removeSession) so an unknown id never emits a
        // phantom event for a Session that was never destroyed.
        let sessionEvent = WatchEventPayload(type: "session_destroyed", sessionID: id, fromCli: fromCli)
        AppEventWatcher.shared.send(eventType: sessionEvent.type, payload: sessionEvent)
        let tabIDsToClear = Set(session.tree.allPanes.flatMap { $0.tabs.map(\.id) })
        tearDownClosingTabs(tabIDsToClear, withSessions: true)
        sessionClosingHandler?(id)
        // Silent: closing the Session was the user's own action, so a
        // pending Reminder is cancelled without a notification, and a fired
        // one leaves the fired list.
        if session.reminder != nil {
            session.reminder = nil
            reminderCancelHandler?(id)
        }
        firedReminders.remove(sessionID: id)
        if reminderBarSessionID == id { reminderBarSessionID = nil }
        for tabID in tabIDsToClear {
            TerminalHostStore.shared.releaseTerminalView(forTabID: tabID)
        }
        // Review round 1 (#0314): this path never funneled through
        // closePane, so a non-terminal pane's content never got torn down
        // when its Session closed directly (the sidebar's "close session"
        // control, AppStateStore.removeSession) — `docs/pane-view-lifecycle.md`
        // §5's "closePane is the single choke point every close path
        // funnels through" is corrected below; it wasn't true of this one.
        tearDownNonTerminalContent(in: session.tree.allPanes)
        sessions.remove(at: index)
        lastWorkedAt[id] = nil
        if manuallyPlacedSessionID == id { manuallyPlacedSessionID = nil }
        if selectedSessionID == id {
            let newIndex = max(0, index - 1)
            selectedSessionID = sessions.indices.contains(newIndex) ? sessions[newIndex].id : nil
        }
        if sessions.isEmpty {
            logger.info("removeSession all sessions gone; invoking onAllSessionsClosed")
            onAllSessionsClosed?()
        }
    }

    /// Closes a whole Session for the user (#0396), asking first when a program
    /// runs, or may run, in one of its Tabs. `removeSession(id:)` itself never
    /// asks.
    ///
    /// `endsRemote`: whether remote terminals that are the user's alone may end.
    /// True only for the Sidebar's **Close**. Detach Project passes false, also
    /// when its Project has ended meanwhile and this is a plain close.
    public func requestRemoveSession(id: UUID, endsRemote: Bool) {
        guard let session = sessions.first(where: { $0.id == id }) else {
            logger.warning("requestRemoveSession id=\(id, privacy: .public) not found in window \(self.id.value, privacy: .public)")
            return
        }
        let detaches = detachesProject(session)
        let list = CloseList(kind: detaches ? .detach(sessionID: id) : .session(sessionID: id), tabIDs: Self.terminalTabs(of: session).map(\.id))
        if endsRemote, !detaches, closeSeveralHandler?(list) == true { return }
        closeOrAsk(list)
    }

    private static func terminalTabs(of session: SessionRuntime) -> [TabRuntime] {
        // A view Pane holds a placeholder Tab.
        session.tree.allPanes.filter { $0.kind == .terminal }.flatMap(\.tabs)
    }

    /// The Tabs that `kind` is about and that are open now. None when the Pane,
    /// its kept Tab or the Session is gone.
    func terminalTabs(for kind: PendingCloseRequest.Kind) -> [TabRuntime] {
        switch kind {
        case .singleTab(let tabID), .remoteTab(let tabID):
            return locate(tabID: tabID).map { [$0.tab] } ?? []
        case .otherTabs(let paneID, let keptTabID):
            guard let pane = sessions.lazy.flatMap(\.tree.allPanes).first(where: { $0.id == paneID }),
                  pane.tabs.contains(where: { $0.id == keptTabID }) else { return [] }
            return pane.tabs.filter { $0.id != keptTabID }
        case .session(let sessionID), .detach(let sessionID):
            return sessions.first { $0.id == sessionID }.map(Self.terminalTabs(of:)) ?? []
        }
    }

    /// Closes the Tabs of `list`, or asks first. Remote ones only disconnect.
    private func closeOrAsk(_ list: CloseList) {
        let tabs = terminalTabs(for: list.kind).filter { list.tabIDs.contains($0.id) }
        let decision = CloseGroupDecision(rows: tabs.map(Self.rowWithoutEnding))
        guard decision.asks else { return closeListed(list) }
        ask(question(for: list, decision))
    }

    static func rowWithoutEnding(_ tab: TabRuntime) -> CloseGroupDecision.Row {
        guard let remote = tab.remote else { return .local(activityToConfirm(of: tab)) }
        return remote.keepsRunningOnServer ? .disconnects : .onlyCloses
    }

    /// The one question about the Tabs of `list`.
    func question(for list: CloseList, _ decision: CloseGroupDecision, ending: [UUID: PendingCloseRequest.Group.Ending] = [:]) -> PendingCloseRequest {
        let keeps = decision.disconnectCount
        guard let sessionID = list.kind.sessionID, let session = sessions.first(where: { $0.id == sessionID }) else {
            return .closingSeveral(list.kind, title: nil, tabIDs: list.tabIDs, decision: decision, ending: ending,
                                   more: [Self.remoteKeepRunningSentence(count: keeps, scope: .tabs)].compactMap(\.self))
        }
        var reminders: [String] = []
        let context = reminderTimeContext()
        if let reminder = session.reminder, let due = reminder.fireDate(calendar: context.calendar) {
            let when = ReminderFormat.phrase(for: due, now: context.now, calendar: context.calendar)
            reminders.append(String(localized: "Its reminder \(when) will be cancelled."))
        }
        let remote = [Self.remoteKeepRunningSentence(count: keeps, scope: .session)].compactMap(\.self)
        guard case .detach = list.kind else {
            return .closingSeveral(list.kind, title: session.title, tabIDs: list.tabIDs, decision: decision, ending: ending, more: remote + reminders)
        }
        let title = session.title
        let busyCount = decision.runningCount
        let running = switch (busyCount, decision.isCertain) {
        case (1, true): String(localized: "\(title) has a Tab on this Mac that is still running a process. Detaching will end that process.")
        case (1, false): String(localized: "\(title) has a Tab on this Mac that may still be running a process. Detaching will end that process.")
        case (_, true): String(localized: "\(title) has \(busyCount) Tabs on this Mac that are still running processes. Detaching will end them.")
        case (_, false): String(localized: "\(title) has \(busyCount) Tabs on this Mac that may still be running processes. Detaching will end them.")
        }
        // Its Tabs there were closed or have stopped, so Batty can't say that
        // something still runs.
        let nothing = [String(localized: "Nothing ends on its server.", comment: "Detach Project?: when the Session has no open remote Tab left")]
        return PendingCloseRequest(kind: list.kind, message: ([running] + reminders + (keeps == 0 ? nothing : remote)).joined(separator: " "), group: .init(tabIDs: list.tabIDs))
    }

    /// Closes the Tabs of `list` and ends no remote terminal. A Tab that came
    /// after the list was made stays, and its Session with it.
    private func closeListed(_ list: CloseList) {
        let open = terminalTabs(for: list.kind)
        let added = open.filter { !list.tabIDs.contains($0.id) }
        switch list.kind {
        case .singleTab(let tabID), .remoteTab(let tabID):
            closeTab(id: tabID)
        case .detach(let sessionID) where !added.contains { !$0.isRemote }:
            // The Project can open Tabs here by itself. They end nothing.
            removeSession(id: sessionID)
        case .session(let sessionID) where added.isEmpty:
            removeSession(id: sessionID)
        case .otherTabs(let paneID, let keptTabID) where added.isEmpty:
            guard let pane = sessions.lazy.flatMap(\.tree.allPanes).first(where: { $0.id == paneID }) else { return }
            closeOtherTabs(in: pane, keeping: keptTabID)
        case .detach, .session, .otherTabs:
            for tab in open where list.tabIDs.contains(tab.id) { closeTab(id: tab.id) }
        }
    }

    public func renameSession(id: UUID, to newTitle: String, remembering: Bool = true) {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard let session = sessions.first(where: { $0.id == id }) else { return }
        session.dropNameRequest()
        session.title = trimmed
        session.titleOverride = true
        session.formerProjectLook.remove(.name)
        guard remembering, !AppStateStore.isDefaultSessionTitle(trimmed) else { return }
        guard let folder = session.anchorLocalFolder else { return }
        nameCache.record(path: folder.path, name: trimmed)
    }

    /// Names the Session after its folder again: a kept project name at once,
    /// otherwise the project name or the folder's own once the folder answers
    /// or the wait is over. Returns that wait, or nil when the name is set.
    @discardableResult
    public func clearSessionName(id: UUID, remembering: Bool = true) -> Task<Void, Never>? {
        guard let session = sessions.first(where: { $0.id == id }) else { return nil }
        session.dropNameRequest()
        session.titleOverride = false
        session.formerProjectLook.remove(.name)
        func showDefaultName() {
            guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
            session.title = String(localized: "Session \(index + 1)")
        }
        guard let folder = session.anchorLocalFolder else {
            // No folder on this Mac will ever name a remote Session. A local
            // one with no folder yet keeps its name until its shell reports.
            if session.tree.root.firstLeafPane.tabs[0].isRemote { showDefaultName() }
            return nil
        }
        let cwd = folder.path
        if remembering { nameCache.removeName(forPath: cwd) }
        guard nameCache.isProjectDirectory(cwd) else {
            showDefaultName()
            return nil
        }
        let kept = localFolders.keptNames(of: cwd)
        if let name = kept?.projectName { session.title = name }
        // Until the answer the title is still the cleared one and belongs to
        // no folder, so a prompt that takes over the question never keeps it.
        session.titleFolder = kept?.projectName == nil ? "" : cwd
        let folders = localFolders
        let task = Task { [weak session] in
            let names = await folders.names(of: cwd) ?? kept
            guard !Task.isCancelled, let session else { return }
            session.nameRequest = nil
            guard !session.titleOverride else { return }
            session.titleFolder = cwd
            let name = names?.projectName ?? (cwd as NSString).lastPathComponent
            if !name.isEmpty, session.title != name { session.title = name }
        }
        session.nameRequest = task
        return task
    }

    @discardableResult
    public func duplicateSession(id: UUID) -> SessionRuntime? {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return nil }
        let source = sessions[index]
        // Fresh color, not the source's — the source is still in `sessions`
        // while `nextColorIndex()` tallies usage, so it naturally counts as
        // "in use" and the least-used pick tends to land elsewhere.
        let copy = SessionRuntime(title: String(localized: "\(source.title) Copy"), colorIndex: nextColorIndex())
        copy.themeOverride = source.themeOverride
        sessions.insert(copy, at: index + 1)
        selectedSessionID = copy.id
        return copy
    }

    /// The Session `old` closes, and `new` gets its position. Nobody dragged it, so the order by work
    /// may still move it.
    func replaceSession(_ old: UUID, with new: UUID) {
        guard old != new, let from = sessions.firstIndex(where: { $0.id == new }), let to = sessions.firstIndex(where: { $0.id == old }) else { return }
        if from != to { sessions.move(fromOffsets: [from], toOffset: to) }
        removeSession(id: old)
    }

    public func moveSessions(fromOffsets source: IndexSet, toOffset destination: Int) {
        if let selectedSessionID,
           source.contains(where: { sessions.indices.contains($0) && sessions[$0].id == selectedSessionID }) {
            manuallyPlacedSessionID = selectedSessionID
            workDwellTask?.cancel()
            workDwellTask = nil
            dwellSessionID = nil
        }
        sessions.move(fromOffsets: source, toOffset: destination)
    }

    /// Cmd-1..9 and the Window menu's Session items: always the user's own.
    public func selectSession(at index: Int) {
        guard sessions.indices.contains(index) else { return }
        selectedSessionID = sessions[index].id
        visitFocusedTab()
        noteUserSelection()
    }

    /// The Sidebar outline's user selection (click, arrow key, type-select).
    /// A visit only when the selection actually changed, so re-asserting the
    /// current Session visits nothing.
    public func selectSessionFromSidebar(id: UUID?) {
        let previous = selectedSessionID
        setSelectedSession(id: id)
        if selectedSessionID != previous {
            visitFocusedTab()
            noteUserSelection()
        }
    }

    /// A Sidebar Pane row tap: select its Session, un-hide and focus the Pane.
    /// Arranges the Pane before selecting, so the selection effects see it
    /// focused (see `selectedSessionID`).
    public func activatePaneFromSidebar(sessionID: UUID, paneID: UUID) {
        if let pane = sessions.first(where: { $0.id == sessionID })?.tree.allPanes.first(where: { $0.id == paneID }),
           pane.isHidden {
            showPane(id: paneID)
        }
        focusPane(id: paneID)
        setSelectedSession(id: sessionID)
        visitFocusedTab()
        noteUserSelection()
    }

    // MARK: - Session promotion (#0960)

    /// The user's own selection of the selected Session (a Sidebar click,
    /// Cmd-1..9, Open Quickly, a Bell Feed jump, a new Session): arms the
    /// 10 s dwell that counts as working in it. CLI and MCP selections never
    /// call this, so an agent switching Sessions never reorders the Sidebar.
    /// Re-selecting the Session whose dwell is already armed keeps it running.
    public func noteUserSelection() {
        guard sessionPromotionEnabled(), let id = selectedSessionID, dwellSessionID != id else { return }
        dwellSessionID = id
        startWorkDwell()
    }

    /// The user worked in Session `id`: typed into it, or kept it selected
    /// for the dwell interval. Records the time and, when it sits below the
    /// top slots, moves it in (`SessionPromotion.reorder`).
    func noteSessionWorked(id: UUID) {
        guard sessionPromotionEnabled(), sessions.contains(where: { $0.id == id }) else { return }
        lastWorkedAt[id] = workClock.now
        guard !isSidebarDragActive, id != manuallyPlacedSessionID,
              let order = SessionPromotion.reorder(sessions.map(\.id), promoting: id, lastWorked: lastWorkedAt) else { return }
        let from = sessions.firstIndex { $0.id == id } ?? -1
        let byID = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
        sessions = order.compactMap { byID[$0] }
        let to = sessions.firstIndex { $0.id == id } ?? -1
        logger.info("promoteSession id=\(id, privacy: .public) from=\(from, privacy: .public) to=\(to, privacy: .public)")
    }

    /// Batty resigned active, or the Window was hidden: the dwell stops, and
    /// restarts from zero on `resumeWorkDwell`.
    func suspendWorkDwell() {
        workDwellTask?.cancel()
        workDwellTask = nil
    }

    func resumeWorkDwell() {
        guard dwellSessionID != nil else { return }
        startWorkDwell()
    }

    /// From `selectedSessionID`'s `didSet`: any selection change ends the
    /// dwell, and a manual placement lasts only until the user selects
    /// another Session.
    private func resetWorkDwell() {
        workDwellTask?.cancel()
        workDwellTask = nil
        dwellSessionID = nil
        if manuallyPlacedSessionID != selectedSessionID { manuallyPlacedSessionID = nil }
    }

    /// The write after the sleep runs in the continuation of real timed work,
    /// rechecking that the Session is still selected, the feature still on
    /// and this Window still the work target. It writes only `sessions`,
    /// never the selection or a responder.
    private func startWorkDwell() {
        workDwellTask?.cancel()
        workDwellTask = nil
        guard let id = dwellSessionID, id == selectedSessionID, sessionPromotionEnabled(), isWorkTarget() else { return }
        let clock = workClock
        workDwellTask = Task { [weak self] in
            await clock.sleep(for: SessionPromotion.dwellInterval)
            guard let self, !Task.isCancelled, self.dwellSessionID == id, self.selectedSessionID == id,
                  self.isWorkTarget() else { return }
            self.dwellSessionID = nil
            self.noteSessionWorked(id: id)
        }
    }

    /// Single entry point for Sidebar selection writes. Anything that isn't a
    /// Session in this window — a Pane id, or nil — is rejected (#0258):
    /// while sessions exist, some session is always selected. Idempotent: re-asserting
    /// the current Session writes nothing (#0229).
    public func setSelectedSession(id: UUID?) {
        guard let id, sessions.contains(where: { $0.id == id }) else {
            logger.notice("setSelectedSession: rejected id=\(id?.uuidString ?? "nil", privacy: .public) — not a session in this window")
            return
        }
        if selectedSessionID != id {
            selectedSessionID = id
        }
    }

    // MARK: - Tab close cascade

    public func closeTab(id tabID: UUID, fromCli: Bool = false) {
        defer { dropAnsweredCloseQuestion() }
        let totalTabs = sessions.flatMap { $0.tree.allPanes }.flatMap { $0.tabs }.count
        logger.info("closeTab tab=\(tabID, privacy: .public) sessions=\(self.sessions.count) totalTabs=\(totalTabs)")
        for session in sessions {
            for pane in session.tree.allPanes where pane.tabs.contains(where: { $0.id == tabID }) {
                let focusBefore = focusSnapshot(of: session)
                tearDownClosingTabs([tabID])
                pane.removeTab(id: tabID)
                logger.info("closeTab removed tab=\(tabID, privacy: .public) pane=\(pane.id, privacy: .public) session=\(session.id, privacy: .public) paneTabsRemaining=\(pane.tabs.count)")
                if pane.tabs.isEmpty {
                    logger.info("closeTab pane=\(pane.id, privacy: .public) empty; removing from tree")
                    // Review round 1 (#0314): the pane is about to leave the
                    // tree without ever going through closePane — tear down
                    // its non-terminal content here directly, the same
                    // correction applied to removeSession above.
                    tearDownNonTerminalContent(in: [pane])
                    let treeEmptied = session.tree.removePane(id: pane.id)
                    if treeEmptied {
                        logger.info("closeTab tree empty for session=\(session.id, privacy: .public); removing session")
                        removeSession(id: session.id, fromCli: fromCli)
                    } else {
                        // #0337: this cascade had no post-remove focus fixup
                        // at all before — `closePane`'s hidden-pane backstop
                        // (below) must hold here too, not only on the
                        // `closePane` branch.
                        resolveHiddenFocusFallback(in: session)
                        notePassiveFocusMove(in: session, since: focusBefore)
                        tabsClosedHandler?(session)
                    }
                } else {
                    notePassiveFocusMove(in: session, since: focusBefore)
                    tabsClosedHandler?(session)
                }
                return
            }
        }
        logger.warning("closeTab tab=\(tabID, privacy: .public) not found in any session")
    }

    /// For a `.terminal` focused pane, closes its active Tab (kind-gated
    /// through `SessionRuntime.focusedTerminalPane`, #0315 review round 2,
    /// finding 2 — never the structural placeholder tab of a non-terminal
    /// pane). For a non-terminal focused pane there is no Tab bar and
    /// nothing for ⌘W to act on at the Tab level, so this closes the
    /// **Pane** itself instead (#0334) — otherwise the #0315 Tab-command
    /// gating left non-terminal panes with no keyboard/menu route to being
    /// closed at all. `refuseIfAppsLastPane: false` matches this path's
    /// existing lack of a cross-window last-pane guard (that guard exists
    /// only for the unattended XPC verb — see `AppStateStore
    /// .closePane(id:)`'s doc comment). Centralizing both branches here
    /// protects every caller (menu bar, `BattyShortcuts`' NSEvent monitor,
    /// Command Palette) in one place.
    public func closeFocusedTab() {
        guard let session = selectedSession else { return }
        if let pane = session.focusedTerminalPane {
            closeTab(id: pane.activeTabID)
        } else {
            closeNonTerminalPane(session.focusedPaneAnyKind.id)
        }
    }

    /// Title for the "Close Tab" menu item (`BattyCommands`' Tab menu),
    /// reflecting what `closeFocusedTab()`/`requestCloseFocusedTab()`
    /// actually do for the current focus (#0334) — "Close Tab" for a
    /// `.terminal` pane (unchanged), "Close Pane" otherwise, so the menu
    /// item never claims to close a Tab when it's about to close the
    /// Pane. Falls back to "Close Tab" when there's no selected session,
    /// matching the item's disabled state in that case.
    public var closeFocusedItemTitle: String {
        guard let session = selectedSession, session.focusedPaneAnyKind.kind != .terminal else {
            return closeTitle(of: selectedSession?.focusedPaneAnyKind.activeTab)
        }
        return String(localized: "Close Pane")
    }

    /// "Disconnect" only where a terminal goes on running on its server.
    func closeTitle(of tab: TabRuntime?) -> String {
        guard let tab, tab.isRemote else { return Self.closeTitle(for: .onlyCloses) }
        return Self.closeTitle(for: remoteCloseEffect(tab))
    }

    static func closeTitle(for effect: RemoteCloseEffect) -> String {
        effect == .disconnects ? ShortcutAction.disconnectRemoteTab.displayName : String(localized: "Close Tab")
    }

    /// The one close that may end a remote terminal, so only the user's own
    /// key, click or menu choice calls it (`TerminateCallAuditTests`).
    public func requestCloseTab(id tabID: UUID) {
        guard let location = locate(tabID: tabID), !isClosingWithOthers(tabID) else { return }
        if location.tab.isRemote, let remoteCloseHandler {
            guard pendingCloseRequest?.kind != .remoteTab(tabID: tabID) else { return }
            return remoteCloseHandler(tabID)
        }
        let activity = Self.activityToConfirm(of: location.tab)
        if let question = PendingCloseRequest.closing(tabID: tabID, title: TabTitleFormatter.chipTitle(for: location.tab), activity: activity) {
            ask(question)
        } else {
            closeTab(id: tabID)
        }
    }

    /// Closes a remote Tab and leaves its terminal running, without a question.
    /// False for a local Tab, whose terminal a close would end.
    @discardableResult
    func disconnectTab(id tabID: UUID) -> Bool {
        guard let location = locate(tabID: tabID), location.tab.isRemote else { return false }
        closeTab(id: tabID)
        return true
    }

    /// Close Other Tabs or the close of its Session is under way for it, or asks.
    private func isClosingWithOthers(_ tabID: UUID) -> Bool {
        closesSeveral.contains { !$0.isDropped && $0.list.tabIDs.contains(tabID) } || pendingCloseRequest?.group?.tabIDs.contains(tabID) == true
    }

    /// What closing `tab` would end. Nothing for a remote Tab: its terminal
    /// keeps running on its server.
    static func activityToConfirm(of tab: TabRuntime) -> ForegroundActivity {
        if tab.isRemote { return .idle }
        if let isBusy = tab.needsConfirmCloseOverride { return isBusy ? .running(program: nil) : .idle }
        return tab.localActivity
    }

    /// A second ⌘W before the question is on screen doesn't replace it.
    private func ask(_ request: PendingCloseRequest) {
        guard pendingCloseRequest?.kind != request.kind else { return }
        pendingCloseRequest = request
    }

    /// The question goes when what it asks about has closed by itself.
    private func dropAnsweredCloseQuestion() {
        guard let request = pendingCloseRequest else { return }
        let open = terminalTabs(for: request.kind)
        let isStillThere = if let group = request.group {
            open.contains { group.tabIDs.contains($0.id) }
        } else if let sessionID = request.kind.sessionID {
            sessions.contains { $0.id == sessionID }
        } else {
            !open.isEmpty
        }
        if !isStillThere { pendingCloseRequest = nil }
    }

    /// Same kind-gate as `closeFocusedTab()`, for the confirmation-routed
    /// close path (#0315 review round 2, finding 2) — this is the method
    /// the ⌘W keystroke (`BattyShortcuts.perform`), the menu bar's "Close
    /// Tab"/"Close Pane" and the Command Palette's `.closeTab` all call. A non-terminal focused pane has no live
    /// process to confirm against (no non-terminal pane spawns a PTY), so it routes straight to the same
    /// immediate pane-close `closeFocusedTab()` uses rather than going
    /// through a confirmation dialog with nothing to confirm (#0334).
    public func requestCloseFocusedTab() {
        guard let session = selectedSession else { return }
        if let pane = session.focusedTerminalPane {
            requestCloseTab(id: pane.activeTabID)
        } else {
            closeNonTerminalPane(session.focusedPaneAnyKind.id)
        }
    }

    /// Closes a non-terminal pane with `refuseIfAppsLastPane: false`
    /// (#0334's contract for a GUI-origin close) and `fromCli: false`
    /// (#0396) — shared by `closeFocusedTab()`/`requestCloseFocusedTab()`'s
    /// non-terminal branch (⌘W; `paneID` is always the focused pane there)
    /// and, via `AppStateStore.closeNonTerminalPane(id:)`, the non-terminal
    /// Pane header's close button (#0378's `PaneView.paneCloseButton`;
    /// `paneID` there is the button's own pane, which need not be
    /// focused). `closePane(id:refuseIfAppsLastPane:)` is
    /// `@discardableResult` and can in principle return anything but
    /// `.closed` (`.needsConfirmation` already logs its own refusal
    /// there; `.refusedLastPane` can't happen with `refuseIfAppsLastPane:
    /// false`; `.unknownPane` doesn't log anywhere). Logging any
    /// non-`.closed` outcome here means every caller can never become a
    /// silent no-op (#0334 review). Returns the outcome (rather than logging and
    /// discarding it here) so a caller with a user-facing surface — the
    /// close button — can represent a non-`.closed` result instead of
    /// silently swallowing it.
    @discardableResult
    public func closeNonTerminalPane(_ paneID: UUID) -> PaneCloseOutcome {
        let outcome = closePane(id: paneID, refuseIfAppsLastPane: false)
        if outcome != .closed {
            logger.notice("closeNonTerminalPane: pane=\(paneID, privacy: .public) outcome=\(String(describing: outcome), privacy: .public), expected .closed")
        }
        return outcome
    }

    public func requestCloseOtherTabs(paneID: UUID, keepingTabID: UUID) {
        guard let pane = sessions
            .flatMap({ $0.tree.allPanes })
            .first(where: { $0.id == paneID }) else { return }
        guard pane.tabs.contains(where: { $0.id == keepingTabID }) else { return }
        let list = CloseList(kind: .otherTabs(paneID: paneID, keepingTabID: keepingTabID), tabIDs: pane.tabs.map(\.id).filter { $0 != keepingTabID })
        if closeSeveralHandler?(list) == true { return }
        closeOrAsk(list)
    }

    /// Closes every Tab in `pane` except `keptTabID`, running the closed
    /// Tabs through `tearDownClosingTabs(_:)` first, as `closeTab` does.
    func closeOtherTabs(in pane: PaneRuntime, keeping keptTabID: UUID) {
        guard pane.tabs.contains(where: { $0.id == keptTabID }) else { return }
        defer { dropAnsweredCloseQuestion() }
        let victims = Set(pane.tabs.map(\.id)).subtracting([keptTabID])
        logger.info("closeOtherTabs pane=\(pane.id, privacy: .public) victims=\(victims.count, privacy: .public)")
        let session = sessions.first { $0.tree.allPanes.contains { $0 === pane } }
        let focusBefore = session.map(focusSnapshot(of:))
        tearDownClosingTabs(victims)
        pane.closeOtherTabs(keeping: keptTabID)
        if let session, let focusBefore {
            notePassiveFocusMove(in: session, since: focusBefore)
            tabsClosedHandler?(session)
        }
    }

    /// Which close sheet a remote sentence is added to.
    enum RemoteSentenceScope {
        case session
        case tabs
    }

    /// What a close question says of the Tabs that only disconnect. Nil for
    /// none.
    static func remoteKeepRunningSentence(count: Int, scope: RemoteSentenceScope) -> String? {
        guard count > 0 else { return nil }
        switch scope {
        case .session:
            return count == 1
                ? String(localized: "Its remote terminal keeps running.")
                : String(localized: "Its \(count) remote terminals keep running.")
        case .tabs:
            return count == 1
                ? String(localized: "The remote terminal keeps running.")
                : String(localized: "The \(count) remote terminals keep running.")
        }
    }

    public func confirmPendingClose() {
        guard let request = pendingCloseRequest else { return }
        pendingCloseRequest = nil
        if let group = request.group, !group.ending.isEmpty { return answerSeveral(request, .endAll) }
        switch request.kind {
        case .singleTab(let tabID):
            closeTab(id: tabID)
        case .remoteTab:
            remoteCloseConfirmHandler?(request)
        case .otherTabs, .session, .detach:
            closeListed(CloseList(kind: request.kind, tabIDs: request.group?.tabIDs ?? terminalTabs(for: request.kind).map(\.id)))
        }
    }

    private func answerSeveral(_ request: PendingCloseRequest, _ answer: CloseGroupDecision.Answer) {
        closeSeveralAnswerHandler?(request, answer)
    }

    /// Closes what the question is about and ends no terminal in which a program runs.
    func keepRunningPendingClose() {
        guard let request = pendingCloseRequest, request.canKeepRunning else { return }
        pendingCloseRequest = nil
        if case .remoteTab(let tabID) = request.kind {
            disconnectTab(id: tabID)
        } else {
            answerSeveral(request, .keepRunning)
        }
    }

    public func cancelPendingClose() {
        pendingCloseRequest = nil
    }

    public func confirmPendingRemoteEnd() {
        guard let request = pendingRemoteEnd else { return }
        pendingRemoteEnd = nil
        remoteEndHandler?(request)
    }

    public func cancelPendingRemoteEnd() {
        guard pendingRemoteEnd != nil else { return }
        pendingRemoteEnd = nil
    }

    public func confirmPendingTakeOver() {
        guard let request = pendingTakeOver else { return }
        pendingTakeOver = nil
        takeOverHandler?(request)
    }

    public func cancelPendingTakeOver() {
        guard pendingTakeOver != nil else { return }
        pendingTakeOver = nil
    }

    // MARK: - Pane create (#0331)

    /// Creates a new Pane of `kind`, split off the currently focused Pane in
    /// the selected Session along `direction` — the menu/Command
    /// Palette/shortcut counterpart to #0315's CLI
    /// `batty pane split --view <kind>`. `direction` defaults to
    /// `.horizontal`, matching the CLI's own default
    /// (`PaneSplitCommand.direction`'s "Defaults to horizontal"); callers
    /// that offer both directions (#0331's `splitHorizontal<Kind>` /
    /// `splitVertical<Kind>` action pairs) pass it explicitly, the same
    /// way `splitFocusedPane`/`splitFullDimension` already take an explicit
    /// `direction` for the terminal-only split actions.
    ///
    /// Routes through `SplitTree.splitPane(id:direction:kind:...)` directly
    /// — the same entry point `AppStateStore.splitPane(id:...)` forwards to
    /// for the XPC path (#0303: a menu-created typed pane obeys the same
    /// create machinery as a CLI-created one). Deliberately bypasses
    /// `AppStateStore.splitPane`'s cross-window search and
    /// `AppEventWatcher` notification, matching how the existing GUI split
    /// actions (`splitFocusedPane`/`splitFullDimension`, wired to the
    /// existing Pane menu items and their shortcuts) already behave: a
    /// GUI-driven split has the session in hand and does not emit a watch
    /// event today, typed or not.
    ///
    /// Returns `nil` when there is no selected Session (mirrors the
    /// existing split items' `.disabled(keyWindow?.selectedSession == nil)`
    /// gating) or when the focused Pane has since left the tree — both
    /// defensive, not expected in practice since `focusedPaneID` is always
    /// a Pane the tree itself vouches for.
    ///
    /// `contentFactory` forwards unchanged to `SplitTree.splitPane`'s own
    /// injection point — `nil` (production default) means "resolve the
    /// real conformer for `kind`," which is exactly what a menu/palette
    /// action must do (unlike #0315/#0334's tests, which pass
    /// `{ _ in nil }` to avoid triggering a kind's real `setUp()` — a real
    /// `FSEventStream`, subprocess, or sampling `Task` — as a side effect
    /// of testing unrelated dispatch/gating behavior).
    @discardableResult
    public func createPane(
        kind: PaneContentKind,
        direction: SplitDirection = .horizontal,
        contentFactory: (@MainActor (PaneContentKind) -> (any PaneContentLifecycle)?)? = nil
    ) -> PaneRuntime? {
        guard let tree = selectedSession?.tree else { return nil }
        // This always splits `selectedSession`'s own tree (the guard above),
        // so the Session is the selected one by construction, unlike
        // `AppStateStore.splitPane(id:...)`'s XPC path, which can target any
        // Session (#0349). The new Pane is effectively visible only when the
        // window is too.
        return tree.splitPane(id: tree.focusedPaneID, direction: direction, kind: kind, contentFactory: contentFactory, remoteViewsGateOpen: remoteViewsGate(), isSessionSelected: isWindowVisible)
    }

    // MARK: - Pane close (#0283)

    /// Ends every Tab's Terminal Session in `paneID` and removes the pane's
    /// region from its owning session's split tree, the sibling subtree
    /// taking over the space — deliberately distinct from `closeTab`, which
    /// ends one tab and removes the pane only when it was that pane's last
    /// tab. Reuses `closeTab`'s teardown primitives (`cleanUpBellState`,
    /// `TerminalHostStore.releaseTerminalView`, `SplitTree.removePane`,
    /// `removeSession`) so surface teardown and bell-state cleanup go
    /// through the same path regardless of entry point.
    ///
    /// `refuseIfAppsLastPane`: the caller (`AppStateStore`) has already
    /// counted every pane across every window and passes `true` only when
    /// `paneID` is the app's last one — see `PaneCloseOutcome.refusedLastPane`.
    /// Trusted as given rather than re-derived here: this window's own
    /// `sessions`/pane counts can't distinguish "the app's last pane" from
    /// "this window's last pane, but a sibling window still has sessions."
    ///
    /// `fromCli` (#0396) forwards to `removeSession(id:fromCli:)` when this
    /// close empties the owning Session's tree. Two production entry
    /// points: `AppStateStore.closePane(id:)` — the XPC `batty pane close`
    /// verb — passes `true`; `closeNonTerminalPane(_:)` (⌘W on a
    /// non-terminal pane, and #0378's non-terminal Pane close button via
    /// `AppStateStore.closeNonTerminalPane(id:)`) is the GUI path and
    /// keeps the default `false`.
    @discardableResult
    public func closePane(id paneID: UUID, refuseIfAppsLastPane: Bool, fromCli: Bool = false, force: Bool = false) -> PaneCloseOutcome {
        defer { dropAnsweredCloseQuestion() }
        for session in sessions {
            guard let pane = session.tree.allPanes.first(where: { $0.id == paneID }) else { continue }
            if !force, pane.tabs.contains(where: { $0.needsConfirmClose }) {
                logger.notice("closePane: refused pane=\(paneID, privacy: .public) reason=needs-confirmation")
                return .needsConfirmation
            }
            if refuseIfAppsLastPane {
                logger.notice("closePane: refused pane=\(paneID, privacy: .public) reason=last-pane-in-app")
                return .refusedLastPane
            }
            let tabIDs = Set(pane.tabs.map(\.id))
            let focusBefore = focusSnapshot(of: session)
            logger.info("closePane pane=\(paneID, privacy: .public) session=\(session.id, privacy: .public) tabs=\(tabIDs.count, privacy: .public)")
            tearDownClosingTabs(tabIDs)
            for tabID in tabIDs {
                TerminalHostStore.shared.releaseTerminalView(forTabID: tabID)
            }
            // A non-terminal pane's own resources (#0303/#0314) are torn
            // down before the pane leaves the tree, synchronously — not a
            // view's onDisappear (`docs/pane-view-lifecycle.md` §5). `nil`
            // for `.terminal` panes and any non-terminal kind without a
            // conformer yet, so this is a no-op there. `closePane` is only
            // one of three pane-removal paths (`removeSession`, `closeTab`
            // are the other two) — see `tearDownNonTerminalContent(in:)`.
            tearDownNonTerminalContent(in: [pane])
            let treeEmptied = session.tree.removePane(id: pane.id)
            if treeEmptied {
                logger.info("closePane tree empty for session=\(session.id, privacy: .public); removing session")
                removeSession(id: session.id, fromCli: fromCli)
            } else {
                resolveHiddenFocusFallback(in: session)
                notePassiveFocusMove(in: session, since: focusBefore)
                tabsClosedHandler?(session)
            }
            return .closed
        }
        return .unknownPane
    }

    /// #0256 binds "never leave focus on a hidden pane" — full stop.
    /// `SplitTree.removePane`'s recency-based successor chain (#0337)
    /// already guarantees a *visible* successor whenever any visible pane
    /// survives in the session (history, then the sibling subtree, then a
    /// full-tree scan for any visible leaf — only the absolute last resort,
    /// `firstLeafPaneID`, ignores `isHidden`). So reaching this guard with
    /// `focused.isHidden == true` implies `session.tree.visiblePanes` is
    /// already empty — there is no "move to some other visible pane"
    /// branch to take, only un-hiding `focused` itself so the session isn't
    /// rendered blank (#0256's "≥1 visible pane" rule). Un-hiding is
    /// Runtime-layer work (`TerminalHostStore` shown state, content
    /// lifecycle via `showPane`), which is why this lives here rather than
    /// inside `SplitTree` itself.
    ///
    /// Shared by both pane-removal routes that can leave `focusedPaneID`
    /// dangling on a hidden pane — `closePane` above and the `closeTab`
    /// last-Tab cascade, which had no such fixup at all before #0337.
    private func resolveHiddenFocusFallback(in session: SessionRuntime) {
        guard let focused = session.tree.allPanes.first(where: { $0.id == session.tree.focusedPaneID }),
              focused.isHidden else { return }
        logger.notice("resolveHiddenFocusFallback: session=\(session.id, privacy: .public) left with no visible panes; un-hiding focusedPaneID=\(focused.id, privacy: .public)")
        showPane(id: focused.id)
    }

    /// Tears down every non-terminal pane's own content (#0303/#0314) for
    /// each pane in `panes` — the one release step every pane-removal path
    /// must run before (or as) the pane leaves its Session's tree, per
    /// `docs/pane-view-lifecycle.md` §5.
    ///
    /// **Three call sites, not one.** An earlier round of this design
    /// asserted `closePane` was "the single choke point every close path
    /// funnels through" — review round 1 found that false in this tree:
    /// `removeSession` (the sidebar's "close session" control) runs its
    /// own `releaseTerminalView` sweep and never calls `closePane`, and
    /// `closeTab` calls `SplitTree.removePane` directly when a pane's last
    /// Tab closes. Both are production-reachable for a `.systemMetrics`
    /// pane (every `PaneRuntime` holds at least one `TabRuntime`,
    /// `PaneRuntime.init`'s precondition) — closing a Session or the one
    /// tab in a metrics pane through either path left `tearDown()` never
    /// called, so `lifecyclePhase` stayed `.active` and the 1 Hz sampling
    /// `Task` kept running (sweeping ~800 pids, opening the SMC connection
    /// every tick) until `[weak self]` happened to let ARC free the
    /// conformer — exactly the ARC-timing dependence
    /// `PaneContentLifecycle.tearDown()`'s contract forbids relying on.
    /// All three call sites (`closePane`, `removeSession`, `closeTab`) now
    /// funnel through this one helper instead of each re-deriving the
    /// release step.
    ///
    /// Safe to call more than once for the same pane — `tearDown()` is
    /// idempotent (`PaneLifecycleController`'s `.tornDown → .tearDown`
    /// transition is a `.noOp`) — which matters here because `closeTab`
    /// tears its pane down directly and then may call `removeSession`,
    /// whose own sweep no longer finds that pane (already removed from the
    /// tree) but would be harmless even if it did.
    private func tearDownNonTerminalContent(in panes: some Sequence<PaneRuntime>) {
        for pane in panes {
            pane.content?.tearDown()
        }
    }

    /// Tears down every non-terminal pane's content across every Session in
    /// this window — the release step the *window* closing (not any single
    /// pane or Session) must still run. `closePane`/`removeSession`/
    /// `closeTab` all cover a pane or a Session going away individually;
    /// none of them run when the window itself closes with Sessions still
    /// in it (`RootWindowView.windowWillClose`) or when the whole app
    /// quits (`BattyAppDelegate.applicationWillTerminate`, which reaches
    /// every window via `AppStateStore.windows`). Found missing by #0313's
    /// reviewer (that kind's own conformer orphans child processes onto
    /// launchd through the same two gaps) and folded into this round's
    /// shared wiring rather than fixed once per kind.
    public func tearDownAllPaneContent() {
        for session in sessions {
            tearDownNonTerminalContent(in: session.tree.allPanes)
        }
    }

    /// Quit-path variant of `tearDownAllPaneContent()` —
    /// `BattyAppDelegate.applicationWillTerminate` calls this one instead.
    /// A conformer may defer part of its release work to a background task
    /// (`LMStudioDashboardPaneContent`'s subprocess reap, #0354;
    /// `GitStatusPaneContent`'s, #0422) so that `tearDown()` itself doesn't
    /// block whatever called it; that's the right trade for every other
    /// caller of `tearDownAllPaneContent()` (window close), but not for
    /// quitting, where the app process exits shortly after this returns
    /// and a still-pending background task may never run at all.
    /// `DeferredTeardownWaiting` is the opt-in a conformer uses to say
    /// "wait for me synchronously here instead" — a brief block during
    /// quit is harmless; a silently orphaned subprocess is not. Every
    /// conformer's `SIGTERM`s were already sent before `tearDown()`
    /// returned (per pane, per session, above), so cooperative children
    /// cost nothing extra here; the worst case is bounded per conformer
    /// (`LMStudioDashboardPaneContent`: ≈2s across its two streams if both
    /// ignore `SIGTERM`; `GitStatusPaneContent`: ≈0.6s (`0.3s bound +
    /// min(0.3s, 0.5s) SIGKILL escalation`) per tracked `git` subprocess —
    /// a scan and a `diff` can overlap, so more than one may need reaping,
    /// see `DeferredTeardownWaiting`'s own doc comment) and this loop pays
    /// that cost once per pane, sequentially — not a shared deadline
    /// across every pane in the window.
    public func tearDownAllPaneContentSynchronouslyForQuit() {
        tearDownAllPaneContent()
        for session in sessions {
            for pane in session.tree.allPanes {
                (pane.content as? DeferredTeardownWaiting)?.waitForDeferredTeardown()
            }
        }
    }

    // MARK: - Pane focus

    /// Marks the pane with `id` as the focused pane in its owning session.
    /// No-op if the pane id doesn't belong to any session in the window.
    /// Does not change the selected session — cross-session focus moves
    /// belong to `jumpToBellEntry` / sidebar selection.
    public func focusPane(id: UUID) {
        for session in sessions {
            if session.tree.allPanes.contains(where: { $0.id == id }) {
                // Idempotent: callers legitimately re-assert the current pane
                // (chip selection, repeated clicks in the focused terminal).
                // An equal `UUID` write wouldn't notify anyway; the guard keeps
                // those re-asserts out of the focus log.
                if session.tree.focusedPaneID != id {
                    logger.debug("focusPane: \(session.tree.focusedPaneID, privacy: .public) -> \(id, privacy: .public)")
                    session.tree.focusedPaneID = id
                } else if session.focusedPaneAnyKind.kind != .terminal, let tab = session.focusedPaneAnyKind.activeTab {
                    // The setter asks for nothing when the focus stays, but a
                    // terminal can have the keyboard by a way the model never saw.
                    requestTerminalFocus(tab, inSession: session.id)
                }
                return
            }
        }
    }

    /// Focus the pane that owns the tab with `tabID`. The model-side
    /// follow-up to a user click on a terminal: `TerminalClickFocusMonitor`
    /// resolves the clicked `AppTerminalView` to its tab and calls this so
    /// the click is the single declared writer for the AppKit-initiated
    /// focus direction (#0230). No-op if no pane owns the tab.
    public func focusPane(containingTabID tabID: UUID) {
        for session in sessions {
            for pane in session.tree.allPanes where pane.tabs.contains(where: { $0.id == tabID }) {
                focusPane(id: pane.id)
                if locate(tabID: tabID)?.isFocused == true {
                    visitFocusedTab()
                }
                return
            }
        }
    }

    /// Cmd-Option-arrow focus move. A visit only when focus moved.
    public func focusPane(adjacent direction: PaneFocusDirection) {
        guard let session = selectedSession else { return }
        let previous = session.tree.focusedPaneID
        session.focusPane(adjacent: direction)
        if session.tree.focusedPaneID != previous {
            visitFocusedTab()
        }
    }

    public func selectTabInFocusedPane(at index: Int) {
        guard let pane = selectedSession?.focusedTerminalPane,
              pane.tabs.indices.contains(index)
        else { return }
        pane.selectTab(at: index)
        visitFocusedTab()
    }

    public func selectNextTabInFocusedPane() {
        guard let pane = selectedSession?.focusedTerminalPane else { return }
        let previous = pane.activeTabID
        pane.selectNextTab()
        if pane.activeTabID != previous { visitFocusedTab() }
    }

    public func selectPreviousTabInFocusedPane() {
        guard let pane = selectedSession?.focusedTerminalPane else { return }
        let previous = pane.activeTabID
        pane.selectPreviousTab()
        if pane.activeTabID != previous { visitFocusedTab() }
    }

    // MARK: - Session selection visibility

    /// Pushes which terminals are shown (#0605) to the (at most) two
    /// Sessions a `selectedSessionID` write crosses: none of the deselected
    /// Session's, and in the selected Session each non-hidden terminal Pane's
    /// active Tab. The same two Sessions get their `isSelected`, which the
    /// Sidebar rows read; this is its only writer. Called from that
    /// property's `didSet` and from `init`, never from a view, so hiding the
    /// outgoing terminals (and the first responder change that comes with
    /// it) happens in the selection action, not in SwiftUI's layout pass.
    /// Not gated on `isWindowVisible`: window occlusion is
    /// `TerminalHostStore`'s other input. A Session already removed from
    /// `sessions` is skipped; `removeSession` released its Tabs.
    /// Also points the selected tree's `focusIntentHandler` at
    /// `requestTerminalFocus` and clears the deselected tree's.
    private func applyTerminalVisibility(deselecting previousID: UUID?, selecting newID: UUID?) {
        let store = TerminalHostStore.shared
        if let previousID, let previous = sessions.first(where: { $0.id == previousID }) {
            previous.tree.isInSelectedSession = false
            previous.isSelected = false
            previous.tree.focusIntentHandler = nil
            for pane in previous.tree.allPanes where pane.kind == .terminal {
                for tab in pane.tabs {
                    store.setTabShown(false, forTabID: tab.id)
                }
            }
        }
        if let newID, let selected = sessions.first(where: { $0.id == newID }) {
            selected.tree.isInSelectedSession = true
            selected.isSelected = true
            selected.tree.focusIntentHandler = { [weak self, weak tree = selected.tree] tab in
                self?.requestTerminalFocus(tab, inSession: tree?.sessionID)
            }
            for pane in selected.tree.allPanes where pane.kind == .terminal {
                for tab in pane.tabs {
                    store.setTabShown(!pane.isHidden && tab.id == pane.activeTabID, forTabID: tab.id)
                }
            }
        }
    }

    /// Delivers the non-selected-Session visibility fact (#0349) to every
    /// non-terminal Pane content in the (at most) two Sessions a
    /// `selectedSessionID` write crosses. Called only from that property's
    /// `didSet`, never from a view. The newly selected Session resumes only
    /// while the window is visible (`isWindowVisible`); otherwise
    /// `setWindowVisible(true)` resumes it later.
    ///
    /// Looks each id up in `sessions` rather than trusting a caller-held
    /// reference, so a Session already removed from `sessions` (e.g.
    /// `removeSession` removes it, then reassigns `selectedSessionID`
    /// away from it) is silently skipped — its panes' content was already
    /// torn down by `removeSession`, and a `setVisible` call after
    /// `tearDown()` would be a `.rejected` transition
    /// (`PaneLifecycleStateMachine`), not a harmless no-op.
    ///
    /// Only sweeps `!pane.isHidden` panes both directions: a Pane already
    /// hidden via `hidePane` must stay suspended regardless of which
    /// Session is selected (its content was already suspended when it was
    /// hidden, and `showPane` — not this sweep — is what resumes it, and
    /// only when its Session is selected). `setVisible` is idempotent by
    /// contract, so this composes safely with `hidePane`/`showPane` even
    /// where the two paths could otherwise overlap.
    private func applySelectionVisibility(deselecting previousID: UUID?, selecting newID: UUID?) {
        if let previousID, let previous = sessions.first(where: { $0.id == previousID }) {
            for pane in previous.tree.allPanes where !pane.isHidden {
                pane.content?.setVisible(false)
            }
        }
        if isWindowVisible, let newID, let selected = sessions.first(where: { $0.id == newID }) {
            for pane in selected.tree.allPanes where !pane.isHidden {
                pane.content?.setVisible(true)
            }
        }
    }

    /// The selection effects `selectedSessionID`'s `didSet` runs after
    /// `applySelectionVisibility`. When the selection became nil, only the
    /// clipboard deny can apply.
    private func applySelectionEffects(deselecting previousID: UUID?) {
        // #0390 round 2, B3: deny a clipboard confirmation left pending on
        // the Session being navigated away from. The dialog's own dismiss
        // handler can't: it reads the newly selected Session. A Session
        // already removed from `sessions` is skipped.
        if let previousID, let previous = sessions.first(where: { $0.id == previousID }),
           let pending = previous.pendingClipboardConfirmation {
            previous.cancelPendingClipboardConfirmation(pending)
        }
        guard selectedSession != nil else { return }
        focusSelectedTerminal()
        markFrontTabSeenIfLooking()
        selectionThemeHandler?(self)
    }

    /// The selected Session's focused Pane and its active Tab, taken before
    /// a close or hide so `notePassiveFocusMove` can tell whether it moved.
    private func focusSnapshot(of session: SessionRuntime) -> [UUID] {
        [session.tree.focusedPaneID, session.focusedPaneAnyKind.activeTabID]
    }

    /// Marks the Tab that a close or hide left in front seen, when `session`
    /// is still the selected Session and its focus moved since `before`.
    /// Not a visit (#0556): its rows stay in the Bell Feed.
    private func notePassiveFocusMove(in session: SessionRuntime, since before: [UUID]) {
        guard session.id == selectedSessionID, focusSnapshot(of: session) != before else { return }
        markFrontTabSeenIfLooking()
    }

    private func markFrontTabSeenIfLooking() {
        if let passiveFocusHandler {
            passiveFocusHandler(self)
        } else {
            markActiveTabSeen()
        }
    }

    // MARK: - Pane hide / show

    /// Hides the pane with `id`. No-op when the pane is already hidden or when
    /// it is the last visible pane in its session (the ≥1 visible invariant).
    /// When the focused pane is hidden, moves focus to the pane that closing it
    /// would focus: the last used visible one, else its visible neighbor.
    public func hidePane(id: UUID) {
        for session in sessions {
            guard let pane = session.tree.allPanes.first(where: { $0.id == id }) else { continue }
            guard !pane.isHidden else { return }
            guard session.tree.visiblePanes.count > 1 else {
                logger.notice("hidePane: refused id=\(id, privacy: .public) — last visible pane in session")
                return
            }
            let focusBefore = focusSnapshot(of: session)
            // Move focus before hiding so `focusedPaneID` never references a hidden pane.
            if session.tree.focusedPaneID == id, let successor = session.tree.focusSuccessor(hiding: id) {
                session.tree.focusedPaneID = successor
            }
            pane.isHidden = true
            session.tree.notePaneVisibilityChanged()
            // Expand the session's sidebar pane list so the just-hidden
            // pane's restore control is reachable without hunting (#0258).
            session.isPaneListExpanded = true
            // Mark every Tab not shown, which hides its terminal view without
            // releasing it, here in the action rather than from a view
            // (#0256, #0605). The placeholder unmounts while the Pane is
            // hidden, so its frame is forgotten too: `showPane` marks the
            // active Tab shown, and the remounted placeholder's first frame
            // reveals it instead of a flash at the old frame.
            //
            // Kind-gated (#0315): a non-terminal Pane's Tab never mounts a
            // `TerminalPlaceholderView` and never has a terminal view.
            if pane.kind == .terminal {
                for tab in pane.tabs {
                    TerminalHostStore.shared.setTabShown(false, forTabID: tab.id)
                    TerminalHostStore.shared.forgetFrame(forTabID: tab.id, arrangement: session.tree.arrangement)
                }
            }
            // Non-terminal content (#0303/#0314): suspend periodic
            // sampling/watching to zero cost while hidden, driven directly
            // here rather than from a view's unmount for the same reason
            // the terminal hide above is — `docs/pane-view-lifecycle.md`
            // §5. `nil` for `.terminal` panes, so this is a no-op there.
            pane.content?.setVisible(false)
            notePassiveFocusMove(in: session, since: focusBefore)
            return
        }
    }

    /// Un-hides the pane with `id`. No-op when the pane is already visible.
    public func showPane(id: UUID) {
        for session in sessions {
            guard let pane = session.tree.allPanes.first(where: { $0.id == id }) else { continue }
            guard pane.isHidden else { return }
            pane.isHidden = false
            session.tree.notePaneVisibilityChanged()
            // Terminal (#0605): the action marks the active Tab shown, only
            // in the selected Session; the remounted placeholder's first
            // frame reveals it.
            if pane.kind == .terminal && session.id == selectedSessionID {
                TerminalHostStore.shared.setTabShown(true, forTabID: pane.activeTabID)
            }
            // Non-terminal content (#0303/#0314): resume and perform one
            // immediate refresh, matching `docs/pane-view-lifecycle.md`
            // §4's "showing resumes and refreshes" rule. A non-terminal
            // conformer has no remount to lean on since it isn't torn down
            // and rebuilt by SwiftUI churn — so this call site drives it
            // explicitly rather than leaving it to a view lifecycle event
            // that may not fire.
            // Gated on session selection (#0349): un-hiding a Pane that
            // lives in a non-selected Session must not resume it — only
            // `applySelectionVisibility` (via `selectedSessionID`'s
            // `didSet`) resumes it, once its Session actually becomes
            // selected. Nor while the window is occluded: `setWindowVisible`
            // resumes it when the window can be seen again.
            if session.id == selectedSessionID && isWindowVisible {
                pane.content?.setVisible(true)
            }
            return
        }
    }

    // MARK: - Navigation

    public func jumpToTab(sessionID: UUID, tabID: UUID) {
        guard let session = sessions.first(where: { $0.id == sessionID }),
              let pane = session.tree.allPanes.first(where: { $0.tabs.contains(where: { $0.id == tabID }) }),
              let oldPane = session.tree.allPanes.first(where: { $0.id == session.tree.focusedPaneID }),
              let oldTab = oldPane.tabs.first(where: { $0.id == oldPane.activeTabID })
        else { return }

        let oldActiveTabTitle = oldTab.titleOverride ?? ""

        // Same #0256 invariant as `jumpToBellEntry`: un-hide the pane before
        // navigating to it, so `focusedPaneID` never references a hidden pane.
        if pane.isHidden {
            showPane(id: pane.id)
        }

        session.tree.focusedPaneID = pane.id
        pane.activeTabID = tabID
        selectedSessionID = session.id

        if let newTab = pane.tabs.first(where: { $0.id == tabID }) {
            let newActiveTabTitle = newTab.titleOverride ?? ""

            // #0145: notify the active XPC watchers of an active-tab change.
            let event = WatchEventPayload(
                type: "active_tab_changed",
                sessionID: session.id,
                targetPaneID: pane.id,
                oldTabTitle: oldActiveTabTitle,
                newTabTitle: newActiveTabTitle
            )
            AppEventWatcher.shared.send(eventType: event.type, payload: event)
        }
        visitFocusedTab()
    }

    /// Whether `jumpToBellEntry` would find the row's Session, Pane and Tab.
    func canJumpToBellEntry(_ entry: BellFeedEntry) -> Bool {
        guard let session = sessions.first(where: { $0.id == entry.sessionID }),
              let pane = session.tree.allPanes.first(where: { $0.id == entry.paneID })
        else { return false }
        return pane.tabs.contains(where: { $0.id == entry.tabID })
    }

    public func jumpToBellEntry(_ entry: BellFeedEntry) {
        guard let session = sessions.first(where: { $0.id == entry.sessionID }),
              let pane = session.tree.allPanes.first(where: { $0.id == entry.paneID }),
              pane.tabs.contains(where: { $0.id == entry.tabID })
        else { return }
        // Un-hide the pane before navigating to it — a bell from a hidden
        // pane's surface must be reachable via the feed (#0256). Route
        // through showPane so any future host-side wiring stays in one place.
        if pane.isHidden {
            showPane(id: pane.id)
        }
        session.tree.focusedPaneID = pane.id
        pane.activeTabID = entry.tabID
        selectedSessionID = session.id
        visitFocusedTab()
    }

    /// A Reminder returns the user to the Session as they left it, so unlike
    /// a bell it selects the Session and leaves the focused Pane and active
    /// Tab alone: a Reminder belongs to the Session, not to whatever was
    /// focused when it fired.
    public func jumpToReminderSession(_ sessionID: UUID) {
        guard sessions.contains(where: { $0.id == sessionID }) else { return }
        selectedSessionID = sessionID
        visitFocusedTab()
    }

    // MARK: - Bell state (per-window tab-level counters)

    /// A user visit to the focused Tab of the selected Session: marks its
    /// rows seen, then removes every row for that Tab from the Bell Feed
    /// except a permission prompt's, which stays as read until the prompt is
    /// gone, and the Session's fired Reminder from its list (#0556). Call only from event-origin navigation (Sidebar clicks,
    /// Cmd-1..9, terminal and chip clicks, Pane/Tab navigation commands,
    /// Open Quickly, Feed jumps, CLI focus verbs, Open Project on an open
    /// Project), never from view-update code: focus that lands somewhere
    /// because something closed goes through `markActiveTabSeen()` only.
    public func visitFocusedTab() {
        guard let session = selectedSession else { return }
        firedReminders.remove(sessionID: session.id)
        guard let pane = session.focusedTerminalPane else { return }
        markActiveTabSeen()
        bellFeed.removeEntries(matchingTabIDs: [pane.activeTabID])
    }

    /// The passive mark: marks the focused Tab's rows seen and never removes
    /// them. Runs from `applySelectionEffects` (every `selectedSessionID`
    /// write) and `notePassiveFocusMove` (close- and hide-driven focus
    /// moves), both only when the user is looking at the window
    /// (`passiveFocusHandler`), and from `visitFocusedTab()`. Real visits go
    /// through `visitFocusedTab()` (#0556).
    public func markActiveTabSeen() {
        markSelectedSessionFiredReminderSeen()
        markFrontTabBellsSeen()
    }

    /// The bell half of `markActiveTabSeen()`, for the user coming back to
    /// the window (`AppStateStore.noteUserLooked(at:)`), which must leave a
    /// due Reminder unread. Writes nothing when nothing is unread.
    func markFrontTabBellsSeen() {
        // `focusedTerminalPane`, not `focusedPaneAnyKind` (#0332 B3): this
        // reads `.activeTabID` (and, below, `.tabs`) to clear bell entries
        // for the now-focused tab. A non-terminal pane's placeholder Tab
        // can never carry a real bell entry (only a live surface fires
        // OSC 9 / BEL, and the placeholder never gets one —
        // `PaneRuntime.kind`'s doc comment), so the lookup was already a
        // guaranteed no-op there; resolving through the kind-aware accessor
        // makes that explicit instead of incidental.
        guard let session = selectedSession, let pane = session.focusedTerminalPane else { return }
        let tabID = pane.activeTabID
        bellFeed.userReturned(toTabID: tabID)
        let entriesToClear = bellFeed.entries.filter { $0.tabID == tabID && !$0.seen }
        for entry in entriesToClear {
            if let cleared = bellFeed.markSeen(id: entry.id) {
                decrementUnseen(for: cleared)
            }
        }
        guard let tab = pane.tabs.first(where: { $0.id == tabID }) else { return }
        guard tab.unseenBellCount > 0 else { return }
        let residual = tab.unseenBellCount
        tab.unseenBellCount = 0
        pane.unseenBellCount = max(0, pane.unseenBellCount - residual)
        session.unseenBellCount = max(0, session.unseenBellCount - residual)
    }

    /// Selecting a Session is how the user acknowledges its due Reminder.
    /// Runs before `markFrontTabBellsSeen`'s Pane guard, because a Reminder
    /// belongs to the Session, not to whichever Pane is focused.
    private func markSelectedSessionFiredReminderSeen() {
        guard let sessionID = selectedSessionID else { return }
        firedReminders.markSeen(sessionID: sessionID)
    }

    // MARK: - Internal helpers (accessible within BattyKit module)

    /// Resolved location of a tab across this window's sessions and panes.
    /// Internal so `AppStateStore`'s bell routing can use it without a separate
    /// lookup.
    struct BellLocation {
        let session: SessionRuntime
        let pane: PaneRuntime
        let tab: TabRuntime
        let isFocused: Bool
    }

    func locate(tabID: UUID) -> BellLocation? {
        for session in sessions {
            for pane in session.tree.allPanes {
                guard let tab = pane.tabs.first(where: { $0.id == tabID }) else { continue }
                let isFocused = session.id == selectedSessionID
                    && session.tree.focusedPaneID == pane.id
                    && pane.activeTabID == tab.id
                return BellLocation(session: session, pane: pane, tab: tab, isFocused: isFocused)
            }
        }
        return nil
    }

    /// Increments unseen counters when `isFocused` is false. Standard path
    /// for within-window unseen propagation.
    func propagateUnseen(at location: BellLocation) {
        guard !location.isFocused else { return }
        location.tab.unseenBellCount += 1
        location.pane.unseenBellCount += 1
        location.session.unseenBellCount += 1
    }

    /// Increments unseen counters regardless of `location.isFocused`.
    /// Called by `AppStateStore` when the entry was determined unseen at
    /// the cross-window level (owning window not key, or tab not focused)
    /// — the `isFocused` guard in `propagateUnseen(at:)` must not run here.
    func propagateUnseenForced(at location: BellLocation) {
        location.tab.unseenBellCount += 1
        location.pane.unseenBellCount += 1
        location.session.unseenBellCount += 1
    }

    /// Decrements by `entry.repeatCount`, not by 1. #0298: a collapsed
    /// entry represents `repeatCount` raw bell occurrences, each of which
    /// called `propagateUnseenForced` once when it arrived — so clearing
    /// the one feed row that absorbed all of them must release all of them,
    /// or the tab/pane/session sidebar counters (`SessionSidebarView`'s
    /// numeric badges) would stay permanently inflated by `repeatCount - 1`
    /// after every mark-seen path that isn't `markActiveTabSeen` (which
    /// already resets straight to 0 as a separate residual-drift guard).
    /// Non-collapsed entries have `repeatCount == 1`, so this is a
    /// straight extension of the pre-#0298 behavior, not a change to it.
    func decrementUnseen(for entry: BellFeedEntry) {
        let amount = max(1, entry.repeatCount)
        for session in sessions where session.id == entry.sessionID {
            session.unseenBellCount = max(0, session.unseenBellCount - amount)
            for pane in session.tree.allPanes where pane.id == entry.paneID {
                pane.unseenBellCount = max(0, pane.unseenBellCount - amount)
                for tab in pane.tabs where tab.id == entry.tabID {
                    tab.unseenBellCount = max(0, tab.unseenBellCount - amount)
                }
            }
        }
    }

    /// The one per-Tab teardown every close path runs before its Tabs leave
    /// the model: their Bell Feed rows and unseen counts (`tabsClosingHandler`
    /// moves those of permission prompts elsewhere), an End Remote
    /// Terminal sheet asking about one of them, then their AI Tab-name
    /// suggestions. Terminal view release and non-terminal content
    /// teardown stay with each path's structural step. Called by `closeTab`,
    /// `closeOtherTabs(in:keeping:)`, `closePane`, `removeSession` and
    /// `tearDownForWindowClose()`.
    func tearDownClosingTabs(_ tabIDs: Set<UUID>, withSessions: Bool = false) {
        guard !tabIDs.isEmpty else { return }
        isClosingSessions = withSessions
        defer { isClosingSessions = false }
        cleanUpBellState(forTabIDs: tabIDs)
        if let tabID = pendingRemoteEnd?.tabID, tabIDs.contains(tabID) {
            pendingRemoteEnd = nil
        }
        if let tabID = pendingTakeOver?.tabID, tabIDs.contains(tabID) {
            pendingTakeOver = nil
        }
        tabsClosingHandler?(tabIDs)
    }

    /// Everything the Window's model owns that must stop when its NSWindow
    /// closes with Sessions still in it: every Tab through
    /// `tearDownClosingTabs(_:)`, every Session's name suggestion, non-terminal
    /// Pane content, then terminal views. Leaves `sessions` untouched, so no
    /// `onAllSessionsClosed` fires from inside `windowWillClose`.
    public func tearDownForWindowClose() {
        let allTabIDs = Set(sessions.flatMap { session in
            session.tree.allPanes.flatMap { $0.tabs.map(\.id) }
        })
        // The Tabs stay in the model, so an answer that came later would still find its terminal.
        pendingCloseRequest = nil
        for run in closesSeveral { run.drop() }
        tearDownClosingTabs(allTabIDs, withSessions: true)
        for session in sessions {
            sessionClosingHandler?(session.id)
        }
        tearDownAllPaneContent()
        for tabID in allTabIDs {
            TerminalHostStore.shared.releaseTerminalView(forTabID: tabID)
        }
        TerminalSurfaceFocuser.forgetWindow(id)
    }

    /// Leaves the rows and counts of permission prompts, which
    /// `tabsClosingHandler` moves off the Tabs.
    func cleanUpBellState(forTabIDs tabIDs: Set<UUID>) {
        let removed = bellFeed.removeEntries(matchingTabIDs: tabIDs)
        for entry in removed where !entry.seen {
            decrementUnseen(for: entry)
        }
    }

    // MARK: - Private helpers
}

public enum RemoteSheet: Identifiable, Equatable, Sendable {
    /// `paneID` is the Pane the Tab opens in (nil: the focused one);
    /// `folder` seeds the sheet's Folder field.
    case newTerminal(preselectedPin: String?, paneID: UUID? = nil, folder: String = "")
    /// Open on Server's selector: `servers` in menu order.
    case openProjectOnServer(projectID: UUID, servers: [RemoteServerRef], preselectedPin: String)

    public var id: String {
        switch self {
        case .newTerminal: "newTerminal"
        case .openProjectOnServer: "openProjectOnServer"
        }
    }
}
