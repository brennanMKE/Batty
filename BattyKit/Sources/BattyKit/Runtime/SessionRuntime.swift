// SessionRuntime.swift

import AppKit
import Foundation
import GhosttyTerminal
import Observation

@Observable
public final class SessionRuntime: Identifiable {
    public let id: UUID
    public var title: String
    public let tree: SplitTree
    public internal(set) var unseenBellCount: Int = 0
    public var notificationsMuted: Bool = false
    /// `true` once the user has explicitly renamed the session via the
    /// sidebar rename action. Auto-derivation paths (project-name from
    /// CWD, name-cache lookups) check this and skip the rewrite — a
    /// user-set name pins permanently. See `#0089`.
    public var titleOverride: Bool = false
    /// Name of the Theme `AppStateStore.applyTerminalTheme` last pushed to
    /// this Session's terminal Tabs. Its only writer is that method.
    /// `applySelectionTheme` reads it to skip re-theming when the effective
    /// Theme is unchanged. Not observed: no view reads it.
    @ObservationIgnored var appliedTerminalThemeName: String?

    /// This Session's Theme override, per appearance. An unset or unknown
    /// slot follows the global `ThemePreference`. A Project restores it at
    /// open and Update Project captures it; the terminal layout snapshot
    /// (`HostLayoutSnapshot`) keeps it across a restart.
    public var themeOverride: ThemePair? = nil {
        didSet { tree.setSessionThemeOverride(themeOverride) }
    }
    /// This Session's terminal background. `nil` follows the app-wide default;
    /// a non-nil value is complete, and a Pane's own override still beats it.
    /// A Project restores it at open and Update Project captures it; the
    /// terminal layout snapshot keeps it across a restart.
    public private(set) var backgroundOverride: TerminalBackgroundSettings?
    /// The decoded image of ``backgroundOverride``, drawn once behind this
    /// Session's Panes. Kept while the Session has it, selected or not, so a
    /// switch has nothing to decode. The previous image stays until a new one
    /// is decoded; `nil` for a missing or broken file.
    private(set) var spanningPicture: SpanningPicture?
    @ObservationIgnored var spanningPictures = SpanningPictureStore.shared
    /// A seam: tests may not write the stored global Theme.
    @ObservationIgnored var hasThemeInEffect: (ThemePair?) -> Bool = {
        ThemePreference.effectiveTheme(override: $0, isDark: NSApp?.effectiveAppearance.isDark ?? true) != nil
    }
    /// The decode in progress. Internal so tests can await it.
    @ObservationIgnored private(set) var pictureLoad: Task<Void, Never>?
    /// The Session opened without its Project's image (missing, rejected or
    /// not yet downloaded). While set, Update Project keeps the stored image
    /// and an arriving one is applied. Device state: a background write
    /// clears it, but not one that changes only the other settings. Observed, because the background sheet shows it.
    var pendingProjectImage = false
    /// Which image that is, as far as it is known. Read through
    /// `SplitTree.waitedSessionImage`, which ignores it while nothing is waited for.
    @ObservationIgnored var waitedProjectImage: ProjectTabImage?
    @ObservationIgnored var arrivedProjectImagePath: String?
    /// The startup command set this Session's open approved and ran; nil
    /// for a restored Session or an open that ran none. Not persisted.
    @ObservationIgnored var startupCommandsHashRun: String?
    /// Whether that open ran them on a server.
    @ObservationIgnored var startupCommandsRanOnServer = false
    /// Why the Project's image was left out at open, for the Sidebar row. Ends
    /// when the background changes.
    public internal(set) var projectBackgroundImageProblem: BackgroundImageState?
    /// Whether the sidebar shows this session's pane rows. Collapsed by
    /// default; `WindowRuntime.hidePane` expands it so a just-hidden pane's
    /// restore control is always reachable (#0258). Not persisted.
    public var isPaneListExpanded: Bool = false
    /// Whether this is its window's selected Session. Written only by
    /// `WindowRuntime.applyTerminalVisibility`, for the (at most) two Sessions
    /// a selection change crosses, and read by the Sidebar row, so a switch
    /// invalidates those two rows rather than every row comparing itself
    /// against the window's `selectedSessionID`.
    public internal(set) var isSelected: Bool = false
    /// Index into `SessionColor.allCases`. Assigned by `WindowRuntime`'s
    /// least-used round-robin at creation and stable for the Session's
    /// lifetime unless the user explicitly picks a color (#0336, via
    /// `WindowRuntime.setSessionColor(id:to:)`). A plain `Int`, not
    /// `SessionColor` itself, so a future persisted Session (`Concepts.md`:
    /// "Persisted: nothing" today) stores a trivially codable value.
    public var colorIndex: Int
    /// `true` once the user has explicitly chosen this Session's color via
    /// the Sidebar context menu's color picker, overriding the automatic
    /// assigner — the same precedent as `titleOverride` (#0089): a
    /// user-pinned value that auto-derivation paths must not rewrite.
    /// `WindowRuntime.resetSessionColor(id:)` clears this without touching
    /// `colorIndex`, so the Session keeps its current color and simply
    /// re-enters assigner control (#0336's Open questions: no immediate
    /// re-derivation on reset). Not persisted — resets to `false` on every
    /// launch, same as every other `SessionRuntime` UI-state field.
    public var colorOverride: Bool
    /// The Project this Session was opened from, if any. Nothing writes it
    /// back to the Project. Only the terminal layout snapshot persists it,
    /// and a restore drops it once the Project is gone.
    public internal(set) var projectID: UUID?
    /// The parts of the look that a Project left behind when the restore unlinked it. A server may
    /// not learn them (`AppStateStore.lookIsGiven`) until the user sets them again.
    @ObservationIgnored var formerProjectLook: SessionLook = []
    /// Set when the Session's Project opens on a server: ⌘T, ⌘D and the
    /// Tab bar's + create there. Written when the Session is built or
    /// restored, never from a view.
    public internal(set) var remoteHome: SessionRemoteHome?
    /// The server a one-off Open on Server chose, used in place of the saved
    /// Project's remote until the Project itself is saved to open on that
    /// server, in any folder, or the Session is linked to another Project.
    /// Never written from a view; the Project is never changed. Where folders
    /// are measured from is `oneOffRemote(for:)`.
    public internal(set) var remoteOverride: ProjectRemote?
    /// The server and Remote folder of a Session that opened on this Mac
    /// because this Mac is that server. Its Tabs are in that folder, read
    /// here (`AppStateStore.localRoots`). Kept only in the terminal layout.
    var landedHere: ProjectRemote?
    /// What an Update of the Project compares this Session with. No view reads
    /// it. Kept over a relaunch only in the terminal layout.
    @ObservationIgnored var projectBase: SessionProjectBase?
    /// Set while this Session shows a Project that runs on its server. The
    /// menus follow it (`AppStateStore.canDetach`). Kept over a relaunch only in
    /// the terminal layout, as are `runPlace`, `runClosed` and `showsWhatRuns`.
    var run: SessionRun?
    /// The run that End Project ended from this Mac, while the Session stays for
    /// its other Tabs.
    var endedRunID: String?
    /// What became of the Project of `run`, once the server said that it isn't running any more. Its
    /// Tabs say so (`RemoteTabModel.projectEnd`), and the menus still know it when those are closed.
    var runEnd: RemoteProjectEnd?
    /// The run that was asked about because its terminals were gone.
    @ObservationIgnored var goneRunID: String?
    /// End Project was sent for `run`, and its outcome isn't known yet
    /// (`AppStateStore.noteClosingRunTabs`).
    @ObservationIgnored var isEndingRun = false
    /// Where what this Session shows runs, also without a `run`. Its new
    /// terminals open there, wherever its Project opens by now.
    @ObservationIgnored var runPlace: SessionRunPlace?
    /// The terminals there whose Tabs the user closed here, or the place of one
    /// whose terminal wasn't known yet. One that is shown again can still be in it. Nil when the layout file didn't say, which
    /// must never be taken for "none".
    @ObservationIgnored var runClosed: Set<String>? = []
    /// The places in `run` of the terminals whose Tabs closed here, by terminal
    /// id, for a Reconnect.
    @ObservationIgnored var runSlots: [String: String] = [:]
    /// The Session was made from what runs on the server, also where there is
    /// no `run` to change (`ProjectRunOutcome.watchOnly`), so a Tab without a
    /// known place in the Project may be no saved one.
    @ObservationIgnored var showsWhatRuns = false
    /// `projectBase` has changes that were made to the run and not in this Session: before it was
    /// attached, here or on another Mac, or a Tab that another Mac added since. The saved Project
    /// didn't have them. An Update then asks which layout to keep, until one was saved from here.
    /// Kept over a relaunch only in the terminal layout.
    @ObservationIgnored var baseIsRearranged = false
    /// What this Session shows has to be compared with its server when that
    /// answers next (`AppStateStore.checkRuns(afterRefreshOf:)`).
    @ObservationIgnored var isRunCheckDue = false
    /// How often the server was asked about a running terminal of `run` that has no Tab here, by
    /// terminal id, only while it has none (`AppStateStore.checkForNewTabs(on:)`).
    @ObservationIgnored var newTabsAskedAbout: [String: Int] = [:]

