// TabRuntime.swift

import AppKit
import BelfryProtocol
import Combine
import Foundation
import GhosttyTerminal
import HostProtocol
import Observation
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "TabRuntime")

enum StartupCommandRecord {
    case sure
    /// Restored from a layout file that didn't record commands.
    case notRecorded
    /// The Project changed in a way that no longer says which saved Tab this is.
    case unsure
}

/// The project name of a Tab's folder, or nil text for the folder's own name.
nonisolated struct FolderTitle: Equatable, Sendable {
    var folder: String
    var text: String?
    /// `text` is the title of the folder the Tab was in before, shown until
    /// this one answers.
    var isFromPreviousFolder = false
}

@Observable
public final class TabRuntime: Identifiable {
    static let appBundleIdentifier: String? = Bundle.main.bundleIdentifier

    public let id: UUID
    public var titleOverride: String?
    public let terminal: TerminalViewState

    public internal(set) var bellCount: Int = 0
    public internal(set) var unseenBellCount: Int = 0
    public internal(set) var lastBellAt: Date?
    public internal(set) var lastBellMessage: String?

    public internal(set) var runningCommandDisplayName: String?

    /// What became of a paste whose text was slow to come. `PasteRequests` writes it.
    var clipboardNotice: PaneNotice?

    /// Non-nil while an approved Project startup command is armed but its
    /// shell never reported readiness. Mirrors ``TerminalDelegateProxy``'s
    /// state so views can observe it.
    public internal(set) var startupCommandWaiting: StartupCommandWaiting?

    /// Set when this Tab's approved Project startup command was given up
    /// because the Tab isn't in the command's folder, or because its remote
    /// terminal may not be a new one. Unlike
    /// ``startupCommandWaiting`` it outlives the shell's first folder report:
    /// only Dismiss clears it.
    public private(set) var startupCommandNotRun: StartupCommandNotRun?

    /// The folder this Tab's Project has for it, when the Tab couldn't use it.
    /// `SessionProjectCapture` saves it while the Tab is still where Batty put it.
    @ObservationIgnored var unopenedProjectFolder: UnopenedProjectFolder?
    /// Set on every Tab that a Project opened on this Mac.
    @ObservationIgnored var projectStartFolder: ProjectStartFolder?

    /// The owning pane/session, filled in by ``attachContext(paneID:sessionID:)``
    /// once this tab is placed into a `PaneRuntime` that has joined a
    /// `SessionRuntime`. `nil` at construction — see that method's doc for
    /// why the ids aren't knowable in `init`.
    public internal(set) var paneID: UUID?
    public internal(set) var sessionID: UUID?

    /// Per-tab command override (#0282's `pane split -c`) — replaces the
    /// global shell preference for this tab only, so an agent can open a
    /// pane running an explicit command rather than the default shell.
    /// Immutable: set once at construction and re-applied unchanged by
    /// ``attachContext(paneID:sessionID:)``'s config re-apply.
    private let commandOverride: String?

    /// The wrapper that reports a `-c` command's exit status in-band, on
    /// every Tab with a command (#0710); its visible exit line only with
    /// `--notify` (#0709). A `let`, so every config re-apply renders the
    /// same token.
    let commandExitReport: CommandPaneLaunch.ExitReport?
    /// `RemoteTabSpec.holdsAfterExit`; false for a local Tab, which its `-c` command holds.
    @ObservationIgnored let holdsAfterExit: Bool

    /// How this Tab's command ran, for `pane wait` and `pane state`. Lives as
    /// long as the Tab, and over a relaunch in the saved layout. After `init`
    /// it changes only on libghostty callbacks, startup-command delivery
    /// events and what the terminal helper says (event origin).
    @ObservationIgnored
    public let commandRun: CommandRunTracker

    /// Set when `pane split` / `tab new` over XPC created this Tab, in that
    /// request's main-actor turn, so `pane output` may read it. It is saved
    /// with the layout and set again when the Tab is restored. Tabs the user
    /// opens, splits off or duplicates, Tabs shown for a program, and
    /// terminals adopted from the helper never have it.
    @ObservationIgnored
    public private(set) var openedByAgent = false

    /// Where `pane output` reads this Tab's screen; tests inject a fake.
    @ObservationIgnored
    var outputTextSource: any TerminalTextSource

    enum PendingExitNotice: Equatable {
        /// The wrapper's report carries the status.
        case wrapper(token: UUID, label: String)
        /// `--wait --notify`: the first OSC 133 D after the command is typed.
        case typed(label: String, typed: Bool)
    }

    /// Cleared before it is delivered, so a command exit rings once.
    @ObservationIgnored
    private(set) var pendingExitNotice: PendingExitNotice?

    /// Source of the app-wide background, read again on each config render.
    /// See ``applyShellAndAppearancePreferences(to:tabID:paneID:sessionID:command:background:appearance:)``
    /// for why the other preferences don't come from here.
    @ObservationIgnored
    private let backgroundGate: AppWideBackgroundGate

    /// The owning Pane's override and its Session's, which `PaneRuntime` keeps
    /// current. Stored here because every config render replaces the whole
    /// override set.
    @ObservationIgnored
    private(set) var paneBackgroundOverride: TerminalBackgroundSettings?
    @ObservationIgnored
    private(set) var sessionBackgroundOverride: TerminalBackgroundSettings?
    @ObservationIgnored private var isSessionPictureShown: Bool
    /// The Pane this Tab is in, written only by `PaneRuntime.tabs`. The values
    /// above don't say which image their level waits for.
    @ObservationIgnored weak var pane: PaneRuntime?
    @ObservationIgnored private var programSetsColor = false

    /// This Tab's own background, the narrowest level of the chain. `nil`
    /// follows the Pane. Observed because see-through and the chip menu read it.
    public private(set) var backgroundOverride: TerminalBackgroundSettings?

    /// The image this Tab opened without because it was missing or hadn't
    /// reached this Mac. While set, Update Project keeps this identity and an
    /// arriving image is applied. A write of this Tab's own value clears it, but
    /// not one that changes only its other settings. Observed, because the
    /// background sheet shows it.
    var pendingTabImage: ProjectTabImage?
    /// Images that arrived since the Project opened, so a sheet's Cancel
    /// doesn't undo one that landed while it was open.
    @ObservationIgnored var arrivedImages: [ProjectTabImage: String] = [:]
    /// The Project slot and Tab this Tab opened as and the value it gave it,
    /// so a Project save can tell an inherited value from the user's.
    @ObservationIgnored var projectBackgroundSeed: ProjectBackgroundSeed?

    /// The startup command this Tab's Project has saved for it, so Update
    /// Project keeps it on this Tab wherever it moves. Setting it types
    /// nothing. New, duplicated and split Tabs have none.
    @ObservationIgnored
    public internal(set) var projectStartupCommand: String?
    /// How far `projectStartupCommand` can be trusted, nil included.
    @ObservationIgnored var startupCommandRecord = StartupCommandRecord.sure