    /// The Session's layout was saved to a Project after its remote Tabs were
    /// held back at launch, so that Project no longer has them unknown to the
    /// user. Not kept over a relaunch.
    @ObservationIgnored var wasSavedWithoutHeldTabs = false

    /// When Batty quit, a remote Tab of this Project Session had nothing to
    /// come back to, so it is missing though the user didn't close it. An
    /// Update asks until the layout is saved to a Project from here. Kept over
    /// a relaunch only in the terminal layout.
    @ObservationIgnored var lacksUnsavedTabs = false
    /// The backing Project's symbol, copied at open and refreshed when the
    /// Project is saved. Persisted only with `projectID`; the Sidebar row
    /// reads this rather than looking the Project up from `body`.
    public internal(set) var projectSymbol: ProjectSymbol?
    /// The Session's pending Reminder, at most one. The Sidebar row's badge
    /// reads it. `AppStateStore` writes it together with the app-wide
    /// `ReminderScheduler`, which is what actually fires it. Kept across a
    /// quit only by the terminal layout snapshot, with Keep terminals running
    /// on (#0808).
    public internal(set) var reminder: SessionReminder?

    /// The backing Project's arbitrary SF Symbol name, when it has one;
    /// wins over `projectSymbol` when drawing.
    public internal(set) var projectSymbolName: String?
    /// A plain Session's own SF Symbol, drawn in place of the dot (#0724).
    /// A chosen one, like `titleOverride`/`colorOverride`, is kept across a
    /// quit only by the terminal layout; the folder's choice is remembered by
    /// `SessionNameCache`. Ignored while `projectID != nil`.
    public internal(set) var sessionSymbolName: String?
    /// `true` once the user chose `sessionSymbolName`; `cd` never rewrites a
    /// pinned symbol. Ignored while `projectID != nil`.
    public internal(set) var symbolOverride: Bool = false
    /// The folder where the user pressed Reset Symbol; the AI symbol
    /// (#0725) stays declined there for the life of the Session.
    @ObservationIgnored var declinedAISymbolCWD: String?
    /// `true` once the settle pick (#0924) chose this Session's color and
    /// symbol, so it never picks again. Set only by that pick and by restore.
    @ObservationIgnored var appearancePicked = false
    /// Folders and project roots the settle pick already asked the model
    /// about, so each costs at most one call per Session whatever the
    /// answer. Not saved; a relaunch may try once more.
    @ObservationIgnored var appearanceTriedFolders: Set<String> = []
    /// The symbol the settle pick chose, kept so a later `cd` doesn't return
    /// the Session to the dot. Set only by that pick, by restore, and
    /// cleared by Reset Symbol.
    @ObservationIgnored var pickedSymbolName: String?
    /// The folder the automatic title was last settled for, answer or not.
    /// Nil until then, as in a restored Session.
    @ObservationIgnored var titleFolder: String?
    /// The questions to the Session's folder that its name and its AI symbol
    /// wait for. Cancelling one is what makes its answer count for nothing.
    @ObservationIgnored var nameRequest: Task<Void, Never>?
    @ObservationIgnored var symbolRequest: Task<Void, Never>?
    @ObservationIgnored public let paneFrames: PaneFrameTracker

    /// Clipboard-read confirmation awaiting the user's answer, shown via
    /// `.confirmationDialog` in `SessionDetailView`. At most one at a time
    /// per Session: a second request arriving while one is already pending
    /// is itself denied at once and the first stays on screen (in
    /// `requestClipboardReadConfirmation(kind:context:outcome:decide:)`)
    /// rather than queuing it — nothing here waits silently for a
    /// confirmation that isn't the one on screen. `answerPendingClipboardConfirmation` and
    /// `cancelPendingClipboardConfirmation` take the specific
    /// `PendingClipboardConfirmation` the caller means to resolve and check
    /// its identity against whatever is *currently* pending, so a view
    /// closure holding a reference to an already-cancelled or
    /// already-answered request safely no-ops instead of re-firing a
    /// decision or clobbering a newer request's bookkeeping (#0390 round 2,
    /// B2).
    public var pendingClipboardConfirmation: PendingClipboardConfirmation?

    /// This Session's remembered answers to a clipboard confirmation
    /// (unsafe paste, or a protected OSC 52 read/write) — one slot **per
    /// `TerminalClipboardRequestKind`**, not a single Session-wide flag.
    /// An Allow on a benign-sounding kind (e.g. a clipboard *write*
    /// prompt) must never silently authorize a more dangerous kind (e.g.
    /// an OSC 52 *read* / exfiltration path) just because both happened in
    /// the same Session (#0390 round 2, B1). `nil` per kind until the user
    /// answers a request of that kind once, then applied to later requests
    /// of that same kind without prompting again. **Not persisted**:
    /// resets on every relaunch and dies with the Session, matching every
    /// other per-Session UI-state field here (`Concepts.md`: Session
    /// "Persisted: nothing").
    ///
    /// `TerminalClipboardRequestKind` is `Sendable` but not `Hashable`, so
    /// this is three explicit slots rather than a dictionary keyed by it.
    @ObservationIgnored private var rememberedPasteDecision: Bool?
    @ObservationIgnored private var rememberedOSC52ReadDecision: Bool?
    @ObservationIgnored private var rememberedOSC52WriteDecision: Bool?