    /// Observation-tracked mirror of `terminal.workingDirectory`. That
    /// property is Combine `@Published` on an `ObservableObject`
    /// (`TerminalViewState`, from the GhosttyTerminal package), which the
    /// `@Observable` view layer does not track — reading it from `body`
    /// left tab chips and the sidebar pane row stuck on the tab's initial
    /// directory after `cd` (#0260, following the session-title staleness
    /// fixed the same way in #0227). View-reachable code (``TabTitleFormatter``)
    /// must read this mirror, never `terminal.workingDirectory` directly;
    /// non-view event-handler code (``AppStateStore``) may still read the
    /// live Combine value on its own on-demand call paths (a rename commit,
    /// a new split/tab inheriting cwd, the initial resolve) — but **not**
    /// synchronously inside the pwd delegate callback itself, where the
    /// live property is still the *previous* directory because
    /// `TerminalViewState`'s write is deferred to the next main-queue turn
    /// (`publishSoon`, libghostty-spm). That callback goes through
    /// ``applyReportedWorkingDirectory(_:)`` instead (#0436).
    /// Written via ``applyReportedWorkingDirectory(_:)`` (the pwd delegate
    /// callback, with the reported path) and
    /// ``syncWorkingDirectoryFromTerminal()`` (the on-demand path, reading
    /// the live property) — both event-origin, not view-update code.
    ///
    /// For a remote Tab this is a path on its server. Anything that looks at
    /// this Mac's files or remembered names uses ``localFolder`` instead.
    public internal(set) var workingDirectory: String?

    /// Observation-tracked mirror of `terminal.title` (the #0260 pattern).
    /// View-reachable code and code running inside a delegate callback
    /// (bell intake) read this, never `terminal.title`, which is
    /// Combine-backed and published a main-queue turn late. Written only by
    /// ``receiveTitleChange(_:)`` with the reported value. Starts at `""`,
    /// matching a fresh `TerminalViewState`'s title.
    public internal(set) var terminalTitle: String = ""

    /// Per-cwd name suggested by the on-device model (mirrors the session
    /// auto-naming mechanism — see `AppStateStore.updateTabAutoName(for:)`).
    /// `nil` means "no AI name for the current directory": suggestion
    /// disabled, model unavailable, no signal, or not yet resolved.
    /// ``TabTitleFormatter`` only consults this after every more specific
    /// signal (override, live title, running command) has come up empty.
    public internal(set) var aiSuggestedName: String?

    /// What the Tab's folder is called, for a title that nothing more specific
    /// gives. Stored because `body` reads it and may not look at the disk;
    /// `AppStateStore` writes it from events. For ``workingDirectory`` only
    /// when the folders match.
    private(set) var folderTitle: FolderTitle?

    func setFolderTitle(_ title: FolderTitle?) {
        if folderTitle != title { folderTitle = title }
    }

    /// Set by ``TerminalHostView`` while a Finder drag is hovering over
    /// this tab's terminal subview; cleared on drag exit or drop. Drives
    /// the accent-color overlay in ``PaneView``. Lives on the model
    /// because the AppKit host (which receives the drag callbacks) and
    /// the SwiftUI overlay are siblings under different parents — a model
    /// flag is the smallest path between them.
    public internal(set) var isDragHovering: Bool = false

    /// Long-lived libghostty NSView whose lifetime is bound to this tab,
    /// not to any SwiftUI representable. The view is owned by
    /// ``TerminalHostStore`` (which adds it as a subview of the persistent
    /// per-window ``TerminalHostView`` on first appearance and nils this
    /// property out — as well as removing the subview and forcing the
    /// surface free — in ``TerminalHostStore/releaseTerminalView(forTabID:)``
    /// on tab close); this property is the canonical back-reference for
    /// tests and any tab-scoped consumer that needs the view directly.
    /// Treat it as read-mostly — the host store is the authority.
    ///
    /// Nil'd at close time (#0289), but note what that nil-out does and
    /// doesn't do: `releaseTerminalView` frees the terminal surface and
    /// PTY *before* this property is cleared, by setting the view's own
    /// `controller` to `nil` — a real, synchronous
    /// `ghostty_surface_free`, not something contingent on this
    /// back-reference or on anything about `TabRuntime`'s lifetime. So
    /// nil-ing this property is reference hygiene (no stale reads of a
    /// torn-down view through a `TabRuntime` a SwiftUI view is still
    /// holding), not what keeps the surface from leaking. The ghostty
    /// app (`ghostty_app_t`, owned by `terminal.controller`) is the
    /// separate matter this property was never going to cover either
    /// way: it's freed only when `TabRuntime` itself deallocates,
    /// because `terminal.controller` is `TabRuntime`'s own independent
    /// strong reference to the same `TerminalController` — untouched by
    /// anything that happens to this property or to the view.
    @ObservationIgnored
    public internal(set) var terminalNSView: AppTerminalView?

    @ObservationIgnored
    let terminalDelegate: TerminalDelegateProxy

    /// True once the terminal reported that its shell exited.
    var shellExited: Bool { terminalDelegate.shellExited }

    /// Where rung bells go once a store is wired. Until then they are held
    /// in ``pendingBells``/``pendingNotification`` (bounded: a count and the
    /// latest notification) and flushed by ``setBellIntake(_:)``.
    @ObservationIgnored
    private var bellIntake: ((TabRuntime, BellIntakeEvent) -> Void)?
    @ObservationIgnored
    private var pendingBells: (count: Int, lastAt: Date)?
    @ObservationIgnored
    private var pendingNotification: (message: String?, at: Date)?

    /// Testability hook only (`internal`, reached via `@testable import` in
    /// `BattyKitTests`): forces ``needsConfirmClose`` without a live
    /// libghostty surface or a tracked command (#0398). `nil` (every
    /// production `TabRuntime`) falls through to the real predicate.
    @ObservationIgnored
    var needsConfirmCloseOverride: Bool?

    /// Non-nil when this Tab runs on a PTY Batty owns rather than
    /// libghostty's exec backend (#0696, while Keep terminals running is on).
    @ObservationIgnored
    let hostBridge: HostTerminalBridge?

    /// Read for the program in front of a Tab with a ``hostBridge``.
    @ObservationIgnored
    let processTable: any ProcessTableReading

    /// Non-nil for a Tab whose Terminal Session lives on a Belfry server.
    @ObservationIgnored
    let remoteBridge: RemoteTerminalBridge?

    /// Set once, for a remote Tab: its connection as the UI reads it.
    @ObservationIgnored
    public let remote: RemoteTabModel?

    public var isRemote: Bool { remote != nil }

    /// The Tab's place in a running Project on its server; nil for any other
    /// Tab.
    @ObservationIgnored var runSlot: String?
    /// The user opened this Tab in the running Project, so its place there
    /// isn't one of a saved Tab, until an Update saves it.
    @ObservationIgnored var isAddedToRun = false

    /// The Tab's folder when it is on this Mac: the live value, else the
    /// configured one. Nil for a remote Tab, whose folder is on its server.
    /// For event code; not observed, and stale inside the pwd callback, which
    /// uses ``localFolder(reported:)``.
    var localFolder: LocalFolder? {
        isRemote ? nil : LocalFolder(onThisMac: terminal.workingDirectory ?? terminal.configuration.workingDirectory)
    }

    /// A path this Tab's terminal just reported, when it is on this Mac.
    func localFolder(reported path: String) -> LocalFolder? {
        isRemote ? nil : LocalFolder(onThisMac: path)
    }

    /// The user committed a rename (nil resets it). A remote Tab also names
    /// its terminal on the server, on every commit, so committing again
    /// retries an update that failed. Event-origin only.
    public func commitRename(_ title: String?) {
        if titleOverride != title { titleOverride = title }
        remoteBridge?.commitDescription(title)
    }

    /// True while this remote Tab observes: its cursor is hollow.
    @ObservationIgnored private var observerCursor = false
    /// The appearance ``refreshAppearance(_:appWide:)`` last gave, so a role
    /// change re-renders with the same font and cursor values.
    @ObservationIgnored private var lastAppearance: TerminalAppearance?
    @ObservationIgnored private var surfaceSizeSubscription: AnyCancellable?
    @ObservationIgnored private var backgroundColorSubscription: AnyCancellable?