    private func rememberedDecision(for kind: TerminalClipboardRequestKind) -> Bool? {
        switch kind {
        case .paste: rememberedPasteDecision
        case .osc52Read: rememberedOSC52ReadDecision
        case .osc52Write: rememberedOSC52WriteDecision
        }
    }

    private func setRememberedDecision(_ allow: Bool, for kind: TerminalClipboardRequestKind) {
        switch kind {
        case .paste: rememberedPasteDecision = allow
        case .osc52Read: rememberedOSC52ReadDecision = allow
        case .osc52Write: rememberedOSC52WriteDecision = allow
        }
    }

    /// Test/diagnostic probe for the per-kind remembered policy above —
    /// there's no other way to observe it from outside this type.
    public func rememberedClipboardDecision(for kind: TerminalClipboardRequestKind) -> Bool? {
        rememberedDecision(for: kind)
    }

    /// Routes a clipboard confirmation from the terminal wrapper
    /// (`TerminalSurfaceClipboardConfirmationDelegate`) through this
    /// Session's remembered-answer policy. A request arriving while another
    /// is pending is denied at once and the pending one is left untouched,
    /// so a burst of requests never tears down the dialog the user is
    /// reading. `outcome` reports how the request was decided, for logging.
    public func requestClipboardReadConfirmation(
        kind: TerminalClipboardRequestKind,
        context: ClipboardRequestContext? = nil,
        outcome: ((ClipboardDecisionReason) -> Void)? = nil,
        decide: @escaping (Bool) -> Void
    ) {
        if let remembered = rememberedDecision(for: kind) {
            outcome?(.remembered)
            decide(remembered)
            return
        }
        if pendingClipboardConfirmation != nil {
            outcome?(.coalesced)
            decide(false)
            return
        }
        pendingClipboardConfirmation = PendingClipboardConfirmation(
            kind: kind,
            context: context,
            decide: decide
        )
    }

    /// The user answered the dialog for `request`. A no-op if `request`
    /// isn't the request currently pending (already resolved by a Session
    /// switch or an earlier answer) — its decision
    /// already fired wherever that happened, and firing again here would
    /// double-answer it.
    public func answerPendingClipboardConfirmation(_ request: PendingClipboardConfirmation, allow: Bool) {
        guard pendingClipboardConfirmation?.id == request.id else { return }
        pendingClipboardConfirmation = nil
        setRememberedDecision(allow, for: request.kind)
        request.decide(allow)
    }

    /// The dialog for `request` was dismissed without an explicit answer
    /// (e.g. Escape, click-outside, or the user navigating away from this
    /// Session while it was up). Never a silent allow — deny, matching the
    /// policy that motivated the confirmation in the first place. Not
    /// remembered: a dismiss isn't the user expressing a Session-wide
    /// policy, just closing the prompt. Identity-checked the same way as
    /// `answerPendingClipboardConfirmation`.
    public func cancelPendingClipboardConfirmation(_ request: PendingClipboardConfirmation) {
        guard pendingClipboardConfirmation?.id == request.id else { return }
        pendingClipboardConfirmation = nil
        request.decide(false)
    }

    public init(
        id: UUID = UUID(),
        title: String = "Session",
        tree: SplitTree? = nil,
        unseenBellCount: Int = 0,
        notificationsMuted: Bool = false,
        titleOverride: Bool = false,
        colorIndex: Int = 0,
        colorOverride: Bool = false
    ) {
        self.id = id
        self.title = title
        self.tree = tree ?? SplitTree()
        self.unseenBellCount = unseenBellCount
        self.notificationsMuted = notificationsMuted
        self.titleOverride = titleOverride
        self.colorIndex = colorIndex
        self.colorOverride = colorOverride
        self.paneFrames = PaneFrameTracker()
        // #0281: attach every pane/tab already in the tree (whether the
        // caller-supplied tree or the default single-pane one above) to
        // this session's id, so BATTY_SESSION_ID/BATTY_PANE_ID are set
        // before any surface in it can spawn.
        self.tree.attachToSession(self.id)
        self.tree.waitedSessionImage = { [weak self] in
            guard let self, pendingProjectImage else { return nil }
            return waitedProjectImage
        }
    }

    /// The focused Pane, regardless of `kind`. Named `AnyKind` (not
    /// `focusedPane`) so reaching for it reads as a deliberate opt-out of
    /// the kind check, not the path of least resistance (#0332) — safe for
    /// kind-agnostic uses (focus tracking, tree layout, "which pane is
    /// this" lookups) that never read `.tabs`/`.activeTab`. Anything that
    /// resolves a Tab to act on — add, close, rename, send text — must go
    /// through `focusedTerminalPane` (or `AppStateStore.focusedTerminalTab`
    /// for tab-scoped Terminal actions) instead: a non-terminal pane's one
    /// `TabRuntime` is a structural placeholder `PaneView` never renders
    /// (`PaneRuntime.kind`'s doc comment), and treating it like a real Tab
    /// container is the defect class `docs/pane-kinds.md`'s `#0315`
    /// implementation note catalogs at length.
    public var focusedPaneAnyKind: PaneRuntime {
        tree.focusedPane
    }

    /// The resolved palette color for `colorIndex`. Falls back to `.blue`
    /// for an out-of-range index rather than crashing — defensive only;
    /// every assignment path keeps `colorIndex` within `SessionColor`'s
    /// case count.
    public var sessionColor: SessionColor {
        SessionColor(rawValue: colorIndex) ?? .blue
    }

    /// `focusedPaneAnyKind`, but `nil` when it isn't a `.terminal`-kind
    /// pane.
    ///
    /// Every Tab-scoped command (Cmd-T, Cmd-W, tab-switching, Exit Shell —
    /// whether dispatched from the menu bar, the global keyboard-shortcut
    /// monitor, or the Command Palette) must resolve its target pane
    /// through this, not `focusedPaneAnyKind` directly: a non-terminal
    /// pane's one `TabRuntime` is a structural placeholder `PaneView` never
    /// renders (`PaneRuntime.kind`'s doc comment), and mutating it (adding
    /// a second invisible tab, closing the only one) is a real bug, not a
    /// cosmetic one — see `docs/pane-kinds.md`'s `#0315` implementation
    /// note for the three independent dispatch paths this was found
    /// reachable from in review (#0315 review rounds 1 and 2, finding 2).
    public var focusedTerminalPane: PaneRuntime? {
        let pane = focusedPaneAnyKind
        return pane.kind == .terminal ? pane : nil
    }

    /// The folder on this Mac that names the Session and is remembered with
    /// its name, color and symbol: its first Pane's first Tab's. Nil when that
    /// Tab is remote or has no folder yet.
    var anchorLocalFolder: LocalFolder? {
        tree.root.firstLeafPane.tabs[0].localFolder
    }