    /// True when BattyHost or a Belfry server holds this Tab's Terminal
    /// Session, so it survives a quit. Read only by the quit path.
    var keepsRunningAfterQuit: Bool {
        if let remoteBridge { return remoteBridge.keepsRunningAfterQuit }
        return hostBridge?.keepsRunningAfterQuit ?? false
    }

    /// Taken when the Tab is created, before its shell can start, so a
    /// server backend for this Tab always has a baseline its shell follows.
    @ObservationIgnored public let spawnBaseline: ShellSpawnBaseline

    public init(
        id: UUID = UUID(),
        titleOverride: String? = nil,
        workingDirectory: String? = nil,
        command: String? = nil,
        notifyOnExit: Bool = false,
        bellCount: Int = 0,
        unseenBellCount: Int = 0,
        lastBellAt: Date? = nil,
        lastBellMessage: String? = nil,
        backgroundGate: AppWideBackgroundGate = .live,
        paneBackgroundOverride: TerminalBackgroundSettings? = nil,
        sessionBackgroundOverride: TerminalBackgroundSettings? = nil,
        isSessionPictureShown: Bool = false,
        backgroundOverride: TerminalBackgroundSettings? = nil,
        sessionThemeOverride: ThemePair? = nil,
        commandRunClock: any SchedulingClock = SystemClock(),
        hostBridgeFactory: HostBridgeFactory = .live,
        processTable: any ProcessTableReading = SystemProcessTable(),
        remote: RemoteTabSpec? = nil
    ) {
        self.processTable = processTable
        self.spawnBaseline = ShellSpawnBaseline.now()
        self.id = id
        let commandRun = CommandRunTracker(clock: commandRunClock)
        self.commandRun = commandRun
        self.backgroundGate = backgroundGate
        self.backgroundOverride = backgroundOverride
        self.paneBackgroundOverride = paneBackgroundOverride
        self.sessionBackgroundOverride = sessionBackgroundOverride
        self.isSessionPictureShown = isSessionPictureShown
        self.titleOverride = titleOverride
        self.workingDirectory = workingDirectory
        self.commandOverride = command
        self.holdsAfterExit = remote?.holdsAfterExit == true
        if let command, !command.isEmpty {
            let report = CommandPaneLaunch.ExitReport(token: UUID(), label: CommandExitNotice.label(for: command), printsExitLine: notifyOnExit)
            self.commandExitReport = report
            if notifyOnExit {
                self.pendingExitNotice = .wrapper(token: report.token, label: report.label)
            }
            commandRun.beginWrapped(command: command, token: report.token)
        } else {
            self.commandExitReport = nil
        }
        let state = TerminalViewState(theme: Self.startingTheme(sessionThemeOverride: sessionThemeOverride))
        // Before any surface exists: `TerminalHostStore` copies this
        // configuration when it creates the view.
        let exitReport = self.commandExitReport
        let hostCommand = command.flatMap { $0.isEmpty ? nil : CommandPaneLaunch.commandLine(for: $0, shell: SettingsPreference.resolvedShell(), exitReport: exitReport) }
        if let remote {
            // A remote Tab never takes the local path.
            let requestedFolder: String? = switch remote.request {
            case .create(let folder, _, _, _, _): folder
            case .projectSlot(let slot): slot.workingDirectory
            case .runMember, .runSlot: remote.knownFolder
            case .attach, .restore: nil
            }
            let knownTerminal: String? = switch remote.request {
            case .attach(let terminalID, _), .restore(let terminalID, _), .runMember(let terminalID): terminalID
            case .create, .projectSlot, .runSlot: nil
            }
            let model = RemoteTabModel(server: remote.server, requestedWorkingDirectory: requestedFolder, terminalID: knownTerminal, clock: remote.clock,
                                       knownDescription: remote.knownDescription, localNetworkHint: remote.localNetworkHint, linkOpener: remote.linkOpener,
                                       localhostResolver: remote.localhostResolver)
            let (bridge, session) = RemoteTerminalBridge.makeLive(
                tabID: id, server: remote.server, request: remote.request, channel: remote.channel, clock: remote.clock, controls: remote.controls, network: remote.network,
                knownDescription: remote.knownDescription, savedModes: remote.savedModes, alertsReportedTo: remote.alertsReportedTo, isAgreed: remote.isAgreed, isAgreedToControl: remote.isAgreedToControl, movesControlHere: remote.movesControlHere, watchesRunMember: remote.watchesRunMember, restoredRole: remote.restoredRole, acceptsProgramRequests: remote.acceptsProgramRequests
            ) { [weak model] snapshot in
                DispatchQueue.main.async { MainActor.assumeIsolated { model?.apply(snapshot) } }
            } onLinkRequest: { [weak model] request in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let model else { return }
                        model.receiveLinkRequest(request) { [weak bridge = model.linkBridge] answer in
                            bridge?.answerLinkRequest(request.id, answer)
                        }
                    }
                }
            } onProgramRequest: { [weak model] event in
                // The same queue as the snapshots, so a request sees the connection it came on.
                DispatchQueue.main.async { MainActor.assumeIsolated { model?.onProgramRequest?(event) } }
            } onAlerts: { [weak model] in
                DispatchQueue.main.async { MainActor.assumeIsolated { model?.onAlerts?() } }
            } onMissedAlerts: { [weak model] report in
                DispatchQueue.main.async { MainActor.assumeIsolated { model?.onMissedAlerts?(report) } }
            }
            model.linkBridge = bridge
            self.remote = model
            self.remoteBridge = bridge
            self.hostBridge = nil
            TerminalHostStore.shared.registerHostBridge(bridge, remote: model, forTabID: id)
            state.configuration.backend = .inMemory(session)
            // It never connects, so nothing else would tell the Tab what it is.
            if bridge.startsPlace != nil { model.apply(bridge.snapshot) }
            bridge.start()
        } else {
            self.remote = nil
            self.remoteBridge = nil
            let host = hostBridgeFactory.make(id, .live(tabID: id, paneID: nil, sessionID: nil, commandOverride: hostCommand, workingDirectory: workingDirectory))
            self.hostBridge = host?.0
            if let bridge = host?.0 {
                TerminalHostStore.shared.registerHostBridge(bridge, forTabID: id)
            }
            if let session = host?.1 {
                state.configuration.backend = .inMemory(session)
            }
        }
        self.terminal = state
        self.terminalDelegate = TerminalDelegateProxy(state: state)
        self.outputTextSource = SurfaceTextSource(state: state)
        if let workingDirectory {
            self.terminal.configuration.workingDirectory = workingDirectory
        }
        Self.applyShellAndAppearancePreferences(to: self.terminal, tabID: id, paneID: nil, sessionID: nil, command: command, exitReport: commandExitReport, holdsAfterExit: holdsAfterExit, background: .forTerminal(tab: backgroundOverride, pane: paneBackgroundOverride, session: sessionBackgroundOverride, appWide: backgroundGate.settings(), isPictureShown: isSessionPictureShown, programSetsColor: false))
        self.bellCount = bellCount
        self.unseenBellCount = unseenBellCount
        self.lastBellAt = lastBellAt
        self.lastBellMessage = lastBellMessage
        terminalDelegate.tabID = id
        terminalDelegate.onStartupWaitingChange = { [weak self] waiting in
            self?.startupCommandWaiting = waiting
        }
        terminalDelegate.onStartupFolderRefused = { [weak self] command, folder, problem in
            let unopened = UnopenedProjectFolder(root: folder.root, relative: folder.relative, problem: problem)
            self?.unopenedProjectFolder = unopened
            self?.startupCommandDidNotRun(command, reason: .folder(unopened))
        }
        terminalDelegate.onRingBell = { [weak self] at in
            self?.receiveRingBell(at: at)
        }
        terminalDelegate.onDesktopNotification = { [weak self] title, body, at in
            self?.receiveSurfaceNotification(title: title, body: body, at: at)
        }
        terminalDelegate.onTitleChange = { [weak self] title in
            self?.receiveTitleChange(title)
        }
        terminalDelegate.onExitReport = { [weak self] token, status, at in
            self?.receiveExitReport(token: token, status: status, at: at)
        }
        terminalDelegate.onSurfaceAttached = { [weak self] in
            self?.commandRun.surfaceAttached()
            self?.remoteBridge?.surfaceAttached()
        }
        terminalDelegate.onCommandFinished = { [weak self] exitCode, durationNanos in
            self?.receiveCommandFinished()
            self?.commandRun.commandFinished(exitCode: exitCode, durationNanos: durationNanos)
            self?.deliverTypedExitNotice(exitCode: exitCode)
            self?.notifyCommandFinishedObservers(exitCode: exitCode, durationNanos: durationNanos)
        }
        hostBridge?.observeProgram { [weak self] event in
            // FIFO, so an exit is never applied before its attach.
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.commandRun.programEvent(event) } }
        }
        hostBridge?.observeAlerts { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.receiveListenedAlerts() } }
        }
        hostBridge?.observeMissedAlerts { [weak self] missed in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.receiveMissedAlerts(.answered(missed)) } }
        }
        // Published from libghostty's delegate a main-queue turn later, like
        // the surface size below.
        backgroundColorSubscription = terminal.$backgroundColor.sink { [weak self] color in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.programSetsColorChanged(color != self.terminal.controller.backgroundColor)
            }
        }
        if let model = self.remote {
            // With the model gone a link does nothing: the local opener
            // would open the server's path on this Mac.
            terminalDelegate.onOpenURL = { [weak model] text, kind in model?.openLink(text, kind: kind) }
            model.onAlerts = { [weak self] in self?.receiveListenedAlerts() }
            model.onMissedAlerts = { [weak self] report in self?.receiveMissedAlerts(report) }
            model.onObservedGridChange = { [weak self] grid in self?.observedGridChanged(grid) }
            model.onDimsScreenChange = { [id] dimmed in TerminalHostStore.shared.setRemoteDimmed(dimmed, forTabID: id) }
            // Published from libghostty's delegate a main-queue turn later,
            // never inside a SwiftUI update.
            surfaceSizeSubscription = terminal.$surfaceSize.sink { [id] metrics in
                MainActor.assumeIsolated { TerminalHostStore.shared.surfaceMetricsChanged(metrics, forTabID: id) }
            }
        }
    }

    /// The remote Tab started or stopped observing, or the controller's
    /// grid changed. Event-origin, from `RemoteTabModel.apply`.
    private func observedGridChanged(_ grid: TerminalGrid?) {
        let observing = grid != nil
        if observing != observerCursor {
            observerCursor = observing
            Self.applyShellAndAppearancePreferences(to: terminal, tabID: id, paneID: paneID, sessionID: sessionID, command: commandOverride, exitReport: commandExitReport, holdsAfterExit: holdsAfterExit, background: surfaceBackground(appWide: backgroundGate.settings()), appearance: lastAppearance ?? .resolved(defaults: .standard), observerCursor: observing)
        }
        TerminalHostStore.shared.setObservedGrid(grid, forTabID: id)
    }

    func markOpenedByAgent() {
        openedByAgent = true
    }

    /// The last `tail` lines of this Tab's screen for `pane output`. One
    /// bounded read from the row the scrollbar puts `tail` lines (with room
    /// for soft wraps) above the end, retried from row 0 when that row is
    /// stale (a `clear` leaves `total` pointing past the screen, which reads
    /// as nothing). A screen whose text isn't there yet is an error, never an
    /// empty success. A new local Tab without a surface has started nothing,
    /// so it does read as empty. Never sends input.
    func readOutput(tail: Int) -> Result<TabOutputRead, TabOutputError> {
        let source = outputTextSource
        guard source.hasSurface else {
            let mayRun = isRemote || hostBridge?.mode == .restore
            return mayRun ? .failure(.notShown) : .success(TabOutputRead(lines: [], truncated: false))
        }
        if let remoteBridge, !remoteBridge.hasDrawnText {
            return .failure(remoteBridge.currentConnection.isConnectedOrConnecting ? .notArrived : .notConnected)
        }
        if hostBridge?.awaitsRestoredScreen == true { return .failure(.notArrived) }
        let scrollbar = source.scrollbar
        let start = CommandOutputTail.startRow(total: scrollbar?.total, length: scrollbar?.len, tail: tail)
        var text = source.readScreenText(fromRow: start)
        if start > 0, text?.isEmpty ?? true {
            text = source.readScreenText(fromRow: 0)
        }
        guard let text else { return .failure(.readFailed) }
        var stripFooter = false
        if commandExitReport != nil, case .exited = commandRun.phase { stripFooter = true }
        let result = CommandOutputTail.lines(from: text, tail: tail, maxBytes: PaneOutputLimits.maximumBytes, stripHeldFooter: stripFooter)
        return .success(TabOutputRead(lines: result.lines, truncated: result.truncated))
    }

    /// Extra listeners for OSC 133 D, beside ``receiveCommandFinished()``.
    /// Called from libghostty's callback (event origin).
    @ObservationIgnored private var commandFinishedObservers: [UUID: (Int?, UInt64) -> Void] = [:]

    @discardableResult
    public func addCommandFinishedObserver(_ observer: @escaping (Int?) -> Void) -> UUID {
        addCommandFinishedEventObserver { exitCode, _ in observer(exitCode) }
    }

    /// Like ``addCommandFinishedObserver(_:)``, with libghostty's duration.
    @discardableResult
    public func addCommandFinishedEventObserver(_ observer: @escaping (Int?, UInt64) -> Void) -> UUID {
        let id = UUID()
        commandFinishedObservers[id] = observer
        return id
    }

    public func removeCommandFinishedObserver(_ id: UUID) {
        commandFinishedObservers.removeValue(forKey: id)
    }

    func notifyCommandFinishedObservers(exitCode: Int?, durationNanos: UInt64) {
        for observer in Array(commandFinishedObservers.values) {
            observer(exitCode, durationNanos)
        }
    }

    /// Types `line` into the shell now, followed by Return.
    @discardableResult
    public func runCommandLine(_ line: String) -> Bool {
        TerminalViewStateInputSink(tab: self).runLine(line)
    }

    /// The Theme a new Tab starts in: its Session's effective Theme for the
    /// current appearance.
    static func startingTheme(sessionThemeOverride: ThemePair?) -> TerminalTheme {
        let isDark = NSApp?.effectiveAppearance.isDark ?? true
        guard let definition = ThemePreference.effectiveTheme(override: sessionThemeOverride, isDark: isDark) else { return .default }
        return definition.toTerminalTheme()
    }

    /// Types `command` into this Tab's shell once it reports its first working
    /// directory, as input followed by Return. At most once per call, however
    /// many further reports or re-mounts follow.
    public func armStartupCommand(_ command: String) {
        armStartupCommand(command, sink: TerminalViewStateInputSink(tab: self))
    }

    /// ``armStartupCommand(_:)`` that reports what happened to the delivery.
    public func armStartupCommand(_ command: String, events: @escaping (StartupCommandDeliveryEvent) -> Void) {
        armStartupCommand(command, sink: TerminalViewStateInputSink(tab: self), events: events)
    }

    @discardableResult
    func armStartupCommand(
        _ command: String,
        sink: any TerminalInputSink,
        clock: any SchedulingClock = SystemClock(),
        requirement: StartupFolderRequirement? = nil,
        events: ((StartupCommandDeliveryEvent) -> Void)? = nil
    ) -> StartupCommandDelivery {
        var events = events
        if case .typed = pendingExitNotice {
            let outer = events
            events = { [weak self] event in
                self?.receiveTypedDeliveryEvent(event)
                outer?(event)
            }
        }
        let delivery = StartupCommandDelivery(command: command, sink: sink, events: events)
        terminalDelegate.armStartupCommand(delivery, clock: clock, requirement: requirement)
        return delivery
    }

    /// Marks this Tab as one whose startup command was not typed. Called
    /// from the open, from libghostty's folder report and from a remote Tab's
    /// bridge (event origin).
    func startupCommandDidNotRun(_ command: String, reason: StartupCommandNotRun.Reason) {
        let text = StartupCommandDelivery.lines(from: command).joined(separator: "\n")
        guard !text.isEmpty else { return }
        switch reason {
        case .folder(let folder):
            logger.notice("startup command not run: tab=\(self.id.uuidString, privacy: .public) problem=\(String(describing: folder.problem), privacy: .public) folder=\(folder.relative, privacy: .private)")
        case .uncertainTerminal:
            logger.notice("startup command not run: tab=\(self.id.uuidString, privacy: .public) the terminal may not be new")
        }
        startupCommandNotRun = StartupCommandNotRun(command: text, reason: reason)
    }

    /// Dismiss on the mark. Event-origin only (a button).
    public func dismissStartupCommandNotRun() {
        startupCommandNotRun = nil
    }

    /// Copy on the mark. Event-origin only (a button).
    public func copyStartupCommandNotRun() {
        guard let command = startupCommandNotRun?.command else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
    }

    /// ``armStartupCommand(_:events:)`` for a `--wait` command, recorded in
    /// ``commandRun``: typing starts it and the first OSC 133 D after typing
    /// ends it.
    public func armTrackedCommand(_ line: String, events: @escaping (StartupCommandDeliveryEvent) -> Void) {
        armTrackedCommand(line, sink: TerminalViewStateInputSink(tab: self), events: events)
    }

    @discardableResult
    func armTrackedCommand(
        _ line: String,
        sink: any TerminalInputSink,
        clock: any SchedulingClock = SystemClock(),
        events: ((StartupCommandDeliveryEvent) -> Void)? = nil
    ) -> StartupCommandDelivery {
        commandRun.beginTyped(command: line)
        return armStartupCommand(CommandWaitShell.subshellLine(line), sink: sink, clock: clock) { [weak self] event in
            switch event {
            case .willType: self?.commandRun.willType()
            case .refused, .abandoned: self?.commandRun.deliveryFailed()
            }
            events?(event)
        }
    }

    /// Run Now on the waiting indicator. Event-origin only (a button).
    public func runWaitingStartupCommand() {
        terminalDelegate.runStartupCommandNow()
    }

    /// Dismiss on the waiting indicator. Event-origin only (a button).
    public func dismissWaitingStartupCommand() {
        terminalDelegate.dismissStartupCommand()
    }

    /// Attaches this tab to its owning pane/session and (re-)applies the
    /// terminal configuration so the `BATTY_*` env vars carry the real ids.
    ///
    /// Ids aren't knowable at ``init(id:titleOverride:workingDirectory:bellCount:unseenBellCount:lastBellAt:lastBellMessage:)``
    /// time: a `TabRuntime` is constructed before the `PaneRuntime` that
    /// holds it exists (`PaneRuntime.init(tabs:)` takes already-built tabs),
    /// and that pane in turn is constructed before it joins a
    /// `SessionRuntime`'s `SplitTree` (#0281). Callers — `SessionRuntime.init`
    /// (initial tree), `PaneRuntime.addTab`, and `SplitTree.splitFocusedPane`/
    /// `splitFullDimension` (new panes) — call this as soon as the ids are
    /// known, which is always before the tab's libghostty surface can spawn:
    /// surface creation happens later, on first SwiftUI render
    /// (`TerminalHostStore.terminalView(for:windowID:)`, driven by
    /// `TerminalPlaceholderView.body`), never synchronously inside these
    /// model-construction call sites.
    ///
    /// Idempotent — a no-op if both ids already match, so re-attaching an
    /// already-attached tab (e.g. `SplitTree.attachToSession` walking every
    /// pane) doesn't re-render the ghostty config.
    public func attachContext(paneID: UUID, sessionID: UUID) {
        guard self.paneID != paneID || self.sessionID != sessionID else { return }
        self.paneID = paneID
        self.sessionID = sessionID
        hostBridge?.updateInputs { inputs in
            inputs.paneID = paneID
            inputs.sessionID = sessionID
        }
        Self.applyShellAndAppearancePreferences(to: terminal, tabID: id, paneID: paneID, sessionID: sessionID, command: commandOverride, exitReport: commandExitReport, holdsAfterExit: holdsAfterExit, background: surfaceBackground(appWide: backgroundGate.settings()), observerCursor: observerCursor)
    }

    /// Goes through this Tab's own builder, so the per-Tab lines
    /// (`keybind = clear`, `command`, `copy-on-select`, `env BATTY_*`) survive
    /// the wholesale replace. Renders only if the winning override changed, so
    /// a Pane with its own override learns the Session's value, for when it's
    /// cleared, without touching its configuration. `clearingOwn` drops this
    /// Tab's own value, because a write from the Pane replaces it.
    func setBackgroundOverrides(pane: TerminalBackgroundSettings?, session: TerminalBackgroundSettings?, clearingOwn: Bool = false) {
        let previous = winningBackground
        paneBackgroundOverride = pane
        sessionBackgroundOverride = session
        if clearingOwn {
            pendingTabImage = nil
            if backgroundOverride != nil { backgroundOverride = nil }
        }
        guard winningBackground != previous else { return }
        render()
    }

    /// This Tab's own value. Idempotent, so a re-asserted value doesn't re-render.
    public func setBackgroundOverride(_ newOverride: TerminalBackgroundSettings?) {
        guard newOverride != backgroundOverride else { return }
        let previous = winningBackground
        backgroundOverride = newOverride
        pendingTabImage = nil
        guard winningBackground != previous else { return }
        render()
    }

    func customizeBackground(from shown: EffectiveBackground) {
        let waited: ProjectTabImage? = switch shown.source {
        case _ where shown.value.imagePath != nil: nil
        case .pane: pane?.pendingImage
        case .session: pane?.tree?.waitedSessionImage()
        case .tab, .project, .settings: nil
        }
        restoreBackgroundOverride(shown.value, pendingImage: waited)
    }

    func adjustBackgroundOverride(_ newValue: TerminalBackgroundSettings, from shown: TerminalBackgroundSettings?) {
        restoreBackgroundOverride(newValue, pendingImage: newValue.imagePath == backgroundOverride?.imagePath ? pendingTabImage : nil)
    }

    var missingImageName: String? {
        guard let own = backgroundOverride, own.imagePath == nil else { return nil }
        return pendingTabImage?.name
    }

    func removeBackgroundImage(from shown: TerminalBackgroundSettings) {
        restoreBackgroundOverride(shown.withImagePath(nil), pendingImage: nil)
        projectBackgroundSeed?.imageRemoved = true
    }

    /// ``setBackgroundOverride(_:)`` without ending the wait for an image:
    /// a sheet's Cancel or a Pane's restore puts back a value and its pending
    /// state together.
    func restoreBackgroundOverride(_ value: TerminalBackgroundSettings?, pendingImage: ProjectTabImage?) {
        if value != backgroundOverride {
            let previous = winningBackground
            backgroundOverride = value
            if winningBackground != previous { render() }
        }
        if pendingTabImage != pendingImage { pendingTabImage = pendingImage }
    }

    private func render() {
        Self.applyShellAndAppearancePreferences(to: terminal, tabID: id, paneID: paneID, sessionID: sessionID, command: commandOverride, exitReport: commandExitReport, holdsAfterExit: holdsAfterExit, background: surfaceBackground(appWide: backgroundGate.settings()), observerCursor: observerCursor)
    }

    /// A new app-wide value, through this Tab's own builder for the same
    /// reason as ``setBackgroundOverrides(pane:session:)``.
    func refreshAppWideBackground(_ appWide: TerminalBackgroundSettings) {
        guard backgroundOverride == nil else { return }
        Self.applyShellAndAppearancePreferences(to: terminal, tabID: id, paneID: paneID, sessionID: sessionID, command: commandOverride, exitReport: commandExitReport, holdsAfterExit: holdsAfterExit, background: surfaceBackground(appWide: appWide), observerCursor: observerCursor)
    }

    /// New font and cursor values, through this Tab's own builder for the same
    /// reason as ``setBackgroundOverrides(pane:session:)``. Both arguments come
    /// from the store, whose `UserDefaults` and gate may not be this Tab's.
    func refreshAppearance(_ appearance: TerminalAppearance, appWide: TerminalBackgroundSettings) {
        lastAppearance = appearance
        Self.applyShellAndAppearancePreferences(to: terminal, tabID: id, paneID: paneID, sessionID: sessionID, command: commandOverride, exitReport: commandExitReport, holdsAfterExit: holdsAfterExit, background: surfaceBackground(appWide: appWide), appearance: appearance, observerCursor: observerCursor)
    }

    /// Whether the Session's image is drawn behind this Tab's terminal. Pushed
    /// down from `SessionRuntime` like the overrides.
    func setSessionPictureShown(_ shown: Bool) {
        guard shown != isSessionPictureShown else { return }
        isSessionPictureShown = shown
        if followsSessionPicture { render() }
    }

    /// OSC 11, or its reset. The Session's picture carries the Theme's color,
    /// so a terminal over it paints a background only for a program's own.
    private func programSetsColorChanged(_ setsColor: Bool) {
        guard setsColor != programSetsColor else { return }
        programSetsColor = setsColor
        if followsSessionPicture, isSessionPictureShown { render() }
    }

    private var followsSessionPicture: Bool {
        backgroundOverride == nil && paneBackgroundOverride == nil && sessionBackgroundOverride?.imagePath != nil
    }

    /// The value that wins and who draws it. An equal value on the Pane and on
    /// the Session differ: this terminal draws the Pane's image, not the Session's.
    private var winningBackground: (settings: TerminalBackgroundSettings?, isSessionPicture: Bool) {
        (backgroundOverride ?? paneBackgroundOverride ?? sessionBackgroundOverride, followsSessionPicture)
    }

    private func surfaceBackground(appWide: TerminalBackgroundSettings) -> TerminalBackgroundSettings {
        .forTerminal(tab: backgroundOverride, pane: paneBackgroundOverride, session: sessionBackgroundOverride, appWide: appWide, isPictureShown: isSessionPictureShown, programSetsColor: programSetsColor)
    }

    /// Left on the zero-arg, `.standard`-only `resolved…()` readers (#0426):
    /// unlike `AppStateStore`, `TabRuntime` has no owning store reference at
    /// either call site — `init` runs before any `PaneRuntime`/`SessionRuntime`
    /// exists to hold one, and `attachContext` only receives ids (see its doc
    /// comment on why). Threading a `UserDefaults` through here would mean
    /// widening `TabRuntime.init`, `PaneRuntime.init`, `SessionRuntime.init`,
    /// and every `SplitTree` construction path. No unit test writes
    /// `cursorStyleKey`/`cursorBlinkKey`/`fontSizeKey`/`defaultShellKey` on
    /// `.standard`, so there is nothing here for a concurrent test run to
    /// race — `SplitTreeTargetedSplitTests` does read `resolvedShell()` in an
    /// assertion, but only to compare production's rendered `command = …`
    /// line against `CommandPaneLaunch.commandLine(for:shell:)` built from a
    /// second same-process read of the same never-written key, which stays self-consistent regardless of what that key holds.
    ///
    /// `background` is the exception: tests must configure it, and they may
    /// not write `.standard`, so it comes from ``backgroundGate``, which only
    /// this `TabRuntime`'s own `init` parameter sets. `appearance` defaults to
    /// those `.standard` reads; ``refreshAppearance(_:appWide:)`` passes in the
    /// store's values instead.
    private static func applyShellAndAppearancePreferences(
        to terminal: TerminalViewState,
        tabID: UUID,
        paneID: UUID?,
        sessionID: UUID?,
        command: String? = nil,
        exitReport: CommandPaneLaunch.ExitReport? = nil,
        holdsAfterExit: Bool,
        background: TerminalBackgroundSettings,
        appearance: TerminalAppearance = .resolved(defaults: .standard),
        observerCursor: Bool = false
    ) {
        let shell = SettingsPreference.resolvedShell()
        let configuration = TerminalConfiguration { builder in
            // At this pin Ghostty's default `true` writes a selection to the
            // selection clipboard, and the package's `writeClipboard` discards
            // it (`TerminalController+Callbacks.swift`), so a selection doesn't
            // reach the system pasteboard with or without this line (measured,
            // #0538). It stays because it is what Batty declares, and a package
            // bump could change that discard. Cmd-C and Edit > Copy copy
            // explicitly through `CopyDispatcher`.
            builder.withCustom("copy-on-select", "false")
            // The package sends the wheel and side buttons as a middle click.
            // Ghostty's documentation says that the default, `primary-paste`,
            // does nothing on macOS, but its code pastes the clipboard, past
            // every check in `PasteDispatcher`. A program that asked for the
            // mouse still gets the click.
            builder.withCustom("middle-click-action", "ignore")
            // Shift-drag always selects locally, even when a program asks for
            // Shift (XTSHIFTESCAPE), so text in a mouse-reporting program can
            // always be selected for Cmd-C.
            builder.withCustom("mouse-shift-capture", "never")
            // A per-tab command override (#0282's `pane split -c`) replaces
            // the shell preference entirely for this one tab, rather than
            // appending a second `command` line — `command`'s repeat-key
            // behavior in libghostty is unverified (unlike `env`, which
            // #0281 confirmed accumulates), so only one `command` line is
            // ever emitted. The command runs through the user's login,
            // interactive shell so it gets the profile and rc PATH rather
            // than the app's launchd PATH (#0733); `$SHELL -c` exits with
            // the command's status.
            if let command, !command.isEmpty {
                builder.withCustom("command", CommandPaneLaunch.commandLine(for: command, shell: shell, exitReport: exitReport))
                // `-c` panes must survive their command exiting so the
                // output stays readable until the pane is closed
                // deliberately (#0282 round 3, user decision). Scoped to
                // `-c` panes only, by living in this same branch — an
                // ordinary shell tab must keep closing when the shell
                // exits, since Cmd-D and every existing tab rely on that.
                // `wait-after-command` verified against the pinned
                // libghostty (`a2565ccf047c03c74a59dd7c16a8fac7c477852f`,
                // tag 1.5.20260903) rather than assumed: `ghostty +show-config
                // --default --docs` documents `false` as the default and
                // "the terminal window will stay open until any keypress is
                // received" as the semantic; `true` round-trips with zero
                // config diagnostics through the real
                // `ghostty_config_new`/`load_file`/`finalize` pipeline
                // (`SplitTreeTargetedSplitTests`), and a deliberately
                // misspelled key produces `diagnostics=1 "unknown field"`
                // as the control proving that check is real.
                builder.withCustom("wait-after-command", "true")
                // libghostty's macOS exit heuristic (`Surface.childExited`,
                // upstream c4e16970a, the pinned ref) treats any exit with
                // runtime <= `abnormal-command-exit-runtime` (default 250)
                // as a failed launch regardless of exit code, and renders
                // the red "failed to launch the requested command" banner
                // instead of the plain "Process exited." line. A short
                // `-c` command is the normal case here, so `0` turns the
                // check off (the `login` wrapper makes a 0 ms runtime
                // implausible); `wait-after-command` still holds the pane
                // open. Shell panes keep the default.
                builder.withCustom("abnormal-command-exit-runtime", "0")
            } else {
                if !shell.isEmpty { builder.withCustom("command", shell) }
                if holdsAfterExit {
                    // As above, for a command that the server runs.
                    builder.withCustom("wait-after-command", "true")
                    builder.withCustom("abnormal-command-exit-runtime", "0")
                }
            }
            // Agent context (#0257/#0281): libghostty's `env` config
            // directive sets the spawned process's environment directly —
            // unlike prepending `export …;` to a shell command line, it
            // works whether or not a custom shell is configured (the
            // `command` block above is conditional; `env` isn't) and has no
            // shell-quoting hazard. paneID/sessionID are nil here at
            // `TabRuntime.init` time and filled in by `attachContext`
            // before the surface can spawn — see that method's doc.
            // BATTY_BUNDLE_ID names this app, so the other variant's CLI
            // doesn't adopt these ids as its own.
            builder.withCustom("env", "BATTY_TAB_ID=\(tabID.uuidString)")
            if let entry = BattyContextEnvironment.bundleIDEntry(Self.appBundleIdentifier) {
                builder.withCustom("env", entry)
            }
            if let paneID {
                builder.withCustom("env", "BATTY_PANE_ID=\(paneID.uuidString)")
            }
            if let sessionID {
                builder.withCustom("env", "BATTY_SESSION_ID=\(sessionID.uuidString)")
            }
            // Drop libghostty's default Cmd-* bindings (new_window, close_surface,
            // new_tab, new_split, goto_split, etc.) so they fall through to our
            // menu via performKeyEquivalent. Cmd-C and Cmd-V are left to the Edit
            // menu too, where `CopyDispatcher` and `PasteDispatcher` route them by
            // the focused Pane rather than the first responder.
            builder.withCustom("keybind", "clear")
            // Last, because `keybind = clear` must precede the bindings this adds.
            builder.withSharedPreferences(fontSize: appearance.fontSize, cursor: appearance.cursor, blink: appearance.blink, background: background)
            if observerCursor {
                // Later lines win: an observer's cursor stays hollow, as in an
                // unfocused terminal, even after a click for a selection.
                builder.withCustom("cursor-style", "block_hollow")
                builder.withCustom("cursor-style-blink", "false")
            }
        }
        terminal.controller.setTerminalConfiguration(configuration)
    }

    /// Whether closing this Tab would end a live process, so a close must
    /// ask (GUI) or be refused (CLI/MCP without force). The single choke
    /// point every close-confirmation call site reads (#0398). Live today
    /// only for a command Batty tracks (`-c` or `--wait`) while it runs, or
    /// may run in a helper that hasn't answered (#0779);
    /// `terminal.needsConfirmClose` is still stubbed `false` by
    /// `TerminalViewState+Polyfill.swift`, so a command typed by hand in
    /// the shell is not detected. `.pending` doesn't count: no process
    /// exists yet, and a never-viewed Tab may never mount one.
    public var needsConfirmClose: Bool {
        needsConfirmCloseOverride ?? (terminal.needsConfirmClose || commandRun.mayBeRunning)
    }

    /// The command Batty tracks for this Tab while it runs, else nil. Also nil
    /// after a relaunch, since its text isn't saved.
    var runningTrackedCommand: String? {
        commandRun.phase.isRunning ? commandRun.command : nil
    }

    /// Bridges libghostty's authoritative pwd signal into ``workingDirectory``
    /// by re-reading the live `terminal.workingDirectory` property.
    /// Idempotent (an equal-value write is skipped, matching the
    /// store-mutator convention in `docs/swiftui-observation-rules.md`) so
    /// repeat calls for a cwd that hasn't moved don't re-notify Observation.
    ///
    /// On-demand path only — call for the one-time initial-resolve check for
    /// a cwd libghostty may have already reported before the pwd delegate
    /// callback was wired. Do **not** call this from that callback itself:
    /// `TerminalViewState.workingDirectory`'s write is deferred to the next
    /// main-queue turn (`publishSoon`, libghostty-spm), so reading it back
    /// synchronously inside the callback that reported the change still
    /// observes the previous directory (#0436). The callback path uses
    /// ``applyReportedWorkingDirectory(_:)`` instead, which takes the
    /// reported path directly rather than re-reading the property.
    @discardableResult
    public func syncWorkingDirectoryFromTerminal() -> Bool {
        let resolved = terminal.workingDirectory ?? terminal.configuration.workingDirectory
        return applyWorkingDirectory(resolved)
    }

    /// Bridges the pwd delegate callback's reported path into
    /// ``workingDirectory`` directly, without re-reading
    /// `terminal.workingDirectory` — see
    /// ``syncWorkingDirectoryFromTerminal()``'s doc comment for why that
    /// property is unsafe to read back synchronously in that callback
    /// (#0436). Same idempotence as `syncWorkingDirectoryFromTerminal()`.
    @discardableResult
    public func applyReportedWorkingDirectory(_ path: String) -> Bool {
        applyWorkingDirectory(path)
    }

    @discardableResult
    private func applyWorkingDirectory(_ resolved: String?) -> Bool {
        guard resolved != workingDirectory else { return false }
        workingDirectory = resolved
        return true
    }

    /// What a bridge found in the output: notifications, and bells while no
    /// surface can tell them.
    private func receiveListenedAlerts() {
        let now = Date()
        for alert in remoteBridge?.takeAlerts() ?? hostBridge?.takeAlerts() ?? [] {
            switch alert {
            case .bell: receiveRingBell(at: now)
            case .notification(let title, let body): receiveDesktopNotification(title: title, body: body, at: now)
            }
        }
    }

    /// Set with the other terminal signals (`AppStateStore.wireTerminalSignals(for:)`).
    @ObservationIgnored var onMissedAlerts: ((TabRuntime, MissedAlertReport) -> Void)?

    private func receiveMissedAlerts(_ report: MissedAlertReport) {
        onMissedAlerts?(self, report)
    }

    /// What rang while Batty was closed counts as one alert: the last
    /// notification, or a bell when there was none. Returns its text and time.
    func noteMissedAlerts(_ missed: MissedAlerts, now: Date = Date()) -> (message: String?, source: BellSource, at: Date)? {
        let (message, source, date): (String?, BellSource, Date)
        if let notification = missed.notification {
            (message, source, date) = (Self.formatNotification(title: notification.title, body: notification.body), .osc, notification.at)
        } else if let bellAt = missed.bellAt {
            (message, source, date) = (nil, .bell, bellAt)
        } else {
            return nil
        }
        let at = min(date, now)
        bellCount += 1
        if lastBellAt.map({ $0 <= at }) ?? true {
            lastBellAt = at
            lastBellMessage = message
        }
        return (message, source, at)
    }

    func receiveRingBell(at: Date) {
        bellCount += 1
        lastBellAt = at
        lastBellMessage = nil
        if let bellIntake {
            bellIntake(self, .bel(count: 1, at: at))
        } else {
            pendingBells = (count: (pendingBells?.count ?? 0) + 1, lastAt: at)
        }
    }

    /// `--wait --notify`: arms the notice that the first OSC 133 D after the
    /// command is typed turns into a Bell Feed entry. Call before
    /// ``armStartupCommand(_:events:)``.
    public func armTypedCommandExitNotice(for command: String) {
        pendingExitNotice = .typed(label: CommandExitNotice.label(for: command), typed: false)
    }

    private func receiveTypedDeliveryEvent(_ event: StartupCommandDeliveryEvent) {
        guard case let .typed(label, _) = pendingExitNotice else { return }
        switch event {
        case .willType: pendingExitNotice = .typed(label: label, typed: true)
        case .refused, .abandoned: pendingExitNotice = nil
        }
    }

    private func deliverTypedExitNotice(exitCode: Int?) {
        guard case let .typed(label, true) = pendingExitNotice else { return }
        pendingExitNotice = nil
        deliverNotification(message: CommandExitNotice.message(label: label, exitCode: exitCode), at: Date())
    }

    /// Whether this Tab's output passes a bridge of Batty's, which finds the
    /// notifications in it. libghostty drops one that follows another too fast.
    var notificationsComeFromBytes: Bool { hostBridge != nil || remoteBridge != nil }

    private func receiveSurfaceNotification(title: String, body: String, at: Date) {
        guard notificationsComeFromBytes else {
            receiveDesktopNotification(title: title, body: body, at: at)
            return
        }
        // The one thing that the bridge leaves out.
        if let report = CommandExitNotice.parseReport("\(title);\(body)") {
            receiveExitReport(token: report.token, status: report.status, at: at)
        }
    }

    func receiveDesktopNotification(title: String, body: String, at: Date) {
        // The OSC 777 form of the report, from a command an older Batty
        // started that is still running in BattyHost.
        if let report = CommandExitNotice.parseReport("\(title);\(body)") {
            receiveExitReport(token: report.token, status: report.status, at: at)
            return
        }
        deliverNotification(message: Self.formatNotification(title: title, body: body), at: at)
    }

    /// The exit-reporting wrapper's report. One that isn't this Tab's, or a
    /// second one, is dropped: a replay after a relaunch brings back reports,
    /// and there the helper says how the command ended.
    func receiveExitReport(token: UUID, status: Int, at: Date) {
        guard commandRun.exitReported(token: token, status: status) else { return }
        guard case let .wrapper(_, label) = pendingExitNotice else { return }
        pendingExitNotice = nil
        deliverNotification(message: CommandExitNotice.message(label: label, exitCode: status), at: at)
    }

    private func deliverNotification(message: String?, at: Date) {
        bellCount += 1
        lastBellAt = at
        lastBellMessage = message
        if let bellIntake {
            bellIntake(self, .desktopNotification(message: message, at: at))
        } else {
            pendingNotification = (message: message, at: at)
        }
    }

    /// Replaces any earlier intake, then delivers what rang before one was
    /// set: buffered BELs as one event stamped with the last of them, then
    /// the latest buffered notification.
    func setBellIntake(_ intake: @escaping (TabRuntime, BellIntakeEvent) -> Void) {
        bellIntake = intake
        if let pending = pendingBells {
            pendingBells = nil
            intake(self, .bel(count: pending.count, at: pending.lastAt))
        }
        if let pending = pendingNotification {
            pendingNotification = nil
            intake(self, .desktopNotification(message: pending.message, at: pending.at))
        }
    }

    public func markBellsSeen() {
        unseenBellCount = 0
    }

    /// Mirrors a reported OSC 2 title into ``terminalTitle`` and
    /// re-derives ``runningCommandDisplayName`` from it.
    ///
    /// Set-only: a registry hit assigns the display name. A miss does NOT
    /// clear — many TUIs (claude, vim, ssh) mutate their own OSC 2 title
    /// mid-session to show context (chat name, file path, host), and a
    /// strict "clear on any non-matching title" would wipe the chip the
    /// moment the TUI started doing its job. Clearing is the job of
    /// ``receiveCommandFinished()``.
    ///
    /// No equal-value guards here or in ``receiveCommandFinished()``: the
    /// `@Observable` setter already skips notifying when an `Equatable`
    /// property is assigned an equal value (`shouldNotifyObservers`).
    /// `TabTitleMirrorTests.equalTitleDoesNotRenotifyTheMirror` and
    /// `TabRuntimeRunningCommandTests.sameDisplayNameFromANewTitleDoesNotRenotify`
    /// pin that behaviour.
    func receiveTitleChange(_ title: String) {
        terminalTitle = title
        if let derived = TUIAppRegistry.displayNameFromTitle(title) {
            runningCommandDisplayName = derived
        }
    }

    /// Clears ``runningCommandDisplayName`` when libghostty reports a
    /// command finished (OSC 133 D). This is the only clear path: the
    /// title path is set-only, so a prompt title never clears the name.
    func receiveCommandFinished() {
        runningCommandDisplayName = nil
    }

    private static func formatNotification(title: String?, body: String?) -> String? {
        let trimmedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedBody = body?.trimmingCharacters(in: .whitespacesAndNewlines)
        switch (trimmedTitle?.isEmpty == false ? trimmedTitle : nil,
                trimmedBody?.isEmpty == false ? trimmedBody : nil) {
        case let (title?, body?):
            return "\(title): \(body)"
        case let (title?, nil):
            return title
        case let (nil, body?):
            return body
        default:
            return nil
        }
    }

}

public enum BellIntakeEvent: Equatable, Sendable {
    case bel(count: Int, at: Date)
    case desktopNotification(message: String?, at: Date)
}

extension TabRuntime: BackgroundOverrideHolder {
    func effectiveBackground(appWide: TerminalBackgroundSettings) -> EffectiveBackground {
        effectiveBackground(own: backgroundOverride, appWide: appWide)
    }

    /// What this Tab would show with `own` as its own value.
    func effectiveBackground(own: TerminalBackgroundSettings?, appWide: TerminalBackgroundSettings) -> EffectiveBackground {
        .first([(own, .tab), (paneBackgroundOverride, .pane), (sessionBackgroundOverride, .session)], appWide: appWide)
    }

    func pendingSnapshot() -> BackgroundPendingSnapshot {
        BackgroundPendingSnapshot(tabs: pendingTabImage.map { [id: $0] } ?? [:])
    }

    func cancelRestore(_ value: TerminalBackgroundSettings?, replaced: [UUID: TerminalBackgroundSettings], pending: BackgroundPendingSnapshot) {
        let resolved = resolvedForCancel(value, pending: pending.tabs[id], arrived: arrivedImages)
        restoreBackgroundOverride(resolved.value, pendingImage: resolved.pending)
    }
}