    func dropNameRequest() {
        nameRequest?.cancel()
        nameRequest = nil
    }

    func dropSymbolRequest() {
        symbolRequest?.cancel()
        symbolRequest = nil
    }

    func dropFolderRequests() {
        dropNameRequest()
        dropSymbolRequest()
    }
}

/// Parts of a Session's look. The raw value is stored in the terminal layout.
nonisolated struct SessionLook: OptionSet, Sendable {
    let rawValue: Int
    static let name = SessionLook(rawValue: 1)
    static let color = SessionLook(rawValue: 2)
    static let symbol = SessionLook(rawValue: 4)
}

/// Where a remote-first Session's new terminals go.
public struct SessionRemoteHome: Equatable, Sendable {
    public var server: RemoteServerRef
    /// The Project's folder on the server, as typed.
    public var folder: String
    /// The Project's folder on this Mac, when it exists.
    public var localRoot: String?
}

extension SessionRuntime {
    /// Makes this the Session of Project `id`, the link Save as Project ›
    /// Update, Edit Project and the Sidebar go by, with the symbol its row
    /// draws. Opening a Project and restoring a Session both link here.
    func linkProject(id: UUID, symbol: ProjectSymbol?, symbolName: String?) {
        projectID = id
        formerProjectLook = []
        projectSymbol = symbol
        projectSymbolName = symbolName
    }

    func forgetRun() {
        run = nil
        runEnd = nil
        runPlace = nil
        runSlots = [:]
        runClosed = []
        showsWhatRuns = false
        baseIsRearranged = false
    }

    /// The one-off server and folder this Session's folders are measured from,
    /// or nil when it has none or `project` opens on that server itself: the
    /// Session is then an ordinary one, and the Project's Remote folder counts.
    func oneOffRemote(for project: Project) -> ProjectRemote? {
        guard let remoteOverride else { return nil }
        return project.opensRemotely && project.remote?.serverKeyHash == remoteOverride.serverKeyHash ? nil : remoteOverride
    }

    /// Turns a restored Session whose Project is gone into a plain Session:
    /// its look stays, and nothing it carried for the Project does.
    func unlinkProject() {
        projectID = nil
        formerProjectLook = [.name, .color]
        remoteHome = nil
        remoteOverride = nil
        landedHere = nil
        projectBase = nil
        forgetRun()
        lacksUnsavedTabs = false
        projectSymbol = nil
        projectSymbolName = nil
        pendingProjectImage = false
        if projectBackgroundImageProblem != nil { projectBackgroundImageProblem = nil }
        for pane in tree.allPanes {
            pane.projectBackgroundSeed = nil
            for tab in pane.tabs {
                tab.projectBackgroundSeed = nil
                tab.startupCommandRecord = .sure
            }
        }
    }
}

extension SessionRuntime: BackgroundOverrideHolder {
    /// Reaches every Tab at once, selected Session or not, because
    /// `AppStateStore.isWindowSeeThrough` counts unselected Sessions and nothing
    /// re-applies a background on selection. Idempotent, so a re-asserted value
    /// doesn't re-push to the tree.
    public func setBackgroundOverride(_ newOverride: TerminalBackgroundSettings?) {
        guard newOverride != backgroundOverride else { return }
        backgroundOverride = newOverride
        pendingProjectImage = false
        if projectBackgroundImageProblem != nil { projectBackgroundImageProblem = nil }
        updateSpanningPicture()
        tree.setSessionBackgroundOverride(newOverride)
    }

    func adjustBackgroundOverride(_ newValue: TerminalBackgroundSettings, from shown: TerminalBackgroundSettings?) {
        guard newValue != backgroundOverride else { return }
        guard newValue.imagePath == backgroundOverride?.imagePath else { return setBackgroundOverride(newValue) }
        restoreBackgroundOverride(newValue, pending: pendingProjectImage, problem: pendingProjectImage ? projectBackgroundImageProblem : nil)
    }

    var missingImageName: String? {
        guard pendingProjectImage, let own = backgroundOverride, own.imagePath == nil else { return nil }
        let project = projectBase?.project
        if case .named(_, let name)? = project?.sharedImage { return name }
        return project?.background?.imagePath.map(TerminalBackgroundControls.displayName(forPath:)) ?? ""
    }

    /// Ends the Sidebar row's mark once no level lacks its image any more.
    func clearImageProblemIfNoneIsMissing() {
        guard projectBackgroundImageProblem != nil, !pendingProjectImage else { return }
        let panes = tree.allPanes
        guard panes.allSatisfy({ $0.pendingImage == nil && $0.tabs.allSatisfy { $0.pendingTabImage == nil } }) else { return }
        projectBackgroundImageProblem = nil
    }

    func removeBackgroundImage(from shown: TerminalBackgroundSettings) {
        restoreBackgroundOverride(shown.withImagePath(nil), pending: false, problem: nil)
    }

    /// ``setBackgroundOverride(_:)`` that puts back the wait for a withheld
    /// image and its problem instead of ending them.
    func restoreBackgroundOverride(_ value: TerminalBackgroundSettings?, pending: Bool, problem: BackgroundImageState?) {
        if value != backgroundOverride {
            backgroundOverride = value
            updateSpanningPicture()
            tree.setSessionBackgroundOverride(value)
        }
        pendingProjectImage = pending
        if projectBackgroundImageProblem != problem { projectBackgroundImageProblem = problem }
    }

    /// How the image is drawn behind the Panes, `nil` while there is none.
    var spanningBackground: SpanningBackground? {
        guard spanningPicture != nil else { return nil }
        return backgroundOverride.flatMap(SpanningBackground.init)
    }

    /// The terminals turn transparent only once the picture is there.
    private func updateSpanningPicture() {
        pictureLoad?.cancel()
        pictureLoad = nil
        let path = backgroundOverride?.imagePath
        if spanningPicture?.path != path {
            if let picture = path.flatMap(spanningPictures.picture(forPath:)) {
                spanningPicture = picture
            } else if let path {
                pictureLoad = Task { [weak self, spanningPictures] in
                    let picture = await spanningPictures.load(path: path)
                    guard !Task.isCancelled, let self else { return }
                    if picture !== spanningPicture { spanningPicture = picture }
                    tellTabsAboutPicture()
                }
            } else {
                spanningPicture = nil
            }
        }
        tellTabsAboutPicture()
    }

    private func tellTabsAboutPicture() {
        let shown = spanningBackground != nil
        guard shown != tree.isSessionPictureShown else { return }
        tree.setSessionPictureShown(shown)
        if shown, !hasThemeInEffect(themeOverride) { replaceLeftoverTheme() }
    }

    /// A terminal keeps its last Theme when none is in effect any more. Over a
    /// picture that would put its text on a background it wasn't made for,
    /// because Batty then draws the default Theme's color there. So it gets the
    /// default Theme, as a new Tab does.
    func replaceLeftoverTheme() {
        guard spanningBackground != nil else { return }
        for tab in tree.allPanes.filter({ $0.kind == .terminal }).flatMap(\.tabs) {
            tab.terminal.controller.setTheme(.default)
        }
        appliedTerminalThemeName = nil
    }

    func pendingSnapshot() -> BackgroundPendingSnapshot {
        BackgroundPendingSnapshot(sessionPending: pendingProjectImage, sessionProblem: projectBackgroundImageProblem)
    }

    func cancelRestore(_ value: TerminalBackgroundSettings?, replaced: [UUID: TerminalBackgroundSettings], pending: BackgroundPendingSnapshot) {
        if pending.sessionPending, let path = arrivedProjectImagePath {
            restoreBackgroundOverride(value?.withImagePath(path), pending: false, problem: nil)
        } else {
            restoreBackgroundOverride(value, pending: pending.sessionPending, problem: pending.sessionProblem)
        }
    }

    func effectiveBackground(appWide: TerminalBackgroundSettings) -> EffectiveBackground {
        effectiveBackground(own: backgroundOverride, appWide: appWide)
    }

    /// What this Session would show with `own` as its own value.
    func effectiveBackground(own: TerminalBackgroundSettings?, appWide: TerminalBackgroundSettings) -> EffectiveBackground {
        .first([(own, .session)], appWide: appWide)
    }

    var narrowerLevelsNote: String? {
        let narrower = tree.allPanes.contains { pane in
            pane.kind == .terminal && (pane.backgroundOverride != nil || pane.tabs.contains { $0.backgroundOverride != nil })
        }
        return narrower
            ? String(localized: "Some Panes or Tabs have their own background, which this doesn't change.")
            : nil
    }
}
