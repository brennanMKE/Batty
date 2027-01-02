// AppStateStore.swift

import AppKit
import BattyServe
import BattyXPCCore
import Foundation
import GatewayProtocol
import HostProtocol
import Observation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "AppStateStore")

@Observable
public final class AppStateStore {
    /// The one store that uses the user's own files: a store built without them
    /// has none. The UI-test override comes first, or a UI test would open the
    /// real `projects.json`.
    public static let shared = AppStateStore(
        nameCache: SessionNameCache(fileURL: try? SessionNameCache.canonicalFileURL()),
        projectsFileURL: UITestDriver.projectsFileOverride() ?? (try? ProjectStore.canonicalFileURL()),
        layoutSnapshot: HostSessionPersistence.shared.loadForLaunch(
            gateOn: SettingsPreference.hostTerminalsEnabled(defaults: .standard)
        )
    )

    // MARK: - Global services (cross-window)

    public let bellFeed: BellFeedStore
    /// Fired Session Reminders, apart from the Bell Feed.
    public let firedReminders: FiredReminderStore
    /// #0297: in-memory ring buffer of the most recent bell/notification
    /// decisions, for the Settings > Advanced > Diagnostics export UI
    /// (`BellDecisionExportRow`). See `BellDecisionHistory`'s type doc
    /// comment for why this collects unconditionally rather than behind a
    /// toggle. Internal, not `public`, like `BellDecisionHistory` itself —
    /// every consumer (this file, `SettingsView.swift`) lives inside
    /// `BattyKit`.
    let bellDecisionHistory = BellDecisionHistory()
    public let nameCache: SessionNameCache
    /// What the folders of Tabs and Projects say, read off the main thread.
    /// Every look at a user's folder from the app goes through it.
    public let localFolders: LocalFolders
    /// Save Session as Project and Update Project that wait for a folder, by
    /// Session.
    @ObservationIgnored var sessionSaveTasks: [UUID: Task<Void, Never>] = [:]
    /// After launch, while restored Tabs' startup commands wait for a folder.
    @ObservationIgnored var startupCommandSettling: Task<Void, Never>?
    /// Test seam: keys pressed before a sheet can take them.
    @ObservationIgnored var typeAhead = PickerTypeAhead.shared
    /// Owns the footprint sampling timer (#0290). Constructed in `init` from
    /// this store's `preferences` — never started here, though: `start()` is
    /// production-only wiring (`BattyAppDelegate`), so constructing an
    /// `AppStateStore` on its own never spins up a background sampling loop.
    @ObservationIgnored public let footprintMonitor: FootprintMonitor
    /// Set once, at construction. `AppStateStore.shared` is created on the
    /// first access early in app startup (`BattyApp`'s `WindowGroup`
    /// `defaultValue`), so this closely approximates process launch time —
    /// good enough for `statusPayload()`'s `uptimeSeconds` without needing a
    /// kernel-level process-start-time lookup.
    public let launchDate = Date()
    @ObservationIgnored public var notifier: BellNotifying?
    /// Bell Feed rows that may have a banner: this launch posted it, or the
    /// row is from before a relaunch. Without those withdrawn since.
    @ObservationIgnored private var postedBannerIDs: Set<UUID> = []
    @ObservationIgnored var missedAlerts = MissedAlertIntake()
    /// The banner that stands for several rows, with those that still wait.
    @ObservationIgnored private var missedSummary: (id: UUID, rows: Set<UUID>)?
    /// The same for the prompts of one snapshot, by the banner's id.
    @ObservationIgnored private var promptSummaries: [UUID: Set<UUID>] = [:]
    /// New permission prompts whose notification waits for their details.
    @ObservationIgnored var promptBatches: [PromptBatch] = []
    /// The entry ids of prompts that had their notification, or that a muted
    /// Session listed silently. A server never uses a prompt's id
    /// again, so one that goes and comes back, also by the switch, doesn't ring again.
    @ObservationIgnored var settledPrompts: [UUID] = []
    /// Tests pass a `TestClock` before the first use of `promptAlerts`.
    @ObservationIgnored var promptClock: any SchedulingClock = SystemClock()
    /// Fires every Session's Reminder, across all windows (`AppStateStore
    /// +Reminders.swift`). Not started observing system events here: the
    /// app delegate calls `observeSystemEvents()`, so a store built in a
    /// test never subscribes to wake or clock notifications.
    @ObservationIgnored public let reminderScheduler: ReminderScheduler
    /// Reminder ids `fireReminder` handled in this launch. A scheduled system
    /// delivery for one of them arriving after the in-app fire is a duplicate
    /// of the banner the in-app post already showed.
    @ObservationIgnored var remindersFiredThisLaunch: Set<UUID> = []
    /// The last Tomorrow time chosen through the Reminder bar's Pick Date &
    /// Time…, 9:00 AM until one is. Observed so the bar's Tomorrow row
    /// follows it.
    public internal(set) var tomorrowReminderTime: ReminderTime = .defaultTomorrow
    /// Whether Batty is the active app, read once per bell by
    /// `routeRealTabBell`. The default is the live read; tests set it.
    @ObservationIgnored var isBattyActiveProvider: () -> Bool = { NSApplication.shared.isActive }
    /// Called when `removeSession` empties the window's `sessions`. Nil in
    /// unit tests; the app delegate sets this to terminate the process.
    /// Forwarded to `windows[0].onAllSessionsClosed`.
    /// Called when `removeSession` empties the **first** window's `sessions`.
    /// Forwarded to `windows[0].onAllSessionsClosed` for backward compat with
    /// the single-window era. `#0239`: each window now has its own
    /// `onAllSessionsClosed` closure that closes the window instead of
    /// terminating the app; `BattyApp` wires this shim to the app-level
    /// hook that quits when the last content window has been closed.
    @ObservationIgnored public var onAllSessionsClosed: (() -> Void)? {
        get { windows[0].onAllSessionsClosed }
        set { windows[0].onAllSessionsClosed = newValue }
    }
    /// AI fallback for session auto-naming (#0231). Nil disables the AI
    /// step entirely — the deterministic chain behaves exactly as before.
    /// The app delegate wires `FoundationModelsNameSuggester.makeIfAvailable(folders:)`.
    @ObservationIgnored public var nameSuggester: SessionNameSuggesting?
    @ObservationIgnored public var symbolSuggester: SessionSymbolSuggesting?
    /// Color and symbol pick on settle (#0924). Nil disables it.
    @ObservationIgnored public var appearanceSuggester: SessionAppearanceSuggesting?
    @ObservationIgnored var appearanceClock: SchedulingClock = SystemClock()
    /// The clock every Window's Session-promotion dwell sleeps on (#0960);
    /// a test's swap reaches the Windows that already exist.
    @ObservationIgnored var sessionWorkClock: SchedulingClock = SystemClock() {
        didSet { for window in windows { window.workClock = sessionWorkClock } }
    }
    /// One settle timer, then model request, per Session, tagged with the
    /// cwd it waits on.
    @ObservationIgnored var appearanceSettleTasks: [UUID: (path: String, task: Task<Void, Never>)] = [:]
    /// The last settle-pick decision logged per Session, so a repeat
    /// report of the same folder doesn't log again. The folder is only a
    /// dedupe key; it is never logged.
    @ObservationIgnored var appearanceLastLog: [UUID: (cwd: String, reason: String)] = [:]
    /// AI notification summarizer (#0246). Nil disables summarization. The
    /// app delegate wires `FoundationModelsNotificationSummarizer.makeIfAvailable()`.
    @ObservationIgnored public var notificationSummarizer: NotificationSummarizing?
    /// Where this store's settings-gated code paths read their toggles
    /// from: session/tab auto-naming (`handleWorkingDirectoryChange`,
    /// `updateTabAutoName`), notification summarization
    /// (`scheduleSummarization`), the system-notifications gate recorded by
    /// `makeBellDecisionRecord`, cursor/blink/font-size appearance applied by
    /// `applyAppearanceToAllSurfaces`, the footprint soft limit `init` hands
    /// to `footprintMonitor` (`FootprintMonitor(defaults:)`, read on each
    /// sample via `resolvedFootprintSoftLimitBytes(defaults:)`), and the
    /// global Theme names this `init` seeds `globalDarkThemeName` /
    /// `globalLightThemeName` from (after
    /// `ThemePreference.migrateAndSeedIfNeeded(into:)`), and the theme
    /// resolution `applyGlobalThemeForCurrentAppearance`/`applySelectionTheme`
    /// re-run on appearance/session changes.
    /// `PasteDispatcher.handlePasteRequest` and `QuitConfirmation
    /// .shouldQuitOrPrompt(store:)` (called from `Batty/BattyApp.swift`)
    /// both take a store and read its `preferences` internally.
    /// `QuitConfirmation.windowNeedsConfirmClose(window:defaults:)` instead
    /// takes a raw `UserDefaults`; its only caller, `WindowDelegate` in
    /// `Views/RootWindowView.swift`, passes the owning store's `preferences`.
    /// This list is not guaranteed exhaustive against future additions.
    ///
    /// Defaults to `.standard` — an init parameter, not a settable property,
    /// so nothing after construction can swap a store's preferences source
    /// out from under the paths above. Production never passes anything
    /// else. Unit tests that exercise a settings-gated path pass their own
    /// `TestDefaults().defaults` (`Support/TestDefaults.swift`) instead,
    /// since every concurrent `./build.sh unit` run on the machine shares
    /// `.standard` through one `cfprefsd` (#0426).
    @ObservationIgnored public let preferences: UserDefaults

    // Observed inputs of every window's derived chrome
    // (`themeChrome(for:)`). Each has one event-origin writer.

    /// The system appearance. Seeded in `init`; written after that only by
    /// `applyGlobalThemeForCurrentAppearance(isDark:)`, which runs from the
    /// appearance KVO observer.
    public internal(set) var appearanceIsDark: Bool
    /// The global Theme names for each appearance, `nil` for "Default".
    /// Seeded in `init`; written after that only by
    /// `setGlobalTheme(named:isDark:appearanceIsDark:)`.
    public internal(set) var globalDarkThemeName: String?
    public internal(set) var globalLightThemeName: String?
    /// The uncommitted global Theme preview, if any. Set by
    /// `previewGlobalTheme`; cleared by `endGlobalThemePreview` and
    /// `setGlobalTheme`. Owned by the store so a sheet's `onDismiss` can
    /// restore the committed Theme without the view tracking it.
    var globalThemePreviewName: String?
    /// Uncommitted Session Theme previews by Session id. Inserted by
    /// `previewSessionTheme`; removed by `setSessionTheme` and
    /// `endSessionThemePreviews`.
    var sessionThemePreviewNames: [UUID: String] = [:]
    @ObservationIgnored let themeChromeCache = ThemeChromeCache()

    /// The only route from the persisted background keys to a builder.
    @ObservationIgnored let backgroundGate: AppWideBackgroundGate

    /// The observable copy of the stored app-wide terminal opacity, because the
    /// gate isn't observable. Every `AppWideBackgroundEditor` path updates it
    /// through `applyAppWideBackgroundToAllSurfaces`.
    public private(set) var appWideTerminalOpacity: Double

    func setAppWideTerminalOpacity(_ opacity: Double) {
        guard appWideTerminalOpacity != opacity else { return }
        appWideTerminalOpacity = opacity
    }

    /// Whether a window must let the desktop show through. Computed so Panes
    /// closing, splits and overrides need no trigger of their own. Every Session
    /// counts, because selecting only the current one would flip the window on
    /// each Session switch. Native full screen stays opaque, as upstream Ghostty
    /// does, because its background turns gray. It depends on every Pane, so
    /// `WindowSeeThroughScope` is its only reader among views.
    public func isWindowSeeThrough(_ window: WindowRuntime) -> Bool {
        guard !window.isNativeFullScreen else { return false }
        return window.sessions.contains { session in
            session.tree.allPanes.contains {
                $0.kind == .terminal && $0.effectiveTerminalOpacity(appWide: appWideTerminalOpacity) < 1
            }
        }
    }

    /// Shared so one import's first-use cleanup runs once per launch. Building
    /// it touches no files. A `var` only so tests can point it at a temporary
    /// folder.
    @ObservationIgnored var backgroundImageImporter = TerminalBackgroundImageImporter(
        directory: TerminalBackgroundImageImporter.defaultDirectory(),
        cleanup: .deadProcessFolders
    )

    /// Separate because the app-wide copy is a setting that outlives every
    /// process, and Session, Pane and Tab copies live per process.
    @ObservationIgnored let appWideBackgroundImageImporter = TerminalBackgroundImageImporter(
        directory: TerminalBackgroundImageImporter.appWideDirectory(),
        cleanup: .allButRetained
    )

    /// Copies of Projects' background images. Building it touches no files. A
    /// `var` so tests can point its sources at their own folders, because the
    /// type isn't public and so can't be a parameter of the public `init`.
    @ObservationIgnored var projectBackgrounds: ProjectBackgroundLibrary
    /// The Background Images picker's model. Building it touches
    /// no files. A `var` for the same reason as `projectBackgrounds`.
    @ObservationIgnored lazy var backgroundImages: BackgroundImagesModel = makeBackgroundImagesModel()
    @ObservationIgnored lazy var backgroundCatalogScheduler = BackgroundCatalogScheduler(
        hosted: backgroundImages.hosted,
        clock: backgroundImages.hosted.clock,
        defaults: preferences
    )
    /// The reclaim started by the last Project Editor close, for tests to await.
    @ObservationIgnored var projectBackgroundReclaim: Task<Void, Never>?
    /// Tab images fetched because a synced selection named them. A `var` for
    /// the same reason as `projectBackgrounds`.
    @ObservationIgnored lazy var downloadedImages: DownloadedImageCache = makeDownloadedImageCache()
    /// The only hosts a Tab image is downloaded from: the built-in Background
    /// Sets catalog's.
    @ObservationIgnored lazy var tabImageAllowedHosts: Set<String> = Set(
        [BackgroundCatalog.builtInURL].compactMap { $0.host?.lowercased() }
    )
    /// Tab image downloads in flight, by identity, so two Sessions waiting for
    /// one image make one request.
    @ObservationIgnored var tabImageDownloads: [ProjectTabImage: Task<Void, Never>] = [:]
    /// The last batch `requestTabImages` started, for tests to await.
    @ObservationIgnored var tabImageRequest: Task<Void, Never>?

    /// On in Batty Beta and off in Prod (`docs/feature-flags.md`).
    @ObservationIgnored public let featureFlags: FeatureFlags

    /// The paired servers the remote gate reads. Tests replace it.
    @ObservationIgnored var remoteServerDirectory: RemoteServerDirectory = .shared {
        didSet { if followsRemoteServerNames { followRemoteServerNames() } }
    }
    /// What macOS says of the Remote Terminals helper's registration. Reading it registers nothing.
    /// Tests replace it, and a process that isn't Batty, such as theirs, never asks macOS.
    @ObservationIgnored var remoteHelperRegistration: @MainActor () -> BrokerAgentRegistrationState = {
        guard let variant = ServiceNames.Variant(bundleIdentifier: Bundle.main.bundleIdentifier) else { return .unknown }
        return GatewayAgentController(variant: variant).state
    }
    /// Set when the launch restored a remote Tab (#0847) or a Project
    /// Session that opens on a server, or such a Project opened (#0855).
    @ObservationIgnored var followsRemoteServerNames = false
    /// The last remote Tab closed in this launch that Reconnect Last Remote
    /// Terminal can reopen. In memory only.
    public internal(set) var lastClosedRemoteTab: ClosedRemoteTab?
    /// Remote Tabs closing because their terminal was ended or forgotten,
    /// which Reconnect Last Remote Terminal must not record.
    @ObservationIgnored var remoteTabsClosingUnrecorded: Set<UUID> = []
    /// Tabs closing because another one took over their terminal.
    @ObservationIgnored var remoteTabsBeingReplaced: Set<UUID> = []
    /// Removes the places of ended Tabs from their running Projects, one after
    /// another; the last one, for tests to await.
    @ObservationIgnored var runPlaceTask: Task<Void, Never>?
    /// Session id → what is followed of its running Project (`AppStateStore+RunArrangement.swift`).
    @ObservationIgnored var arrangementWatches: [UUID: RunArrangementWatch] = [:]
    /// Writes arrangements to servers; built on first use, never with `FeatureFlags.projectRuns` off.
    @ObservationIgnored lazy var arrangementSender: RunArrangementSender = makeArrangementSender()
    /// Paces the looks at a Session that changes. Tests pass a `TestClock`.
    @ObservationIgnored var arrangementClock: any SchedulingClock = SystemClock()
    /// Server pin → the check of the Sessions on what runs there, while it is
    /// under way.
    @ObservationIgnored var runCheckTasks: [String: Task<Void, Never>] = [:]
    /// End Remote Terminal's lookup or terminate still running, per Tab, so
    /// a second press doesn't start another.
    @ObservationIgnored var remoteEndsInFlight: [UUID: (token: UUID, task: Task<Void, Never>)] = [:]
    /// Remote Tabs whose close is being checked or is ending the terminal.
    @ObservationIgnored var remoteClosesInFlight: [UUID: RemoteCloseRun] = [:]
    /// The time limits of a close. Tests pass a `TestClock`.
    @ObservationIgnored var remoteCloseClock: any SchedulingClock = SystemClock()
    /// The last sign-in a remote action started, for tests to await.
    @ObservationIgnored var remoteSignInTask: Task<Bool, Never>?
    /// End Remote Terminal on a listed terminal with no Tab, per "pin/id".
    @ObservationIgnored var remoteListEndsInFlight: [String: (token: UUID, task: Task<Result<Void, GatewayCallError>?, Never>)] = [:]
    /// The first ask for this Mac's own Belfry key hashes; tests await it.
    @ObservationIgnored var localKeyProbe: Task<Void, Never>?
    /// The launch snapshot's remote copy, when a closed gate kept its remote
    /// Tabs or remote view Panes from being built. Every layout write puts
    /// them back, so they return at the next launch with the gate open.
    @ObservationIgnored private(set) var heldRemoteLayout: HostLayoutSnapshot.HeldRemote?
    /// What restored view Panes that read a server subscribe through; tests
    /// pass a fake.
    @ObservationIgnored let remoteViewData: any RemoteDataSubscribing
    /// Builds every one-step remote create's spec; tests swap in a fake channel.
    @ObservationIgnored var remoteTabSpecFactory: @MainActor (RemoteServerRef, RemoteTerminalRequest) -> RemoteTabSpec = {
        RemoteTabSpec(server: $0, request: $1)
    }
    /// Whether the app is on its way out; tests pass their own.
    @ObservationIgnored var isQuitting: () -> Bool = { HostTerminalLifecycle.isTerminating }
    /// The gateway the `batty remote` verbs call; tests pass a fake.
    @ObservationIgnored var remoteCalls: any GatewayCalling = GatewayClient.shared
    /// When programs of each server, by pin, opened a Pane or Tab without a question. On the clock's uptime.
    @ObservationIgnored var recentProgramSplits: [String: [Duration]] = [:]
    /// When programs of each server, by pin, changed something without a question. On the clock's uptime.
    @ObservationIgnored var recentProgramChanges: [String: [Duration]] = [:]
    /// The ones among them that saved a Project, or tried to.
    @ObservationIgnored var recentProgramProjectSaves: [String: [Duration]] = [:]
    /// The ones that moved the focus.
    @ObservationIgnored var recentProgramFocuses: [String: [Duration]] = [:]
    /// By row: the pin of the server whose request wrote it. Not saved: after a relaunch the text of such a row isn't told.
    @ObservationIgnored var programBellPins: [UUID: String] = [:]
    /// What in the key window gets the keys. Test seam.
    @ObservationIgnored var keyboardHolder: @MainActor (NSWindow) -> KeyboardHolder = AppStateStore.keyboardHolder(in:)
    /// Whether an input method is composing in what gets the keys of the window. Test seam.
    @ObservationIgnored var isComposing: @MainActor (NSWindow) -> Bool = {
        ($0.firstResponder as? any NSTextInputClient)?.hasMarkedText() == true
    }
    /// The window that the user comes back to while another app is active. Test seam.
    @ObservationIgnored var frontWindowProvider: () -> NSWindow? = {
        NSApplication.shared.modalWindow ?? NSApplication.shared.orderedWindows.first { $0.isVisible && $0.styleMask.contains(.titled) }
    }
    /// The latest Project rename's tag upkeep on remote terminals; each waits for
    /// the one before it. Tests await it.
    @ObservationIgnored var remoteProjectRetagTask: Task<Void, Never>?
    /// The `client` name agent creates send; tests set the other variant's.
    @ObservationIgnored var belfryClientName: String = BelfryTerminalTags.currentClientName
    /// Sign-ins to bound servers' accounts; tests pass one with a fake presenter.
    @ObservationIgnored var accountSignIn: AccountSignInStore = .shared
    /// The Remote Terminals toolbar item's registry; built on first use.
    @ObservationIgnored lazy var remoteTerminalRegistry: RemoteTerminalRegistry = makeRemoteTerminalRegistry()
    /// Permission prompts on the paired servers; built on first use, never with
    /// `FeatureFlags.promptAlerts` off (`updatePromptAlerts()`).
    @ObservationIgnored lazy var promptAlerts: RemotePromptAlerts = makePromptAlerts()
    /// Which Projects run on the paired servers; built on first use, never with
    /// `FeatureFlags.projectRuns` off.
    @ObservationIgnored lazy var runningProjects: RunningProjects = makeRunningProjects()
    /// Paces `remote terminate`'s forget retries while the ended terminal
    /// is still exiting. Tests pass a `TestClock`.
    @ObservationIgnored var remoteForgetClock: any SchedulingClock = SystemClock()
    /// Every live remote Tab's bridge, so a Tab doesn't take this Mac's own
    /// control from another Tab here.
    @ObservationIgnored let remoteControl: RemoteControlRegistry
    /// The Tabs that try again because their server answered.
    @ObservationIgnored let remoteReturns = RemoteReturnLine()

    /// Every tracked server, app-wide (#0691).
    public let servers = ServerRegistry()

    /// Opt-in tailnet sharing of tracked servers (#0694).
    public let tailnet = TailnetSharing.make()

    /// Builds a server entry (#0648). Tests replace it to inject
    /// scanners, probes and clocks.
    @ObservationIgnored var makeServerEntry: @MainActor (_ port: UInt16, _ url: URL?, _ backend: ServerBackend) -> ServerEntry = { port, url, backend in
        ServerEntry(port: port, url: url, backend: backend, startsBackendOnSetUp: false)
    }

    /// Finds PhotonHTTP's `photon` for `server serve` and Settings (#0693),
    /// off the main actor. Tests replace it.
    @ObservationIgnored var locatePhoton: @MainActor (_ searchPath: String?) async -> URL? = { searchPath in
        if let fake = PhotonUITestFake.override(environment: ProcessInfo.processInfo.environment) { return fake }
        return await Task.detached { PhotonExecutableLocator.locate(searchPath: searchPath) }.value
    }

    /// A free loopback port for a photon serve. Tests replace it.
    @ObservationIgnored var pickServePort: @MainActor () -> UInt16? = { LoopbackPortPicker.pick() }

    /// Finds the listener for `server share` (#0692), and who holds the
    /// `--port` of a photon serve. Tests replace it.
    @ObservationIgnored var serverPortScanner: PortListenerScanning = SystemPortListenerScanner()
    /// Asks a port that `server start` wants whether something answers there,
    /// and names who holds it. Tests replace them.
    @ObservationIgnored var serverPortProbe: HTTPProbing = URLSessionHTTPProbe(followsRedirects: false)
    @ObservationIgnored var serverCommandLine: @MainActor (pid_t) -> String? = { try? ProcessInspector.commandLine(pid: $0).get() }

    /// The Servers list's Copy actions. Tests replace it.
    @ObservationIgnored var copyToPasteboard: @MainActor (String) -> Void = { text in
        SystemClipboard.general.write(text)
    }

    /// Pastes waiting for the clipboard's text. Tests replace it.
    @ObservationIgnored lazy var pasteRequests = PasteRequests()

    /// The servers' home folders, for files dropped or pasted into remote Tabs. Tests replace it.
    @ObservationIgnored lazy var remoteServerHomes = RemoteServerHomes(data: remoteViewData)

    /// Builds the in-app static server backend for `batty server serve`
    /// (#0649). Tests replace it with one whose server never binds.
    @ObservationIgnored var makeInAppServerBackend: @MainActor (_ resolver: StaticFilePathResolver, _ injectsReloadScript: Bool) -> InAppStaticServerBackend = { resolver, injects in
        InAppStaticServerBackend(resolver: resolver, injectsReloadScript: injects)
    }

    /// Opens a URL in the default browser, for `serve --open`. Tests record
    /// calls instead.
    @ObservationIgnored var openURLInBrowser: @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) }

    /// Built on first access, so `projects.json` is never touched until a
    /// Projects surface reads it.
    public var projectStore: ProjectStore {
        if let existing = projectStoreStorage { return existing }
        let transport = sharedImageTransportFactory(featureFlags)
        let store = ProjectStore(fileURL: projectsFileURL, backend: projectSyncBackendFactory(), sharedImagesEnabled: transport != nil)
        projectStoreStorage = store
        store.onRemoteMerge = { [weak self] changes in self?.applyRemoteProjectChanges(changes) }
        if let transport {
            let images = SharedProjectImages(
                store: store,
                directory: projectBackgrounds.directory,
                transport: transport,
                clock: sharedImageClock,
                defaults: preferences,
                notificationCenter: sharedImageNotificationCenter
            )
            images.onArrival = { [weak self] project, path in self?.sharedImageArrived(project: project, path: path) }
            images.onTabArrival = { [weak self] projectID, image, path in self?.tabImageArrived(projectID: projectID, identity: image, path: path) }
            images.onTabEviction = { [weak self] paths in self?.tabImagesEvicted(paths) }
            images.pinnedTabDigests = { [weak self] in self?.pinnedDownloadedDigests() ?? [] }
            images.tabImageCache = { [weak self] in self?.downloadedImages }
            sharedProjectImagesStorage = images
        }
        return store
    }
    /// Nil without a transport, and nothing then touches the shared folder.
    var sharedProjectImages: SharedProjectImages? {
        _ = projectStore
        return sharedProjectImagesStorage
    }
    @ObservationIgnored private var sharedProjectImagesStorage: SharedProjectImages?
    /// Tests assign a fake, before the first read of `projectStore`.
    @ObservationIgnored var sharedImageTransportFactory: @MainActor (FeatureFlags) -> (any SharedImageTransport)? = { flags in
        AppStateStore.defaultSharedImageTransport(
            isTestProcess: ProjectSyncEntitlement.isTestProcess(),
            hasEntitlement: ProjectSyncEntitlement.isPresent(),
            isEnabled: flags.sharedProjectImages,
            make: {
                ICloudDriveImageFolder(
                    cloudDrive: ICloudDriveImageFolder.defaultCloudDrive(),
                    variantFolderName: SessionNameCache.resolvedDirectoryName())
            })
    }
    @ObservationIgnored var sharedImageClock: any SchedulingClock = SystemClock()
    @ObservationIgnored var sharedImageNotificationCenter: NotificationCenter = .default

    /// The same gate as the sync backend's, plus the flag: routine builds, tests
    /// and the VM have no entitlement, so they never reach iCloud Drive.
    static func defaultSharedImageTransport(
        isTestProcess: Bool,
        hasEntitlement: Bool,
        isEnabled: Bool,
        make: () -> any SharedImageTransport
    ) -> (any SharedImageTransport)? {
        guard !isTestProcess, hasEntitlement, isEnabled else { return nil }
        return make()
    }
    @ObservationIgnored private var projectStoreStorage: ProjectStore?
    /// Builds the sync backend for the Project store. Production
    /// returns one only when the binary carries the iCloud key-value
    /// entitlement and is not a test process; builds signed without a
    /// provisioning profile have no entitlement, and then Projects stay on
    /// this Mac. A test process never gets the real backend, even when the
    /// host is signed with the entitlement (Xcode's Test Navigator), because
    /// the backend would read and merge the developer's real iCloud store.
    @ObservationIgnored var projectSyncBackendFactory: @MainActor () -> (any ProjectSyncBackend)? = {
        AppStateStore.defaultProjectSyncBackend(
            isTestProcess: ProjectSyncEntitlement.isTestProcess(),
            hasEntitlement: ProjectSyncEntitlement.isPresent(),
            make: { ICloudKeyValueProjectSyncBackend() })
    }

    static func defaultProjectSyncBackend(
        isTestProcess: Bool,
        hasEntitlement: Bool,
        make: () -> any ProjectSyncBackend
    ) -> (any ProjectSyncBackend)? {
        guard !isTestProcess, hasEntitlement else { return nil }
        return make()
    }
    @ObservationIgnored let projectsFileURL: URL?
    /// Every open that `requestOpenProject` has started and that hasn't ended,
    /// by its id.
    @ObservationIgnored var pendingStartupOpens: [UUID: PendingStartupOpen] = [:]
    /// Opens of one Project on one server go one at a time.
    @ObservationIgnored var projectRunTurns = ProjectRunTurns()
    /// Starts whose answers didn't come, for the next open of the same Project.
    @ObservationIgnored let projectSentStarts = ProjectSentStarts()
    /// Every attach that `requestAttach` has started and that hasn't ended.
    @ObservationIgnored var pendingProjectAttaches: [UUID: PendingProjectAttach] = [:]
    /// The last attach; tests await it.
    @ObservationIgnored var projectAttachTask: Task<Void, Never>?
    /// Every End Project that hasn't ended.
    @ObservationIgnored var pendingProjectEnds: [UUID: PendingProjectEnd] = [:]
    /// What `batty remote terminate --project` last listed for each caller, by its Pane, until an
    /// End for that caller. Not when the Project ended otherwise: the next run isn't what was listed.
    @ObservationIgnored var listedProjectEnds: [ProjectRunKey: [UUID?: ProjectEndSummary]] = [:]
    @ObservationIgnored var leftProjectEnds: [ProjectRunKey: LeftProjectEnd] = [:]
    /// The last step of one, up to its question or its end; tests await it.
    @ObservationIgnored var projectEndTask: Task<Void, Never>?
    /// Every Restart of a Tab of a running Project that hasn't ended.
    @ObservationIgnored var pendingRunRestarts: [UUID: PendingRunRestart] = [:]
    /// The last step of one, up to its question or its end; tests await it.
    @ObservationIgnored var runRestartTask: Task<Void, Never>?
    /// The Tabs whose last Restart had no clear answer, and what they showed then. The next one
    /// always asks about the command.
    @ObservationIgnored var unclearRestarts: [UUID: RunPlace] = [:]
    /// Every Start Project Again that hasn't ended.
    @ObservationIgnored var pendingStartsAgain: [UUID: PendingStartAgain] = [:]
    /// The last step of one, up to its question or its end; tests await it.
    @ObservationIgnored var startAgainTask: Task<Void, Never>?
    /// The Sessions whose last Start Project Again had no clear answer, and the run that each showed
    /// then. The next one looks first, and always asks about commands.
    var unclearStartsAgain: [UUID: String] = [:]
    /// The same for the lost runs, also without a Session, until something of the Project runs.
    @ObservationIgnored var unclearLostRuns: [ProjectRunKey: String] = [:]
    /// The lasting notes about each Project's Sessions that the user has seen.
    @ObservationIgnored var shownProjectNotes: [UUID: Set<String>] = [:]
    /// Limits each question and start that an open sends to its server. Tests
    /// inject their own.
    @ObservationIgnored var projectRunClock: any SchedulingClock = SystemClock()
    /// Test seam: observes every request to bring a Window forward, including
    /// ones that find no `NSWindow` to act on (unit tests), so tests can pin
    /// when an activation is asked for. Nil in production.
    @ObservationIgnored var windowActivationObserver: ((WindowRuntime) -> Void)?
    @ObservationIgnored private var contentWindowWaiters: [CheckedContinuation<Void, Never>] = []
    /// Test seam: called when a `batty project open` is dropped because its
    /// limit passed while its server was looked up. Nil in production.
    @ObservationIgnored var lateProjectOpenObserver: (() -> Void)?
    /// Test seam: stands in for the Tab's terminal as the target of startup
    /// commands. Nil in production.
    @ObservationIgnored var startupInputSinkFactory: ((TabRuntime) -> any TerminalInputSink)?
    /// Time source for the startup-command readiness deadline. Tests inject a
    /// `TestClock`.
    @ObservationIgnored var startupReadinessClock: any SchedulingClock = SystemClock()
    /// Bounds a Project open's wait for the paired servers and for this Mac's
    /// own Belfry. Tests inject a
    /// `TestClock`.
    @ObservationIgnored var remoteListWaitClock: any SchedulingClock = SystemClock()
    /// The last Project open, which waits for the Project's folders and, when
    /// they matter, this Mac's own Belfry and the paired servers; tests await it.
    @ObservationIgnored var projectOpenTask: Task<Void, Never>?
    /// The last question about the folders of open Projects on a server.
    @ObservationIgnored var remoteHomeFolderCheck: Task<Void, Never>?
    /// Names the program in front for bells and clipboard questions. Tests
    /// assign a fixed closure.
    @ObservationIgnored var processIdentity: @MainActor (pid_t) -> ProcessInspector.Identity = { ProcessInspector.identity(pid: $0) }
    /// Wall clock for `Project.lastOpenedAt`. Tests assign a fixed closure.
    @ObservationIgnored var projectUsageClock: () -> Date = Date.init

    /// `scheduleSummarization`'s `Task`s, keyed by `BellFeedEntry.id`. A
    /// handle is cancelled when its row leaves the Feed
    /// (`BellFeedStore.onEntriesRemoved`) and dropped by the next
    /// `scheduleSummarization`'s membership prune. Tests read it through
    /// `summarizationTaskForTesting(entryID:)`.
    @ObservationIgnored private var summarizationTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var bellCaptureWriterStorage: BellCaptureWriter?
    /// Writer for the opt-in Bell Feed capture log (#0523). Created on first
    /// use; tests assign one pointed at a temporary directory beforehand.
    /// Touching this does no file I/O: the file and its directory are only
    /// created by the first enqueued record.
    public var bellCaptureWriter: BellCaptureWriter? {
        get {
            if bellCaptureWriterStorage == nil, let dir = BellCaptureWriter.defaultDirectory() {
                bellCaptureWriterStorage = BellCaptureWriter(directory: dir)
            }
            return bellCaptureWriterStorage
        }
        set { bellCaptureWriterStorage = newValue }
    }
    /// Called by `BattyShortcuts` (the NSEvent-monitor path) to open a new
    /// content window. The app delegate wires this to SwiftUI's captured
    /// `OpenWindowAction` — same wiring style as `onAllSessionsClosed`. Nil
    /// in unit tests and before the delegate sets it.
    @ObservationIgnored public var openWindowAction: (() -> Void)?
    /// Opens a content window presenting a known id: the restored Windows
    /// beyond the first (#0696). Set beside `openWindowAction`.
    @ObservationIgnored public var openWindowWithIDAction: ((WindowID) -> Void)?
    /// The #0696 launch restore pass. Idle unless the PTY host gate is on.
    @ObservationIgnored let hostRestore: HostRestoreCoordinator
    @ObservationIgnored var hostQuit: HostQuitSequence = .shared
    /// Window frames from the layout snapshot, applied once each window
    /// registers.
    @ObservationIgnored private var pendingRestoredFrames: [WindowID: CGRect]
    /// NSWindow → WindowID mapping. Populated from each window's view tree
    /// (via `WindowIDRegistrar`) so `BattyShortcuts` can identify the key
    /// window's `WindowRuntime` without relying on window-title heuristics.
    /// `@ObservationIgnored` — populated from AppKit callbacks, not from
    /// SwiftUI-update code (the #0229 hazard class).
    @ObservationIgnored private var nsWindowMap: [ObjectIdentifier: WindowID] = [:]
    /// Content windows in the order they most recently became key, oldest
    /// first, most recent last (#0439) — an array, not a single `WindowID?`,
    /// so closing the most-recently-key window falls back to the window key
    /// before it, not straight to the oldest. Fed by
    /// `noteContentWindowBecameKey(_:)`. `@ObservationIgnored` for the same
    /// reason as `nsWindowMap`: populated from AppKit callbacks, not
    /// SwiftUI-update code.
    @ObservationIgnored private var recentlyKeyWindowIDs: [WindowID] = []
    /// The Sessions the user was last in, for the Session picker. Written
    /// where the Session in front of the user changes, however it does:
    /// `noteSessionsShown(in:after:)` and `noteContentWindowBecameKey(_:)`.
    @ObservationIgnored private(set) var sessionRecency = SessionRecency()
    /// The content window menus target, observed so a `Commands` body that
    /// reads it re-runs when key moves between content windows or one closes.
    /// It stays on the last key content window while Settings, Help, the
    /// Project Editor or another app is key. Written only from window events
    /// (`contentWindowBecameKey(_:)` and the close path), never from
    /// `registerNSWindow` or `openWindowRuntime`, which can run inside a
    /// SwiftUI update (`viewDidMoveToWindow`, `RootWindowView.init`).
    public private(set) var keyContentWindowID: WindowID?
    /// Bumped once per Window removed. `windows` is ignored, so readers that
    /// iterate it (`openProjectIDs`) read this to re-run when a Window closes.
    private(set) var closedWindowCount = 0
    /// Token for the app-wide `NSWindow.didBecomeKeyNotification` observer
    /// that feeds `recentlyKeyWindowIDs`. Removed in `deinit` so a store
    /// discarded in a test doesn't leave a dangling observer on the shared
    /// `NotificationCenter`. `nonisolated(unsafe)`: a nonisolated `deinit`
    /// can't otherwise read a main-actor-isolated property whose type (`any
    /// NSObjectProtocol`) the compiler won't infer `Sendable` — safe because
    /// this property is only ever mutated on the main thread and only read
    /// in `deinit`, after every other reference is already gone.
    @ObservationIgnored private nonisolated(unsafe) var keyWindowObservation: NSObjectProtocol?
    /// Actuates app termination once `terminateIfLastContentWindowGone`
    /// decides no content windows remain (#0311). Defaults to the real
    /// `NSApp.terminate(nil)`. Tests override this so `removeWindow`/
    /// `unregisterNSWindow` can be exercised on the last window without ever
    /// invoking AppKit's real termination path — which is neither safe nor
    /// meaningful inside `swift test`/`xcodebuild test`.
    @ObservationIgnored public var terminateHandler: () -> Void = { NSApp.terminate(nil) }
    /// Guards against scheduling more than one deferred termination check at
    /// once (#0311) — `windowWillClose` calls both `unregisterNSWindow` and
    /// `removeWindow` synchronously in the same teardown, and either can
    /// satisfy `terminateIfLastContentWindowGone`'s guards first.
    @ObservationIgnored private var terminationScheduled = false
    var terminationIsScheduled: Bool { terminationScheduled }

    /// Set when `terminateIfLastContentWindowGone` held off quitting because
    /// the Project Editor had unsaved edits. Closing the editor then re-runs
    /// the check. See `AppStateStore+Quit.swift`.
    @ObservationIgnored var quitWhenEditorCloses = false

    /// True while the Project Editor window exists. Observed so File > New
    /// Session stays enabled for the editor's New Project chord when no
    /// content window is left. Written only from the editor controller's
    /// window build and close, never from a SwiftUI update.
    public internal(set) var projectEditorIsOpen = false

    /// Tests substitute the editor's view model; nothing else assigns it.
    @ObservationIgnored var projectEditorModelOverride: (@MainActor () -> ProjectEditorViewModel?)?
    /// One in-flight AI naming request per session, keyed by session id and
    /// tagged with the cwd it was issued for so a repeat report of the same
    /// cwd doesn't cancel-and-restart the request.
    @ObservationIgnored var nameSuggestionTasks: [UUID: (path: String, task: Task<Void, Never>)] = [:]
    /// In-memory memo of path -> suggestion (or nil for NONE/junk/error) so
    /// repeated cds into the same folder don't re-prompt the model. Distinct
    /// from `SessionNameCache` and deliberately never persisted — AI names
    /// are ephemeral and must re-resolve on every launch.
    @ObservationIgnored private var nameSuggestionMemo: [String: String?] = [:]
    private static let nameSuggestionMemoCap = 256
    /// One in-flight AI naming request per Tab, keyed by tab id (#0260).
    /// Shares `nameSuggestionMemo` with session naming — both are keyed
    /// purely by cwd, so a directory named for one session's anchor tab
    /// answers every other tab's request for that same directory without
    /// a second on-device model call.
    @ObservationIgnored var tabNameSuggestionTasks: [UUID: (path: String, task: Task<Void, Never>)] = [:]
    /// One question per Tab about the folder its title comes from.
    @ObservationIgnored private var folderTitleTasks: [UUID: Task<Void, Never>] = [:]
    /// One in-flight AI symbol request per Session (#0725), keyed and
    /// tagged like `nameSuggestionTasks`.
    @ObservationIgnored var symbolSuggestionTasks: [UUID: (path: String, task: Task<Void, Never>)] = [:]
    /// cwd -> accepted AI symbol (nil when declined or dropped by the
    /// agreement gate). In memory only, like `nameSuggestionMemo`.
    @ObservationIgnored private var symbolSuggestionMemo: [String: ProjectSymbol?] = [:]

    // MARK: - Per-window state

    /// All content windows. One element in the current (phase 2) single-window
    /// era; grows in `#0237` when `New Window` is added.
    @ObservationIgnored public private(set) var windows: [WindowRuntime]

    /// Ids of content windows that have closed. A view can be re-evaluated for
    /// a window after `removeWindow`, and without this record its id would look
    /// exactly like a window being opened: `runtimeForPresentedWindow` would
    /// create a runtime with a Session for a window nobody can see, and that
    /// Session would fail `terminateIfLastContentWindowGone`'s guard. Written
    /// only by `removeWindow`.
    @ObservationIgnored private var closedWindowIDs: Set<WindowID> = []

    /// What `initialWindowID` returns while `windows` is empty (#0316). Starts
    /// as the id `init` seeded `windows[0]` with, and is replaced by an id that
    /// has never been used when the last window closes, so a window opened
    /// during a held quit can't be given a closed id. A scene body must stay
    /// pure (`docs/swiftui-observation-rules.md`), so this value has to be on
    /// hand rather than computed on demand.
    @ObservationIgnored private var fallbackWindowID: WindowID

    /// The `WindowID` that `BattyApp`'s `WindowGroup` must use as its
    /// `defaultValue`. Exposing it here lets SwiftUI reuse `windows[0]`
    /// (seeded in `init`) for the first on-screen window rather than creating
    /// a phantom second runtime — the root cause of the #0251 wrong-window bug
    /// where `batty <path>` sessions landed in a runtime SwiftUI never showed.
    ///
    /// While `windows` is empty (#0316) it returns `fallbackWindowID` rather
    /// than indexing `windows[0]`. That state lasts for at least one run-loop
    /// turn after the last content window closes, and for as long as the
    /// Project Editor holds the quit (`terminateIfLastContentWindowGone`). The
    /// read is pure and stable between closes, so `defaultValue` can be
    /// re-evaluated freely.
    public var initialWindowID: WindowID {
        windows.first?.id ?? fallbackWindowID
    }

    /// The `WindowID` a New Window action must present. While no content
    /// window is registered it is `initialWindowID` — the runtime `init`
    /// already seeded — so opening the first window reuses it instead of
    /// creating a phantom second runtime (#0251). Once a content window is
    /// registered every call gets a fresh id. `openWindow(value:)` focuses an
    /// existing window presenting the same value rather than opening another,
    /// so presenting `initialWindowID` for a window that already shows it focuses
    /// that window. `LaunchWindowGuard` additionally checks for an existing
    /// SwiftUI content window before calling this (#0444).
    public func windowIDForNewWindow() -> WindowID {
        registeredContentWindowCount == 0 ? initialWindowID : WindowID()
    }

    /// True when a launch has finished with no content window registered, so
    /// the app must open one itself. AppKit can mark a launch as "state
    /// restored" and make SwiftUI skip its default window, leaving a menu bar
    /// and nothing else (#0444).
    public var launchNeedsContentWindow: Bool {
        registeredContentWindowCount == 0
    }

    /// The live `WindowRuntime` for `windowID`, or `nil`. Never creates one, so
    /// it is the lookup for anything that can run after the window has closed.
    public func existingWindowRuntime(for windowID: WindowID) -> WindowRuntime? {
        windows.first { $0.id == windowID }
    }

    /// The only entry point for view code resolving the `WindowID` a scene
    /// presents: `nil` for a window that has closed, otherwise the live runtime,
    /// created on first sight of a new id. `openWindow(value:)` and the
    /// `WindowGroup` default deliver only an id, so a new window's runtime can't
    /// be created any earlier than this.
    public func runtimeForPresentedWindow(_ windowID: WindowID) -> WindowRuntime? {
        guard !closedWindowIDs.contains(windowID) else { return nil }
        return openWindowRuntime(for: windowID)
    }

    /// Returns the `WindowRuntime` for `windowID`, creating one if it does not
    /// exist. Launch, New Window, and restoration (currently disabled) all
    /// converge here so a new scene and a new runtime are always created
    /// together. The initial window seeded in `init` uses a known `WindowID`;
    /// subsequent windows create a fresh runtime with a fresh `Session 1` in
    /// `$HOME` (no cross-window CWD inheritance).
    ///
    /// Not for view code: it can't tell a window being opened from one that has
    /// closed. Use `runtimeForPresentedWindow`.
    func openWindowRuntime(for windowID: WindowID) -> WindowRuntime {
        if let existing = windows.first(where: { $0.id == windowID }) {
            return existing
        }
        logger.info("openWindowRuntime: creating new runtime for windowID=\(windowID.value, privacy: .public)")
        let runtime = WindowRuntime(
            id: windowID,
            sessions: [],
            bellFeed: bellFeed,
            firedReminders: firedReminders,
            nameCache: nameCache,
            localFolders: localFolders
        )
        // Wire onAllSessionsClosed: closing the last session in a window
        // closes the window itself. RootWindowView maps this to an NSWindow
        // close via the window-close callback set in its view tree. The
        // app terminates separately when the last content window closes
        // (observed in unregisterNSWindow / windowWillClose path).
        // This closure is replaced by `RootWindowView` when the window's
        // view tree is live.
        runtime.onAllSessionsClosed = { [weak runtime] in
            guard let runtime else { return }
            logger.info("onAllSessionsClosed windowID=\(runtime.id.value, privacy: .public): no sessions remaining; requesting window close")
            runtime.closeWindowCallback?()
        }
        installWindowHooks(on: runtime)
        windows.append(runtime)
        return runtime
    }

    /// Removes the `WindowRuntime` with the given `id` from `windows`.
    /// Called from the window-close teardown path after all tabs in the
    /// window have been released. Safe to call with an unknown id. Also
    /// prunes `id` from the most-recently-key order (#0439) — belt-and-
    /// braces alongside `unregisterNSWindow`'s own pruning, since
    /// `WindowDelegate.windowWillClose` calls both in the same teardown and
    /// a test may call this one alone.
    ///
    /// Closing the last Window terminates Batty, so it is treated like a
    /// quit: scheduled system Reminder requests are kept. Closing any other
    /// Window removes them, as closing each of its Sessions would.
    public func removeWindow(id windowID: WindowID) {
        pruneRecentlyKeyWindowID(windowID)
        let isLastWindow = !windows.contains { $0.id != windowID }
        for request in windows.first(where: { $0.id == windowID })?.pendingStartupTrusts ?? [] {
            cancelStartupTrust(requestID: request.id)
        }
        for request in windows.first(where: { $0.id == windowID })?.pendingRunningProjects ?? [] {
            resolveRunningProject(requestID: request.id, openSeparateCopy: false)
        }
        for request in windows.first(where: { $0.id == windowID })?.pendingProjectEnds ?? [] {
            cancelProjectEnd(questionID: request.id)
        }
        for request in windows.first(where: { $0.id == windowID })?.pendingRestarts ?? [] {
            cancelRestart(questionID: request.id)
        }
        for request in windows.first(where: { $0.id == windowID })?.pendingStartsAgain ?? [] {
            cancelStartAgain(questionID: request.id)
        }
        for request in windows.first(where: { $0.id == windowID })?.pendingChangedProjects ?? [] {
            cancelChangedProject(questionID: request.id)
        }
        if let closing = windows.first(where: { $0.id == windowID }) {
            for session in closing.sessions {
                cancelReminderState(sessionID: session.id, keepSystemRequest: isLastWindow)
                firedReminders.remove(sessionID: session.id)
            }
        }
        let wasPresent = windows.contains { $0.id == windowID }
        windows.removeAll { $0.id == windowID }
        if wasPresent { closedWindowCount += 1 }
        dropStaleStartsAgain()
        refreshKeyContentWindowID()
        closedWindowIDs.insert(windowID)
        if windows.isEmpty, closedWindowIDs.contains(fallbackWindowID) {
            fallbackWindowID = WindowID()
        }
        logger.info("removeWindow windowID=\(windowID.value, privacy: .public); remaining windows=\(self.windows.count, privacy: .public)")
        // If no registered content windows remain and there was more than
        // one, the app can terminate. With a single-window history the
        // normal path is the onAllSessionsClosed → window close → this
        // remove → terminateIfLastContentWindowGone sequence.
        terminateIfLastContentWindowGone()
    }

    /// Terminates the app when no content windows remain in the registry.
    /// A content window is one registered via `registerNSWindow(_:for:)`.
    /// Help and Settings are not registered and therefore not counted.
    ///
    /// **Why the actuation is deferred (#0311).** `unregisterNSWindow`/
    /// `removeWindow` call this synchronously from `WindowDelegate
    /// .windowWillClose(_:)` — a genuine `NSWindowDelegate` callback running
    /// deep inside AppKit's own window-closing call stack (`_finishClosingWindow`
    /// → `postNotificationName:` → this delegate). Calling `NSApp.terminate(nil)`
    /// directly from there matches the field crash report's stack, and was
    /// directly reproduced: a Debug-configuration Beta build with this exact
    /// synchronous path (no deferral) crashed 2/2 trials closing its last
    /// window ~1.5-2s after launch, with a fully symbolicated stack trapping
    /// at `BattyCommands.keyWindow`'s `Array` subscript — see
    /// `issues/0311/BattyBeta-2026-08-07-011614-prefix-repro.ips` and
    /// `issues/0311.md`'s Notes for the method and full stack. The original
    /// *field* crash (1.1.0, Release configuration, no dSYM) is not itself
    /// symbolicated, so that specific binary's trap is a mechanism match
    /// rather than a byte-for-byte confirmed replay — but the mechanism
    /// itself, including which line traps, is no longer inferred.
    ///
    /// **This deferral is re-entrancy hygiene, not the crash fix.** `windows`
    /// is `@ObservationIgnored` (see its declaration above), so emptying it
    /// does not itself invalidate the `Commands` body — the re-evaluation
    /// that trapped was driven by some *other* pending SwiftUI transaction
    /// that AppKit's terminate-time run-loop spin happened to flush, not by
    /// this method's own writes. `BattyCommands.keyWindow`'s prior `store
    /// .windows[0]` (now `store.keyWindowOrFirstRegistered()`, fixed in the
    /// same #0311 diff) is what actually closed the crash: it is necessary
    /// and sufficient on its own — confirmed by the reproduction above,
    /// where the fixed build did not crash under the identical synchronous
    /// path. This deferral does not close the window in which `windows`
    /// can be observed empty from a re-evaluated `Commands` body — if
    /// anything it measurably *lengthens* that window, by keeping the app
    /// alive with an empty `windows` for an extra run-loop turn instead of
    /// terminating near-immediately. It is still worth doing on its own
    /// re-entrancy-hygiene merits (not calling `NSApp.terminate` from inside
    /// AppKit's own window-closing call stack), but every other trap-capable
    /// read of `windows` that can run during that widened gap remains
    /// reachable — see Gotchas in `issues/0311.md` for the known sites, left
    /// unfixed here and tracked as a follow-up.
    ///
    /// The fix defers only the *actuation* — `terminateHandler()` — to the next
    /// run-loop turn via `DispatchQueue.main.async`, so it executes outside any
    /// nested AppKit call stack rather than inside one. The state mutations
    /// that produced this decision (`windows.removeAll`, `nsWindowMap
    /// .removeValue`) are unchanged: they still happen synchronously, in the
    /// same place, before this method is even called. Nothing about the
    /// store's observable state is deferred — only the imperative call to quit.
    ///
    /// This is deliberately not the `Task`-hop AGENTS.md and the #0229
    /// regression warn against. That bug deferred a *write* that a second
    /// writer was racing over the same fact (model → AppKit focus vs. AppKit
    /// → model echo). `windows`/`nsWindowMap` do have other writers besides
    /// this method's own call sites — notably `openWindowRuntime(for:)`, which
    /// can append a new window (e.g. a New Window action) in the gap before
    /// the deferred block runs, exactly what
    /// `deferredTerminateAbortsIfANewWindowAppearsBeforeItRuns` exercises —
    /// so soundness here does **not** come from writer exclusivity. It comes
    /// from the deferred block re-reading live `self.windows`/
    /// `self.nsWindowMap` at execution time rather than trusting a captured
    /// decision: if the world moved on before the next turn, the stale
    /// decision aborts instead of terminating on outdated state. That is the
    /// same staleness-guard shape `docs/swiftui-observation-rules.md`
    /// prescribes for model-initiated AppKit follow-ups ("carries a
    /// staleness guard ... so a superseded follow-up can never fire late").
    /// A future writer of `windows`/`nsWindowMap` (#0234 will add some) must
    /// preserve this: the deferred block reads live store state, never a
    /// snapshot taken at decision time.
    func terminateIfLastContentWindowGone() {
        // The nsWindowMap only contains live registered windows. When it's
        // empty, all content windows have closed.
        guard nsWindowMap.isEmpty else { return }
        // Guard: if there are still WindowRuntime entries that haven't been
        // removed yet (e.g. due to concurrent teardown), also check windows.
        // A window with sessions still attached is not truly gone.
        guard windows.allSatisfy({ $0.sessions.isEmpty }) else { return }
        guard !holdQuitForUnsavedEditor() else { return }
        guard !terminationScheduled else { return }
        terminationScheduled = true
        logger.info("terminateIfLastContentWindowGone: no content windows remain; scheduling termination")
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.terminationScheduled = false
            guard self.nsWindowMap.isEmpty, self.windows.allSatisfy({ $0.sessions.isEmpty }) else {
                logger.info("terminateIfLastContentWindowGone: state changed before the deferred check ran; aborting")
                return
            }
            guard !self.holdQuitForUnsavedEditor() else { return }
            logger.info("terminateIfLastContentWindowGone: terminating (deferred)")
            self.nameCache.save()
            self.terminateHandler()
        }
    }

    // MARK: - NSWindow ↔ WindowID registry

    /// The number of registered content windows. Used by `BattyAppDelegate` to
    /// log the window count when handling external URL events — helps diagnose
    /// whether SwiftUI created a spurious second window (#0251 second root cause).
    public var registeredContentWindowCount: Int { nsWindowMap.count }

    // MARK: - XPC status (#0271)

    /// Snapshots current app state for the `status` XPC verb. Tab counting
    /// mirrors `BattyAppDelegate.applicationShouldTerminate`'s `totalTabs`
    /// computation — both walk every window's sessions' `tree.allPanes`.
    public func statusPayload() -> StatusPayload {
        let totalSessions = windows.reduce(0) { $0 + $1.sessions.count }
        // Only `.terminal`-kind panes contribute — a non-terminal pane's one
        // `TabRuntime` is a structural placeholder with no live Terminal
        // Session behind it (`PaneRuntime.kind`'s doc comment), and
        // `batty status`'s `tabCount` should report real tabs (#0315 review
        // round 1, finding 3).
        let totalTabs = windows.reduce(0) { acc, window in
            acc + window.sessions
                .flatMap { $0.tree.allPanes }
                .filter { $0.kind == .terminal }
                .flatMap { $0.tabs }
                .count
        }
        // #0361: ground truth about *this* process's own bundle, so a CLI
        // that connects to an already-registered endpoint (no bundle
        // resolution on its side at all) can still tell which on-disk app
        // it's talking to — the diagnostic gap that made the ambiguous
        // bundle-identifier bug undiagnosable in the first place.
        let bundleInfo = Bundle.main.infoDictionary
        let appVersion = (bundleInfo?["CFBundleShortVersionString"] as? String)
            ?? (bundleInfo?["CFBundleVersion"] as? String)
            ?? "unknown"
        return StatusPayload(
            pid: ProcessInfo.processInfo.processIdentifier,
            uptimeSeconds: Date().timeIntervalSince(launchDate),
            windowCount: windows.count,
            sessionCount: totalSessions,
            tabCount: totalTabs,
            bundlePath: Bundle.main.bundleURL.path,
            appVersion: appVersion
        )
    }

    // MARK: - XPC topology (#0274)

    /// Full topology for the `list` XPC verb: every window, its sessions,
    /// and each session's pane/tab tree. Purely a read over `windows` —
    /// see `TopologyPayloadBuilder.swift` for the walk. Never touches
    /// `selectedSessionID`, `focusedPaneID`, or `activeTabID`, so listing a
    /// background session's topology cannot steal focus or switch the
    /// active session.
    


    public func topologyPayload(includeDimensions: Bool = false) -> TopologyPayload {
        let backgrounds = TopologyBackgroundReader(identity: tabImageIdentity)
        return TopologyPayload(
            pid: ProcessInfo.processInfo.processIdentifier,
            windows: windows.map { $0.topologyPayload(includeDimensions: includeDimensions, reminderCalendar: reminderScheduler.calendar, backgrounds: backgrounds) }
        )
    }

    /// The answer to the `list` verb. Titles are settled first unless the
    /// request doesn't need them; nil, as from a caller without a payload,
    /// means the defaults.
    func topology(for request: ListRequest?) async -> TopologyPayload {
        if request?.skipsTitleWait != true { await settleFolderTitles() }
        return topologyPayload(includeDimensions: request?.includeDimensions ?? false)
    }





    /// The slice for a single session, for the `sessionInfo` XPC verb.
    ///
    /// `sessionID` resolves an explicit target across *all* windows (not
    /// just the key window) so a caller in a background session can ask
    /// about itself. `sessionID == nil` falls back to the focused session —
    /// resolved through `defaultTargetWindow()`'s single policy (#0439: the
    /// key content window, then the most recently key one, then the newest
    /// registered one, then `windows.first`), then that window's selected or
    /// first session. This is the seam #0257's `BATTY_SESSION_ID` env-var
    /// fallback slots into later: the eventual order is `--session` flag →
    /// `BATTY_SESSION_ID` → focused session, of which only the first and
    /// last exist today — the middle branch is #0257's to add, and it
    /// inserts here without changing this method's signature or the reply
    /// schema.
    ///
    /// Returns `nil` when an explicit `sessionID` doesn't resolve to any
    /// session in any window, or when there is no session to fall back to
    /// (no windows, or a window with an empty session list — both
    /// unreachable in practice since every window seeds one session, but
    /// handled rather than force-unwrapped).




    public func sessionInfoPayload(sessionID: UUID? = nil, includeDimensions: Bool = false) -> TopologySessionPayload? {
        if let sessionID {
            for window in windows {
                if let session = window.sessions.first(where: { $0.id == sessionID }) {
                    return session.topologyPayload(isActive: window.selectedSessionID == session.id, includeDimensions: includeDimensions, reminderCalendar: reminderScheduler.calendar, backgrounds: TopologyBackgroundReader(identity: tabImageIdentity))
                }
            }
            return nil
        }
        guard let window = defaultTargetWindow(),
              let session = window.selectedSession ?? window.sessions.first
        else {
            return nil
        }
        return session.topologyPayload(isActive: window.selectedSessionID == session.id, includeDimensions: includeDimensions, reminderCalendar: reminderScheduler.calendar, backgrounds: TopologyBackgroundReader(identity: tabImageIdentity))
    }




    /// The session to target when the XPC `session focus` verb (#0381)
    /// receives no explicit `--session` id and no `BATTY_SESSION_ID` env —
    /// the same "focused element" fallback `sessionInfoPayload(sessionID:
    /// nil)` and `focusedPaneIDFallback()` use, one tier up from the pane
    /// fallback (the session itself, not its focused pane). Window
    /// resolution goes through `defaultTargetWindow()` (#0439). `nil` only
    /// when there is no window/session to fall back to (unreachable in
    /// practice — every window seeds one session — but handled rather than
    /// force-unwrapped).
    public func focusedSessionIDFallback() -> UUID? {
        guard let window = defaultTargetWindow(),
              let session = window.selectedSession ?? window.sessions.first
        else { return nil }
        return session.id
    }

    // MARK: - XPC pane split (#0282)

    /// The pane to target when an XPC mutation verb (`pane split` #0282,
    /// later `pane close` #0283) receives no explicit pane id — the same
    /// "focused element" fallback `sessionInfoPayload(sessionID: nil)` uses
    /// one level up, resolved to the target *session*'s `focusedPaneID`
    /// rather than the session itself. Window resolution goes through
    /// `defaultTargetWindow()` (#0439). `nil` only when there is no
    /// window/session to fall back to (unreachable in practice — every
    /// window seeds one session — but handled rather than force-unwrapped).
    public func focusedPaneIDFallback() -> UUID? {
        guard let window = defaultTargetWindow(),
              let session = window.selectedSession ?? window.sessions.first
        else { return nil }
        return session.tree.focusedPaneID
    }

    /// The tab `tab rename` (`tabRenameForXPC`) and `tab close`
    /// (`AppXPCService+EditVerbs`) target when they receive no explicit
    /// `--tab` id and no `BATTY_TAB_ID` env — one tier below
    /// `focusedPaneIDFallback()`: the focused pane's active tab. Both verbs
    /// change a Tab, so they never guess one the user isn't looking at;
    /// `notify` and `tab focus` use the more lenient
    /// `terminalTabIDFallback()` instead (#0744). `nil` when there is no
    /// window/session/pane to fall back to (unreachable in practice,
    /// mirroring `focusedPaneIDFallback()`'s own note), **and also when the
    /// focused pane is not `.terminal`-kind** (#0332): a non-terminal pane's
    /// `activeTabID` names a structural placeholder Tab no view ever renders
    /// (`PaneRuntime.kind`'s doc comment), so acting on it would change a
    /// Tab the user can't see. Both callers turn `nil` into a "no tab to
    /// target" failure reply rather than silently accepting such a Tab.
    public func focusedTabIDFallback() -> UUID? {
        guard let paneID = focusedPaneIDFallback(),
              let window = defaultTargetWindow()
        else { return nil }
        for session in window.sessions {
            if let pane = session.tree.allPanes.first(where: { $0.id == paneID }) {
                guard pane.kind == .terminal else { return nil }
                return pane.activeTabID
            }
        }
        return nil
    }

    /// The tab `notify` and `tab focus` target with no `--tab` and no
    /// `BATTY_TAB_ID` (#0744): the focused Pane's active Tab when it is a
    /// terminal, otherwise the active Tab of the Session's most recently
    /// focused visible terminal Pane, so a focused status view doesn't make
    /// these verbs fail. Hidden Panes are skipped because a bell on them is
    /// seen nowhere, and a non-terminal Pane's placeholder Tab is never
    /// returned (#0332).
    public func terminalTabIDFallback() -> UUID? {
        guard let window = defaultTargetWindow(),
              let session = window.selectedSession ?? window.sessions.first
        else { return nil }
        let tree = session.tree
        if let focused = tree.root.findPane(id: tree.focusedPaneID), focused.kind == .terminal {
            return focused.activeTabID
        }
        return tree.mostRecentTerminalPane(includingHidden: false)?.activeTabID
    }

    /// Splits `paneID`'s owning session, adjacent to that pane — #0282's
    /// XPC `pane split` verb. Searches every window's every session (not
    /// just the key window) so a background-session target resolves
    /// identically to a foreground one, per #0257's "placement is relative
    /// to the target pane's own split tree" rule.
    ///
    /// Returns the new pane's id, or `nil` when `paneID` is not found in any
    /// window/session — the stale/unknown-id case `AppXPCService` turns into
    /// a failure reply (CLI exit `4`); the entire reason this verb moved to
    /// XPC instead of staying on the fire-and-forget `batty://` scheme.
    ///
    /// Never touches `selectedSessionID` — mutating a background target must
    /// not steal focus or switch the active session (#0257). See
    /// `SplitTree.splitPane(id:direction:ratio:command:)` for the
    /// tree-focus decision (moves only when `paneID` was already that
    /// tree's focused pane), and `keepsFocus: true` to leave focus where
    /// it is even then (`pane split --view`, #0744).
    /// `contentFactory` is `nil` by default (not the concrete
    /// `PaneRuntime.makeContent`), forwarded unchanged from whatever the
    /// caller passed — see `SplitTree.makePane`'s doc comment for why `nil`
    /// specifically (not "the production default") has to survive all the
    /// way down to the layer that can resolve a `.gitStatus` pane's
    /// directory, so an explicit test override isn't silently shadowed by
    /// path resolution.
    ///
    /// This verb is exactly the case #0349 named: it can target a Pane in a
    /// *background* Session (never touches `selectedSessionID`, per the
    /// paragraph above), so a non-terminal Pane created here must not start
    /// its watcher/poller/subprocess if `session` isn't the owning window's
    /// selected one — computed here, once, since this is the layer that
    /// actually has both `window.selectedSessionID` and `session.id` in
    /// hand, and threaded down through `SplitTree.splitPane`'s own
    /// `isSessionSelected` parameter to `PaneRuntime.init`'s `setUp(visible:)`.
    /// The same holds while the owning window is occluded, minimized or
    /// hidden (`WindowRuntime.isWindowVisible`), so the flag passed down is
    /// the Pane's effective visibility at creation.
    @discardableResult
    public func splitPane(
        id paneID: UUID,
        direction: SplitDirection,
        command: String? = nil,
        notifyOnExit: Bool = false,
        workingDirectory: String? = nil,
        kind: PaneContentKind = .terminal,
        processStatusPid: Int32? = nil,
        path: String? = nil,
        logsSettings: LogsStreamSettings? = nil,
        contentFactory: (@MainActor (PaneContentKind) -> (any PaneContentLifecycle)?)? = nil,
        source: PaneSource = .thisMac,
        keepsFocus: Bool = false,
        openedByAgent: Bool = false
    ) -> UUID? {
        for window in windows {
            if let session = window.sessions.first(where: { $0.tree.root.contains(paneID: paneID) }) {
                let isSessionSelected = window.selectedSessionID == session.id && window.isWindowVisible
                if let newPane = session.tree.splitPane(id: paneID, direction: direction, command: command, notifyOnExit: notifyOnExit, workingDirectory: workingDirectory, kind: kind, processStatusPid: processStatusPid, path: path, logsSettings: logsSettings, contentFactory: contentFactory, source: source, remoteViewsGateOpen: remoteViewsGateOpen, movesFocus: !keepsFocus, isSessionSelected: isSessionSelected) {
                    let event = WatchEventPayload(type: "pane_split", sessionID: session.id, targetPaneID: newPane.id)
                    AppEventWatcher.shared.send(eventType: event.type, payload: event)
                    if openedByAgent, newPane.kind == .terminal {
                        newPane.tabs.first?.markOpenedByAgent()
                    }
                    return newPane.id
                }
            }
        }
        return nil
    }

    // MARK: - XPC pane split `--unique` (#0383)

    /// The source a split of `paneID` into a `kind` Pane would get, after
    /// inheritance: a view split from a remote Tab reads its server while the
    /// remote views gate is open. `source` when `paneID` is unknown.
    func effectiveSplitSource(paneID: UUID, kind: PaneContentKind, path: String? = nil, processStatusPid: Int32? = nil,
                              source: PaneSource = .thisMac) -> PaneSource {
        for window in windows {
            if let session = window.sessions.first(where: { $0.tree.root.contains(paneID: paneID) }) {
                return session.tree.effectiveSplitSource(forPaneID: paneID, kind: kind, path: path, processStatusPid: processStatusPid,
                                                         source: source, remoteViewsGateOpen: remoteViewsGateOpen) ?? source
            }
        }
        return source
    }

    /// The "find" half of `pane split --view <kind> --unique`: a visible
    /// Pane of `kind` already in `paneID`'s owning Session, or `nil` when
    /// none exists — `AppXPCService` falls through to `splitPane` unchanged
    /// when this returns `nil`.
    ///
    /// Matches `PaneRuntime.kind` directly — the same field #0379 exposes
    /// over the wire as `TopologyPanePayload.kind` (`docs/pane-kinds.md`
    /// §5's "one string, three call sites") — rather than growing a second
    /// way to ask what kind a Pane is. Unlike that wire field,
    /// `PaneRuntime.kind` is never optional: it has been a concrete,
    /// always-populated `PaneContentKind` since #0315, well before #0379
    /// added the wire projection for stale-reader compatibility. The
    /// "kind unknown" question #0383 raises for a stale reader therefore
    /// does not apply here — this only ever runs inside a live app process
    /// comparing its own Panes' real, concrete kinds, never round-tripping
    /// through the optional payload type.
    ///
    /// Scope is the target Session, not the Window and not the app
    /// (#0383's pinned match rule) — mirrors `splitPane`'s own
    /// same-Session resolution via `paneID`. Hidden Panes never match
    /// (`SplitTree.visiblePanes`, not `.allPanes`): a hidden Pane isn't
    /// "showing," and `pane show` (#0382) is the verb for un-hiding one.
    /// `viewOptions` differences (a different `--path`/`--pid`) never
    /// defeat the match — the first visible Pane of `kind`, in the
    /// Session's existing depth-first pane ordering, wins deterministically
    /// when more than one exists.
    ///
    /// Always `nil` for `kind == .terminal` — there is no sensible "the
    /// terminal Pane" to find (#0383's issue text). The CLI already
    /// rejects `--unique` without a non-terminal `--view` before this ever
    /// round-trips over XPC, but the invariant belongs here too: without
    /// it, `.terminal` would match the *first visible terminal Pane in the
    /// Session*, almost always the split's own source Pane, so `pane
    /// split --view terminal --unique` (or a caller that bypasses the CLI
    /// check some other way) would silently hand back the caller's own
    /// pane id instead of ever splitting.
    ///
    /// The Pane's source must match too (#0874), so `--unique --server
    /// cameron` never returns a local Pane and a plain `--unique` never
    /// returns one that reads a server. The caller passes the source the
    /// split would build (`effectiveSplitSource`), so a plain `--unique` from
    /// a remote Tab finds the server Git Status it made before.
    public func findUniquePane(paneID: UUID, kind: PaneContentKind, source: PaneSource = .thisMac) -> UUID? {
        guard kind != .terminal else { return nil }
        for window in windows {
            if let session = window.sessions.first(where: { $0.tree.root.contains(paneID: paneID) }) {
                return session.tree.visiblePanes.first { $0.kind == kind && $0.source == source }?.id
            }
        }
        return nil
    }

    // MARK: - XPC pane close (#0283)

    /// Ends every Tab's Terminal Session in `paneID` and removes its region
    /// from its owning session's split tree — #0283's XPC `pane close`
    /// verb. This method is XPC-only: the non-terminal Pane header's close
    /// button (#0378's `PaneView.paneCloseButton`) calls
    /// `closeNonTerminalPane(id:)` below instead, not this one, so it never
    /// reports a GUI click as `fromCli: true`.
    /// Searches every window's every session, same as `splitPane`, so a
    /// background-session target resolves identically to a foreground one;
    /// the actual mutation happens in `WindowRuntime.closePane`, which
    /// never touches `selectedSessionID` unless the closed pane emptied
    /// its own session (in which case `removeSession`'s existing,
    /// already-safe "only reassign if the removed session was selected"
    /// behavior applies).
    ///
    /// Refuses (`.refusedLastPane`) rather than closing the app's very last
    /// pane across every window: see `PaneCloseOutcome.refusedLastPane` — an
    /// unattended XPC caller must not have a one-command path into #0217's
    /// silent-quit cascade. There is still no UI path that lets the caller
    /// *confirm and proceed* past a refusal outcome
    /// (`.needsConfirmation`/`.refusedLastPane`) — this verb surfaces the
    /// refusal and stops, rather than bypassing the guard or force-closing.
    ///
    /// The refusal condition counts panes directly (`totalPanes == 1`)
    /// rather than proxying through `windows.count == 1` — a `WindowRuntime`
    /// can linger in `windows` with an empty `sessions` array (its own doc
    /// comment on `closeWindowCallback` notes a session can close before the
    /// view tree wires up the real NSWindow), which would make the
    /// window-count proxy read `false` while the app genuinely has one pane
    /// left. Counting panes is immune to that: an empty `WindowRuntime`
    /// contributes zero to the sum either way.
    @discardableResult
    public func closePane(id paneID: UUID, force: Bool = false) -> PaneCloseOutcome {
        let totalPanes = windows.reduce(0) { $0 + $1.sessions.reduce(0) { $0 + $1.tree.allPanes.count } }
        for window in windows where window.sessions.contains(where: { $0.tree.root.contains(paneID: paneID) }) {
            // #0396: this verb is XPC-only (see the doc comment above) — a
            // pane close that empties its Session is CLI-origin, not the
            // GUI/PTY-origin default `WindowRuntime.closePane` otherwise
            // assumes.
            return window.closePane(id: paneID, refuseIfAppsLastPane: totalPanes == 1, fromCli: true, force: force)
        }
        return .unknownPane
    }

    /// The XPC `paneClose` verb: `closePane(id:)` plus a reply naming the
    /// Pane, its Session, the Pane's Tabs in order and whether the Session
    /// closed with it, captured before the close.
    func paneCloseForXPC(id paneID: UUID, force: Bool = false) -> CLIOutcome<PaneCloseReply> {
        let session = windows.flatMap(\.sessions).first { $0.tree.root.contains(paneID: paneID) }
        let pane = session?.tree.allPanes.first { $0.id == paneID }
        let tabs = pane?.tabs ?? []
        let allTabIDs = tabs.map(\.id)
        let tabIDs = pane?.kind == .terminal ? allTabIDs : []
        let busy = tabs.filter(\.needsConfirmClose).compactMap(\.runningTrackedCommand)
        let running = tabs.compactMap(\.runningTrackedCommand)
        let bells = bellFeed.rowCounts(matchingTabIDs: Set(allTabIDs))
        switch closePane(id: paneID, force: force) {
        case .closed:
            let sessionClosed = session.map { windowOwning(sessionID: $0.id) == nil }
            return .success(PaneCloseReply(paneID: paneID, sessionID: session?.id, closedTabIDs: tabIDs.isEmpty ? nil : tabIDs, sessionClosed: sessionClosed, removedBellCount: bells.total, removedUnreadBellCount: bells.unread, endedCommands: force && !running.isEmpty ? running : nil))
        case .unknownPane:
            return .failure("unknown pane id")
        case .needsConfirmation:
            return .failure(CloseRefusal.message(scope: "pane", commands: busy))
        case .refusedLastPane:
            return .failure("refusing to close the app's last pane")
        }
    }

    // MARK: - GUI non-terminal pane close (#0378)

    /// The GUI counterpart to `closePane(id:)` above: closes a non-terminal
    /// Pane on behalf of a mouse click on `PaneView.paneCloseButton`, the
    /// close control in the non-terminal Pane header's top-left corner.
    /// Finds the pane's owning window the same way `closePane(id:)` does,
    /// then delegates to `WindowRuntime.closeNonTerminalPane(_:)` — the
    /// same method ⌘W on a non-terminal pane calls
    /// (`closeFocusedTab()`/`requestCloseFocusedTab()`) — so a mouse click
    /// and ⌘W agree on both `refuseIfAppsLastPane: false` (#0334's
    /// contract; unlike `closePane(id:)` above, which refuses the app's
    /// last pane) and `fromCli: false` (#0396; unlike `closePane(id:)`
    /// above, which is XPC-only and always passes `true`).
    @discardableResult
    public func closeNonTerminalPane(id paneID: UUID) -> PaneCloseOutcome {
        for window in windows where window.sessions.contains(where: { $0.tree.root.contains(paneID: paneID) }) {
            return window.closeNonTerminalPane(paneID)
        }
        return .unknownPane
    }

    // MARK: - XPC session close (#0382)

    /// Outcome of `closeSessionForXPC(id:)` — the app-side source of the
    /// XPC `session close` verb. Mirrors `PaneCloseOutcome`'s shape one
    /// tier up.
    public enum SessionCloseOutcome: Equatable, Sendable {
        /// The session was closed: every Tab's Terminal Session across its
        /// panes ended and the session left its window.
        case closed
        /// No session with that id exists in any window — the
        /// stale/unknown-id case `AppXPCService` turns into a failure
        /// reply (CLI exit `4`).
        case unknownSession
        /// At least one Tab across the session's panes reports
        /// `TabRuntime.needsConfirmClose` (today: a command Batty tracks,
        /// `-c` / `--wait`, is running; #0779) — the session-level
        /// counterpart of `PaneCloseOutcome.needsConfirmation` (#0283).
        /// There is no UI to confirm over XPC, so the close is refused
        /// unless the caller passed `force`. The Sidebar's own "Close"
        /// control sweeps the same guard via `WindowRuntime
        /// .requestRemoveSession(id:)` (#0396) and raises a confirmation
        /// dialog instead. The scan covers every Tab across the session's
        /// Panes and refuses before mutating anything.
        case needsConfirmation
        /// Closing would leave the app with zero sessions across every
        /// window — the session-level counterpart of `PaneCloseOutcome
        /// .refusedLastPane`. An unattended XPC caller must not have a
        /// one-command path into #0217's silent-quit cascade.
        case refusedLastSession
    }

    /// `session close` (#0382): ends every Tab's Terminal Session across
    /// `sessionID`'s panes and removes the session — reusing this class's
    /// own `removeSession(id:)` for the actual mutation, wrapped with the
    /// same refusal shape `closePane(id:)` already applies one tier down:
    /// refuse rather than close when a Tab needs confirmation XPC has no
    /// UI to give, and refuse rather than leave the app with zero
    /// sessions.
    ///
    /// **#0396 update:** `session_destroyed` now emits from
    /// `WindowRuntime.removeSession(id:fromCli:)` itself — the single
    /// choke point every `removeSession`-based removal path funnels
    /// through (this verb, the Sidebar's "Close" control via
    /// `requestRemoveSession`, and the `closeTab`/`closePane` cascades) —
    /// rather than only from this `AppStateStore` wrapper. This call
    /// passes `fromCli: true` so the event correctly reports XPC origin,
    /// matching `focusSessionForXPC`/`focusPaneForXPC`/`focusTabForXPC`'s
    /// existing convention.
    ///
    /// **Still not universal**: closing a whole `NSWindow` (red button,
    /// ⌘⇧W) never calls `removeSession` at all —
    /// `RootWindowView.windowWillClose` tears the window down and calls
    /// `removeWindow(id:)`, which does `windows.removeAll { ... }`
    /// directly, dropping every Session the window held with no
    /// `session_destroyed` for any of them. A `batty watch` consumer must
    /// not assume Session removal is fully covered; this remaining gap is
    /// left to #0145 (or a follow-up) rather than decided here.
    ///
    /// Never touches `selectedSessionID` beyond what `removeSession`
    /// itself already does (reassigning selection only when the *closed*
    /// session was the one selected) — mutating a background target must
    /// not steal focus or switch the active session (#0257).
    @discardableResult
    public func closeSessionForXPC(id sessionID: UUID, force: Bool = false) -> SessionCloseOutcome {
        guard let window = windowOwning(sessionID: sessionID),
              let session = window.sessions.first(where: { $0.id == sessionID })
        else { return .unknownSession }
        if !force, session.tree.allPanes.flatMap(\.tabs).contains(where: { $0.needsConfirmClose }) {
            logger.notice("closeSessionForXPC: refused session=\(sessionID, privacy: .public) reason=needs-confirmation")
            return .needsConfirmation
        }
        let totalSessions = windows.reduce(0) { $0 + $1.sessions.count }
        guard totalSessions > 1 else {
            logger.notice("closeSessionForXPC: refused session=\(sessionID, privacy: .public) reason=last-session-in-app")
            return .refusedLastSession
        }
        removeSession(id: sessionID, fromCli: true)
        return .closed
    }

    /// The XPC `sessionClose` verb: `closeSessionForXPC(id:)` plus a reply
    /// naming the Panes (tree order) and Tabs (Pane order) it closed,
    /// captured before the close.
    func sessionCloseForXPC(id sessionID: UUID, force: Bool = false) -> CLIOutcome<SessionCloseReply> {
        let panes = session(id: sessionID)?.tree.allPanes ?? []
        let paneIDs = panes.map(\.id)
        let tabs = panes.flatMap(\.tabs)
        let tabIDs = panes.filter { $0.kind == .terminal }.flatMap { $0.tabs.map(\.id) }
        let busy = tabs.filter(\.needsConfirmClose).compactMap(\.runningTrackedCommand)
        let running = tabs.compactMap(\.runningTrackedCommand)
        let bells = bellFeed.rowCounts(matchingTabIDs: Set(tabs.map(\.id)))
        switch closeSessionForXPC(id: sessionID, force: force) {
        case .closed:
            return .success(SessionCloseReply(sessionID: sessionID, closedPaneIDs: paneIDs, closedTabIDs: tabIDs.isEmpty ? nil : tabIDs, removedBellCount: bells.total, removedUnreadBellCount: bells.unread, endedCommands: force && !running.isEmpty ? running : nil))
        case .unknownSession:
            return .failure("unknown session id")
        case .needsConfirmation:
            return .failure(CloseRefusal.message(scope: "session", commands: busy))
        case .refusedLastSession:
            return .failure("refusing to close the app's last session")
        }
    }

    /// Registers the association between an `NSWindow` and its `WindowID`.
    /// Called from `RegistrarNSView.viewDidMoveToWindow` (`WindowIDRegistrar`'s
    /// backing view) synchronously, as soon as the view is attached to its
    /// window — not deferred off the update pass (#0437). Safe to call
    /// multiple times — idempotent per window.
    ///
    /// **Backstop for #0439.** If `nsWindow` is already key at registration
    /// time — `viewDidMoveToWindow` can run after AppKit has already made the
    /// window key, e.g. a window shown and activated in the same run-loop
    /// turn — this also records it in `recentlyKeyWindowIDs` directly,
    /// rather than waiting for a `didBecomeKeyNotification` that already
    /// fired before the window was registered and so was filtered out by
    /// `handleWindowDidBecomeKey`'s `nsWindowMap` lookup.
    ///
    /// **First mount focus (#0611).** The first registration of a window
    /// requests focus for its selected Session's focused Tab, the launch and
    /// New Window case. The request writes no observed state and makes no
    /// responder change here: `TerminalSurfaceFocuser.focusWhenReady` runs
    /// its first attempt on a later turn and retries until the placeholder
    /// has mounted and revealed the terminal.
    ///
    /// **After a quit that didn't happen (#1098).** A new Window switches
    /// layout saving and terminal closing back on (`HostQuitSequence`). That
    /// writes no observed state and touches no AppKit view, so it may run
    /// here. A closed Window's id is skipped: its view can be evaluated again.
    public func registerNSWindow(_ nsWindow: NSWindow, for windowID: WindowID) {
        let wasNew = nsWindowMap[ObjectIdentifier(nsWindow)] == nil
        nsWindowMap[ObjectIdentifier(nsWindow)] = windowID
        if wasNew {
            if !closedWindowIDs.contains(windowID) { hostQuit.contentWindowRegistered(store: self) }
            if let frame = pendingRestoredFrames.removeValue(forKey: windowID) {
                applyRestoredFrame(frame, to: nsWindow, windowID: windowID)
            }
            windows.first { $0.id == windowID }?.focusSelectedTerminal()
            let waiters = contentWindowWaiters
            contentWindowWaiters = []
            for waiter in waiters { waiter.resume() }
            logger.debug("registerNSWindow: windowID=\(windowID.value, privacy: .public) registeredContentWindows=\(self.nsWindowMap.count, privacy: .public)")
        }
        if nsWindow.isKeyWindow {
            noteContentWindowBecameKey(windowID)
        }
    }

    /// Returns once a content window is there: at once in a running app, soon
    /// after its launch otherwise. Until then a new Session has no window.
    func contentWindowRegistered() async {
        if !nsWindowMap.isEmpty { return }
        await withCheckedContinuation { contentWindowWaiters.append($0) }
    }

    /// Opens a Session at `path` for `batty new` and brings its Window
    /// forward; nil when there is no window.
    func newSessionForXPC(path: String) -> SessionNewReply? {
        guard let session = addSession(workingDirectory: path), let window = windowOwning(sessionID: session.id) else { return nil }
        window.setSelectedSession(id: session.id)
        activateWindow(window)
        return SessionNewReply(sessionID: session.id, paneID: session.tree.focusedPaneID)
    }

    /// A window operation can't run inside registration (it may be inside
    /// SwiftUI's update), so the frame is set on the next turn, and only if
    /// the window is still registered for the same id and the frame is on a
    /// screen.
    private func applyRestoredFrame(_ frame: CGRect, to nsWindow: NSWindow, windowID: WindowID) {
        DispatchQueue.main.async { [weak self, weak nsWindow] in
            guard let self, let nsWindow, self.nsWindowMap[ObjectIdentifier(nsWindow)] == windowID else { return }
            guard NSScreen.screens.contains(where: { $0.visibleFrame.intersects(frame) }) else { return }
            nsWindow.setFrame(frame, display: true)
        }
    }

    /// Opens the restored Windows beyond the first (#0696), once the scene's
    /// `openWindow` action is known. Called at the first quiescence after
    /// launch, never from a view update.
    public func openRestoredWindows() {
        let registered = Set(nsWindowMap.values)
        let unopened = windows.dropFirst().filter { !registered.contains($0.id) }
        guard !unopened.isEmpty else { return }
        guard let open = openWindowWithIDAction else {
            logger.error("openRestoredWindows: no openWindow action yet; \(unopened.count, privacy: .public) restored window(s) not shown")
            return
        }
        for window in unopened { open(window.id) }
    }

    /// Removes a closed window from the registry. Called from the window's
    /// NSWindowDelegate `windowWillClose` path after teardown (releasing
    /// tabs, host). Triggers app termination when the last content window
    /// has been closed. Also prunes the closed window from
    /// `recentlyKeyWindowIDs` (#0439) — resolved via `nsWindowMap` before
    /// that entry is removed, since a `WindowID` doesn't derive from the
    /// `NSWindow` any other way.
    public func unregisterNSWindow(_ nsWindow: NSWindow) {
        if let windowID = nsWindowMap[ObjectIdentifier(nsWindow)] {
            pruneRecentlyKeyWindowID(windowID)
        }
        nsWindowMap.removeValue(forKey: ObjectIdentifier(nsWindow))
        refreshKeyContentWindowID()
        logger.info("unregisterNSWindow: registered content windows remaining=\(self.nsWindowMap.count, privacy: .public)")
        terminateIfLastContentWindowGone()
    }

    /// True when `nsWindow` is the only registered content window, so
    /// closing it quits Batty.
    public func isLastRegisteredContentWindow(_ nsWindow: NSWindow) -> Bool {
        nsWindowMap.count == 1 && nsWindowMap[ObjectIdentifier(nsWindow)] != nil
    }

    /// True when `NSApp.keyWindow` is a registered content window (as opposed
    /// to Settings, Help, or panels). Replaces the `mainWindowIsKey()` heuristic
    /// that breaks under `WindowGroup` (identifiers differ per window).
    public func keyWindowIsContentWindow() -> Bool {
        guard let key = NSApplication.shared.keyWindow else { return false }
        return nsWindowMap[ObjectIdentifier(key)] != nil
    }

    /// The `WindowRuntime` for the currently-key content window, if any.
    /// Returns `nil` in unit-test contexts where no window is key.
    /// Used by `BattyShortcuts` to target shortcut dispatch at the right window.
    public func keyWindowRuntime() -> WindowRuntime? {
        guard let key = NSApplication.shared.keyWindow,
              let windowID = nsWindowMap[ObjectIdentifier(key)] else { return nil }
        return windows.first { $0.id == windowID }
    }

    /// Records that `id`'s content window just became key — the single
    /// write path for `recentlyKeyWindowIDs` (#0439). Moves `id` to the most
    /// recent position rather than appending a duplicate. Pure and total —
    /// no `NSWindow`/`NSApp` reads — so tests drive it directly, since
    /// `NSApp.keyWindow` can't be controlled headlessly (`CrossWindowBehaviorTests`'
    /// documented finding). Called from `contentWindowBecameKey(_:)` and,
    /// as a backstop, from `registerNSWindow` when the window is already key
    /// at registration.
    func noteContentWindowBecameKey(_ id: WindowID) {
        recentlyKeyWindowIDs.removeAll { $0 == id }
        recentlyKeyWindowIDs.append(id)
        if let shown = windows.first(where: { $0.id == id })?.selectedSessionID { sessionRecency.note(shown) }
    }

    /// The selection of `window` changed from `previous`. Counts only in the
    /// Window the user is in; another one's Session counts once the user goes
    /// there. The previous one is noted too, for a Window that no key event
    /// has reported yet.
    private func noteSessionsShown(in window: WindowRuntime, after previous: UUID?) {
        guard defaultTargetWindow() === window else { return }
        if let previous, window.sessions.contains(where: { $0.id == previous }) { sessionRecency.note(previous) }
        if let shown = window.selectedSessionID { sessionRecency.note(shown) }
    }

    /// Test seam (#0439): lets `DefaultTargetWindowTests` assert pruning
    /// actually shrinks `recentlyKeyWindowIDs`, since `defaultTargetWindow()`'s
    /// own registered-id filter already makes a stale, unpruned entry
    /// harmless to *resolution* — a resolution-only test can't tell "pruned"
    /// from "merely filtered out at read time" apart.
    var recentlyKeyWindowIDsCountForTesting: Int { recentlyKeyWindowIDs.count }

    /// Removes `id` from the most-recently-key order, e.g. once its window
    /// has closed. No-op if `id` isn't tracked. Private: the only callers are
    /// `unregisterNSWindow` and `removeWindow(id:)`, which both run on real
    /// window-close paths; tests exercise pruning through those, not this
    /// helper directly, so the removal behavior is verified against the
    /// production call sites rather than a copy of it.
    private func pruneRecentlyKeyWindowID(_ id: WindowID) {
        recentlyKeyWindowIDs.removeAll { $0 == id }
    }

    /// Points `keyContentWindowID` at the most recently key content window
    /// that is still registered and still has a runtime, or nil. Called from
    /// the window-close path only. Assigns only on change, so closing a
    /// window that was not key notifies nobody.
    private func refreshKeyContentWindowID() {
        let registeredIDs = Set(nsWindowMap.values)
        let next = recentlyKeyWindowIDs.last { id in
            registeredIDs.contains(id) && windows.contains { $0.id == id }
        }
        if next != keyContentWindowID { keyContentWindowID = next }
    }

    /// `NSWindow.didBecomeKeyNotification` handler, installed app-wide
    /// (`object: nil`) in `init`. Filters through `nsWindowMap` so only
    /// content windows feed `recentlyKeyWindowIDs` — Settings, Help, and
    /// panels becoming key must not perturb the order (#0439).
    private func handleWindowDidBecomeKey(_ nsWindow: NSWindow) {
        guard let windowID = nsWindowMap[ObjectIdentifier(nsWindow)] else { return }
        contentWindowBecameKey(windowID)
    }

    /// A content window became key. The event-origin key-window hook: its
    /// only caller is `handleWindowDidBecomeKey(_:)`, an AppKit
    /// notification, never a view update. Records the key order (#0439).
    /// The chrome does not depend on key state (`themeChrome(for:)`).
    /// Also the writer of `keyContentWindowID` when a window becomes key, and
    /// the user coming back to that window (`noteUserLooked(at:)`).
    func contentWindowBecameKey(_ id: WindowID) {
        noteContentWindowBecameKey(id)
        guard let window = windows.first(where: { $0.id == id }) else { return }
        if id != keyContentWindowID { keyContentWindowID = id }
        noteUserLooked(at: window)
    }

    /// Whether `window` is the one the user is using. While Batty is active
    /// that is the key window, or the Window a key sheet or popover hangs
    /// from, so Settings, Help or the Project Editor in front means no Window
    /// is. With no key window, or with another app active, it is the last
    /// used Window (`defaultTargetWindow()`).
    func isWindowInUse(_ window: WindowRuntime, battyActive: Bool) -> Bool {
        if battyActive, let top = Self.topLevelWindow(from: keyWindowProvider()) {
            return nsWindowMap[ObjectIdentifier(top)] == window.id
        }
        return defaultTargetWindow() === window
    }

    /// The rule for "the user is looking at `window`" (#1157,
    /// `docs/notifications.md` section 4): it is in use and can be seen. A
    /// bell from its front Tab then counts as seen. `battyActive` is passed
    /// in so one bell reads it once.
    func userIsLooking(at window: WindowRuntime, battyActive: Bool) -> Bool {
        window.isWindowVisible && isWindowInUse(window, battyActive: battyActive)
    }

    /// Marks the front Tab's bells read when the user has come back to
    /// `window`: it became key, became visible, or Batty became active. The
    /// rows stay, and so does a due Reminder's unread mark. Event origin
    /// only: every caller is an AppKit notification or delegate callback.
    ///
    /// Stricter than `userIsLooking`: Batty must be active and the key window
    /// must be, or hang from, this one. Uncovering a corner of the last used
    /// Window with another app in front is not coming back.
    func noteUserLooked(at window: WindowRuntime) {
        guard isBattyActiveProvider(), keyWindowProvider() != nil,
              userIsLooking(at: window, battyActive: true) else { return }
        window.markFrontTabBellsSeen()
    }

    /// Single policy resolver for every no-target Window fallback (#0439):
    /// the window a menu command, CLI verb, command-palette action, or
    /// `batty <path>` URL should act on when the request names no explicit
    /// Window/Session/Pane/Tab. Documented order:
    ///
    /// 1. The currently key content window (`keyWindowRuntime()`).
    /// 2. The most recently key registered content window
    ///    (`recentlyKeyWindowIDs`, filtered to windows still registered).
    /// 3. The newest registered content window (`windows`' append order,
    ///    filtered to registered ids) — the "most recently created"
    ///    tie-breaker #0437 introduced, now reached only when no window has
    ///    ever been key.
    /// 4. `windows.first` — the headless/unit-test last resort, where no
    ///    `NSWindow` has registered at all.
    ///
    /// `keyWindowOrFirstRegistered()`, `sessionInfoPayload(sessionID: nil)`,
    /// `focusedSessionIDFallback()`, `focusedPaneIDFallback()`,
    /// `focusedTabIDFallback()`, and `addSession` all call this directly, so
    /// the policy exists in exactly one expression instead of each of those
    /// independently choosing a fallback (the #0439 defect: three different
    /// fallbacks disagreed on which window "no target" meant).
    public func defaultTargetWindow() -> WindowRuntime? {
        if let key = keyWindowRuntime() { return key }
        let registeredIDs = Set(nsWindowMap.values)
        if let recentID = recentlyKeyWindowIDs.last(where: { registeredIDs.contains($0) }),
           let recent = windows.first(where: { $0.id == recentID }) {
            return recent
        }
        if let newest = windows.last(where: { registeredIDs.contains($0.id) }) {
            return newest
        }
        return windows.first
    }

    /// The imperative counterpart of `keyContentWindow`, for actions and
    /// shims rather than view bodies. Delegates to `defaultTargetWindow()`
    /// (#0439); kept as its own named entry point because
    /// `CommandPaletteView` and the `AppStateStore` action shims refer to it
    /// by this name. Despite the name, this no longer means "first
    /// registered" specifically — see `defaultTargetWindow()`'s doc comment
    /// for the full order.
    public func keyWindowOrFirstRegistered() -> WindowRuntime? {
        defaultTargetWindow()
    }

    /// The content window a view or `Commands` body should target. Reads the
    /// observed `keyContentWindowID` first and unconditionally, which is the
    /// body's dependency: key moving between content windows, or one closing,
    /// re-runs it. While a content window is actually key it wins, which
    /// covers a window that was already key when it registered and so never
    /// wrote the id. Falls back to `defaultTargetWindow()` before any content
    /// window has been key. Imperative callers (actions, CLI, XPC, palette
    /// actions) keep `defaultTargetWindow()` / `menuTargetWindow()`.
    public var keyContentWindow: WindowRuntime? {
        let id = keyContentWindowID
        if let key = keyWindowRuntime() { return key }
        if let id, let window = windows.first(where: { $0.id == id }) { return window }
        return defaultTargetWindow()
    }

    /// Whether `window` is the Project Editor, judged after walking up from a
    /// sheet to the window it hangs from, so a dialog over the editor counts
    /// as the editor. Matches on the editor's window identifier, so it never
    /// constructs the editor's controller.
    static func isProjectEditorWindow(_ window: NSWindow?) -> Bool {
        projectEditorWindow(from: window) != nil
    }

    /// The editor window `window` is or hangs from by `sheetParent`, nil when
    /// that window is not the editor. Matches on the window identifier, so it
    /// never constructs the editor's controller.
    static func projectEditorWindow(from window: NSWindow?) -> NSWindow? {
        guard var current = window else { return nil }
        while let parent = current.sheetParent { current = parent }
        return current.identifier?.rawValue == ProjectEditorWindowController.windowIdentifier ? current : nil
    }

    /// True while the Project Editor is the key window.
    public var projectEditorIsKey: Bool {
        Self.isProjectEditorWindow(NSApplication.shared.keyWindow)
    }

    /// The window `window` hangs from: `window` itself, or the top of its
    /// `sheetParent` / `parent` chain.
    static func topLevelWindow(from window: NSWindow?) -> NSWindow? {
        guard var current = window else { return nil }
        while let up = current.sheetParent ?? current.parent { current = up }
        return current
    }

    /// Whether `window` is an auxiliary window: a titled window that is not a
    /// registered content window, such as Settings, Help, the Project Editor
    /// or Sparkle's update window. Judged after walking up from a sheet
    /// (`sheetParent`) or child window (`parent`) to the window it hangs from,
    /// so a sheet or child window over a content window is not auxiliary and a
    /// dialog over Settings is. Borderless windows and non-activating panels
    /// are left out, so their chords keep resolving as before. The style mask, not `canBecomeMain`: a window that has never
    /// been shown reports `canBecomeMain == false` even when titled, which
    /// would make the rule untestable. `isContentWindow` is the registry
    /// lookup, injected so the rule is a pure function.
    static func isAuxiliaryWindow(_ window: NSWindow?, isContentWindow: (NSWindow) -> Bool) -> Bool {
        guard let current = topLevelWindow(from: window) else { return false }
        guard !isContentWindow(current) else { return false }
        return current.styleMask.contains(.titled) && !current.styleMask.contains(.nonactivatingPanel)
    }

    func isContentWindow(_ window: NSWindow) -> Bool { nsWindowMap[ObjectIdentifier(window)] != nil }

    /// Whether `window` is an auxiliary window by this store's registry.
    func isAuxiliaryWindow(_ window: NSWindow?) -> Bool {
        Self.isAuxiliaryWindow(window, isContentWindow: isContentWindow)
    }

    /// The key window as `auxiliaryWindowIsKey` reads it. Tests substitute a
    /// never-shown window; nothing else assigns it.
    @ObservationIgnored var keyWindowProvider: () -> NSWindow? = { NSApplication.shared.keyWindow }

    /// True while an auxiliary window (see `isAuxiliaryWindow`) is key.
    public var auxiliaryWindowIsKey: Bool {
        isAuxiliaryWindow(keyWindowProvider())
    }

    /// The Window that menu actions on Sessions, Panes and Tabs act on:
    /// `defaultTargetWindow()`, except nil while the Project Editor, the Open
    /// Project picker or any other auxiliary window (Settings, Help) is key.
    /// `BattyShortcuts` declines chords there, so without this the menu item
    /// would run against the content window behind it. The picker's Cmd-N
    /// (New Project) and Cmd-E (Edit) are also New Session and Pane > Open
    /// View > System Metrics, and must never act on the content window
    /// behind the sheet. Use it inside action closures only; enablement is
    /// computed from `defaultTargetWindow()`. XPC and CLI paths keep using
    /// `defaultTargetWindow()`.
    ///
    /// Also nil while a sheet or sheet-style dialog (`confirmationDialog`)
    /// is attached to the target Window, so a menu chord the sheet did not
    /// consume never acts behind it. Only the target is checked: a sheet on
    /// one Window does not block a menu action aimed at another. `attachedSheet`
    /// is not observed, so this is for action closures only; enablement stays
    /// on `keyContentWindow`.
    ///
    /// Also nil for a shortcut pressed in a toolbar popover, which must not act
    /// behind it. A choice in an open menu still works.
    public func menuTargetWindow(
        projectEditorIsKey: Bool? = nil,
        projectPickerIsKey: Bool? = nil,
        auxiliaryWindowIsKey: Bool? = nil,
        targetHasAttachedSheet: Bool? = nil,
        isPressedInPopover: Bool? = nil
    ) -> WindowRuntime? {
        if isPressedInPopover ?? isShortcutInPopover() { return nil }
        let editorKey = projectEditorIsKey ?? self.projectEditorIsKey
        let pickerKey = projectPickerIsKey ?? self.projectPickerIsKey
        let auxiliaryKey = auxiliaryWindowIsKey ?? self.auxiliaryWindowIsKey
        if editorKey || pickerKey || auxiliaryKey { return nil }
        guard let candidate = defaultTargetWindow() else { return nil }
        return targetHasAttachedSheet ?? windowHasAttachedSheet(candidate.id) ? nil : candidate
    }

    /// Whether a menu item runs for a shortcut that was pressed in a toolbar
    /// popover. For items that don't ask `menuTargetWindow`.
    func isShortcutInPopover(_ event: NSEvent? = NSApp?.currentEvent) -> Bool {
        typeAhead.isKeyPressInPopover(event)
    }

    public enum NewItemRoute: Equatable {
        case newProject
        case newSession(WindowID)
        case none
    }

    /// Whether File > New Session is enabled: a content window to add a
    /// Session to, or the Project Editor, where the chord starts a New
    /// Project even with no content window left.
    public var newItemCommandEnabled: Bool {
        Self.newItemCommandEnabled(hasContentWindow: keyContentWindow != nil, projectEditorIsOpen: projectEditorIsOpen)
    }

    static func newItemCommandEnabled(hasContentWindow: Bool, projectEditorIsOpen: Bool) -> Bool {
        hasContentWindow || projectEditorIsOpen
    }

    func projectEditorDidOpen() {
        if !projectEditorIsOpen { projectEditorIsOpen = true }
    }

    /// Where File > New Session's chord goes. The Project Editor is checked
    /// first because it also counts as an auxiliary window, and there the
    /// chord means New Project.
    public func newItemRoute(
        projectEditorIsKey: Bool? = nil,
        projectPickerIsKey: Bool? = nil,
        auxiliaryWindowIsKey: Bool? = nil,
        targetHasAttachedSheet: Bool? = nil
    ) -> NewItemRoute {
        if projectEditorIsKey ?? self.projectEditorIsKey { return .newProject }
        guard let window = menuTargetWindow(
            projectEditorIsKey: false,
            projectPickerIsKey: projectPickerIsKey,
            auxiliaryWindowIsKey: auxiliaryWindowIsKey,
            targetHasAttachedSheet: targetHasAttachedSheet
        ) else { return .none }
        return .newSession(window.id)
    }

    /// Whether `window` is the Open Project picker's sheet, which tags its
    /// own window with `ProjectPickerView.windowIdentifier`.
    static func isProjectPickerWindow(_ window: NSWindow?) -> Bool {
        window?.identifier?.rawValue == ProjectPickerView.windowIdentifier
    }

    /// True while the Open Project picker is the key window. Its Cmd-N means
    /// New Project, so the File menu's New Session (also Cmd-N) must not
    /// act behind it if the menu ever sees the chord first.
    public var projectPickerIsKey: Bool {
        Self.isProjectPickerWindow(NSApplication.shared.keyWindow)
    }

    /// Whether the lazily built `ProjectStore` exists. Lets tests show a
    /// code path never constructed it.
    var projectStoreIsConstructed: Bool { projectStoreStorage != nil }

    /// The Terminal Session tab safe to target for tab-scoped Terminal
    /// actions dispatched app-wide (paste, "exit\n" injection): the menu
    /// target Window's focused pane's active tab, resolved through
    /// `SessionRuntime.focusedTerminalPane` so a non-terminal focused
    /// pane's structural placeholder tab (`PaneRuntime.kind`'s doc comment)
    /// never becomes a target. `nil` for that case as well as for the
    /// ordinary "no window" / "no selected session" ones, and whenever
    /// `menuTargetWindow()` is nil.
    ///
    /// `PasteDispatcher.handlePasteRequest` and `ExitDispatcher.sendExit(store:)`
    /// (the menu and chord paths) resolve their target through this property.
    /// The paste confirmation sheet and the Command Palette run while their
    /// own sheet is attached, so they name their Window and resolve through
    /// `focusedTerminalTab(in:)` instead. Before #0332 each dispatcher
    /// hand-copied this expression and one copy drifted to plain
    /// `focusedPane`; `focusedTerminalTab(in:)` is the one place it lives.
    public var focusedTerminalTab: TabRuntime? {
        focusedTerminalTab(projectEditorIsKey: nil)
    }

    /// Nil while the Project Editor, the Open Project picker or an auxiliary
    /// window is key, or a sheet is attached to the target Window (see
    /// `menuTargetWindow`), so Paste and Exit Shell leave the Terminal alone then.
    func focusedTerminalTab(
        projectEditorIsKey: Bool?,
        auxiliaryWindowIsKey: Bool? = nil,
        targetHasAttachedSheet: Bool? = nil
    ) -> TabRuntime? {
        Self.focusedTerminalTab(in: menuTargetWindow(
            projectEditorIsKey: projectEditorIsKey,
            auxiliaryWindowIsKey: auxiliaryWindowIsKey,
            targetHasAttachedSheet: targetHasAttachedSheet
        ))
    }

    /// `window`'s focused Terminal Pane's active Tab, with no key-window or
    /// sheet gate: for callers that already hold their target Window.
    public static func focusedTerminalTab(in window: WindowRuntime?) -> TabRuntime? {
        window?.selectedSession?.focusedTerminalPane?.activeTab
    }

    // MARK: - Init

    public init(
        sessions: [SessionRuntime] = [],
        bellFeed: BellFeedStore = BellFeedStore(),
        firedReminders: FiredReminderStore = FiredReminderStore(),
        nameCache: SessionNameCache = SessionNameCache(),
        localFolders: LocalFolders = LocalFolders(),
        notifier: BellNotifying? = nil,
        preferences: UserDefaults = .standard,
        projectsFileURL: URL? = nil,
        backgroundGate: AppWideBackgroundGate = .live,
        featureFlags: FeatureFlags = .resolved(),
        layoutSnapshot: HostLayoutSnapshot? = nil,
        reminderClock: SchedulingClock? = nil,
        reminderCalendar: @escaping () -> Calendar = { .current },
        restoredBridgeFactory: HostBridgeFactory? = nil,
        remoteRestoreSpec: @escaping @MainActor (RemoteServerRef, RemoteTerminalRequest) -> RemoteTabSpec = { RemoteTabSpec(server: $0, request: $1) },
        remoteViewData: any RemoteDataSubscribing = GatewayRemoteData.shared,
        willReadProjects: @MainActor (AppStateStore) -> Void = { _ in }
    ) {
        UITestDriver.resetBackgroundPreferencesForFixture(defaults: preferences)
        self.featureFlags = featureFlags
        self.remoteViewData = remoteViewData
        let remoteControl = RemoteControlRegistry()
        self.remoteControl = remoteControl
        self.backgroundGate = backgroundGate
        self.appWideTerminalOpacity = backgroundGate.storedSettings().terminalOpacity
        self.projectsFileURL = projectsFileURL ?? UITestDriver.projectsFileOverride()
        let projectBackgrounds = ProjectBackgroundLibrary(
            directory: ProjectBackgroundLibrary.directory(forProjectsFile: self.projectsFileURL),
            adoptableFrom: [
                TerminalBackgroundImageImporter.defaultDirectory(),
                TerminalBackgroundImageImporter.appWideDirectory(),
            ],
            downloadedDirectory: DownloadedImageCache.directory(inLibrary: BackgroundImageLibrary.directory(forProjectsFile: self.projectsFileURL))
        )
        self.projectBackgrounds = projectBackgrounds
        self.bellFeed = bellFeed
        self.firedReminders = firedReminders
        self.nameCache = nameCache
        self.localFolders = localFolders
        self.notifier = notifier
        self.preferences = preferences
        self.tomorrowReminderTime = SettingsPreference.resolvedReminderTomorrowTime(defaults: preferences)
        self.reminderScheduler = ReminderScheduler(
            clock: reminderClock ?? UITestDriver.reminderClock() ?? SystemClock(),
            calendar: reminderCalendar
        )
        self.footprintMonitor = FootprintMonitor(defaults: preferences)
        self.appearanceIsDark = NSApp?.effectiveAppearance.isDark ?? true
        ThemePreference.migrateAndSeedIfNeeded(into: preferences)
        self.globalDarkThemeName = ThemePreference.storedThemeName(isDark: true, defaults: preferences)
        self.globalLightThemeName = ThemePreference.storedThemeName(isDark: false, defaults: preferences)
        // #0696: with the PTY host gate on, the layout snapshot replaces the
        // seeded window, before any view or surface exists.
        let restore = HostRestoreCoordinator()
        self.hostRestore = restore
        let remoteTerminalsOpen = SettingsPreference.remoteTerminalsEnabled(flags: featureFlags, defaults: preferences)
        // The static half of the remote views gate: the paired servers load
        // after launch, and restored views wait for them before reading.
        let remoteViewsOpen = featureFlags.remoteViews && remoteTerminalsOpen
        if let layoutSnapshot {
            let panes = layoutSnapshot.restorable.flatMap { $0.sessions.flatMap(\.layout.panes) }
            let holdsTabs = !remoteTerminalsOpen && panes.contains { $0.tabs.contains { $0.remote?.record != nil } }
            let holdsViews = !remoteViewsOpen && panes.contains { $0.remoteView?.record != nil }
            if holdsTabs || holdsViews {
                self.heldRemoteLayout = HostLayoutSnapshot.HeldRemote(windows: layoutSnapshot.restorable, tabs: holdsTabs, views: holdsViews, projectBases: layoutSnapshot.projectBases ?? [:], sessionsLackingTabs: layoutSnapshot.sessionsLackingTabs ?? [], projectRuns: layoutSnapshot.shownRuns, pendingImages: layoutSnapshot.knownPendingImages)
                if !featureFlags.projectRuns { heldRemoteLayout?.dropRunMembers() }
                logger.notice("holding the saved remote records: tabs=\(holdsTabs, privacy: .public) views=\(holdsViews, privacy: .public)")
            }
        }
        let checkBackground = HostLayoutImageCheck(library: projectBackgrounds, processFolder: TerminalBackgroundImageImporter.defaultDirectory())
        let restoredWindows: [WindowRuntime] = layoutSnapshot.map { snapshot in
            let factory = restoredBridgeFactory ?? .restoring(.shared)
            // With the remote gate closed nothing remote is built or called.
            let remote = HostLayoutRestorer.RemoteRestore(terminalsOpen: remoteTerminalsOpen, viewsOpen: remoteViewsOpen, makeView: { restored, tabLookup in
                RemoteViewRestoringPaneContent(restored: restored, tabLookup: tabLookup)
            }) { stored, record, theme in
                // The current name comes from the paired servers once they load.
                let server = RemoteServerRef(pin: record.pin, savedName: stored.remote?.serverName)
                let runMember = featureFlags.projectRuns ? stored.remote?.runMember : nil
                var spec = remoteRestoreSpec(server, runMember == nil ? .restore(terminalID: record.terminalID, savedRole: record.role) : .runMember(terminalID: record.terminalID))
                if runMember != nil { spec.restoredRole = record.role }
                if spec.controls == nil { spec.controls = remoteControl }
                spec.savedModes = stored.remote?.modes
                spec.alertsReportedTo = stored.remote?.alertsReportedTo
                spec.isAgreed = stored.remote?.agreed == true
                spec.isAgreedToControl = stored.remote?.agreedToControl == true
                spec.holdsAfterExit = stored.remote?.holdsAfterExit == true
                spec.openedFor = stored.remote?.openedFor
                let tab = TabRuntime(id: stored.id, titleOverride: stored.titleOverride, sessionThemeOverride: theme, remote: spec)
                tab.runSlot = runMember?.slot
                tab.isAddedToRun = runMember?.added == true
                return tab
            }
            return HostLayoutRestorer.makeWindows(snapshot, bellFeed: bellFeed, firedReminders: firedReminders, nameCache: nameCache, localFolders: localFolders, checkBackground: checkBackground.callAsFunction, flags: featureFlags, remote: remote) {
                restore.makeTab($0, sessionTheme: $1, factory: factory)
            }
        } ?? []
        let initialWindows = restoredWindows.isEmpty ? [WindowRuntime(
            sessions: sessions,
            bellFeed: bellFeed,
            firedReminders: firedReminders,
            nameCache: nameCache,
            localFolders: localFolders
        )] : restoredWindows
        var frames: [WindowID: CGRect] = [:]
        if let layoutSnapshot, !restoredWindows.isEmpty {
            logger.info("restored \(restoredWindows.count, privacy: .public) window(s) from the terminal layout snapshot")
            for window in layoutSnapshot.restorable {
                if let frame = window.frame { frames[WindowID(window.id)] = frame.cgRect }
            }
        }
        self.pendingRestoredFrames = frames
        for window in initialWindows {
            // Wire the initial windows the same way openWindowRuntime(for:)
            // wires newly created windows: onAllSessionsClosed →
            // closeWindowCallback. RootWindowView sets closeWindowCallback
            // once the NSWindow is live.
            window.onAllSessionsClosed = { [weak window] in
                guard let window else { return }
                logger.info("onAllSessionsClosed windowID=\(window.id.value, privacy: .public): no sessions remaining; requesting window close")
                window.closeWindowCallback?()
            }
        }
        self.windows = initialWindows
        self.fallbackWindowID = initialWindows[0].id
        for window in initialWindows {
            installWindowHooks(on: window)
        }
        bellFeed.onEntriesRemoved = { [weak self] ids in
            self?.cancelSummarizations(forEntryIDs: ids)
            self?.postedBannerIDs.subtract(ids)
        }
        bellFeed.onEntriesSettled = { [weak self] ids in
            self?.withdrawBanners(forEntryIDs: ids)
        }
        bellFeed.onUnreadEvicted = { [weak self] entries in
            guard let self else { return }
            for entry in entries {
                for window in self.windows { window.decrementUnseen(for: entry) }
            }
        }
        reminderScheduler.onFire = { [weak self] firing in
            self?.fireReminder(firing)
        }
        if let unread = layoutSnapshot?.unread {
            let rest = restoreUnread(unread)
            heldRemoteLayout?.unread = rest.isEmpty ? nil : rest
            // Their banners are from before the quit.
            postedBannerIDs.formUnion(bellFeed.entries.map(\.id))
        }
        if !restoredWindows.isEmpty {
            restoreReminders(in: restoredWindows)
        }
        footprintMonitor.onWarn = { [weak self] footprintBytes, step in
            self?.recordFootprintWarning(footprintBytes: footprintBytes, step: step)
        }
        // #0439: app-wide (object: nil) rather than per-window, so a single
        // observer covers every content window regardless of how many exist
        // or when they're created. `handleWindowDidBecomeKey` filters
        // non-content windows (Settings, Help, panels) via `nsWindowMap`.
        // `queue: .main` guarantees the closure runs on the main thread, but
        // NotificationCenter's `using` closure type isn't itself
        // actor-annotated, so `MainActor.assumeIsolated` bridges into this
        // main-actor-isolated instance method the same way
        // `AppearanceObserver`'s KVO callback and `AppXPCCoordinator
        // .scheduleBackoffRetry`'s `DispatchWorkItem` do for their own
        // main-thread-guaranteed, non-isolated callbacks.
        keyWindowObservation = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let window = notification.object as? NSWindow else { return }
            MainActor.assumeIsolated {
                self?.handleWindowDidBecomeKey(window)
            }
        }
        tailnet.hasTrackedServers = { [weak self] in !(self?.servers.entries.isEmpty ?? true) }
        servers.onRemove = { [weak self] entry in
            self?.tailnet.entryRemoved(port: entry.port)
            self?.serverRemoved(entry)
        }
        wireLostCreates()
        wireWaitingTabs()
        expectMissedAlertsFromServers()
        // At once, not when a Pane first shows: a program can ask from a Tab the user hasn't looked at yet.
        for tab in remoteTabs() {
            wireProgramRequests(tab)
        }
        localFolders.foldersInUse = { [weak self] in self?.remoteHomeFolders() ?? [] }
        localFolders.presenceChanged = { [weak self] path in self?.folderPresenceChanged(path) }
        // Reads the Projects, so this is a test's last chance for a sync of its own.
        willReadProjects(self)
        unlinkDeletedProjects(in: restoredWindows)
        if let layoutSnapshot { restorePendingImages(in: restoredWindows, from: layoutSnapshot, checkBackground: checkBackground.callAsFunction) }
        restoreRemoteHomes(in: restoredWindows)
        if let layoutSnapshot { restoreArrangements(in: restoredWindows, from: layoutSnapshot) }
        if restoredWindows.contains(where: { $0.sessions.contains { $0.tree.allPanes.contains { $0.tabs.contains(where: \.isRemote) || $0.content is RemoteViewRestoringPaneContent } } }) {
            startFollowingRemoteServers()
        }
        if !restoredWindows.isEmpty {
            requestMissingFolderTitles()
        }
    }

    /// A restored Session keeps its Project link only while that Project
    /// exists. Reads `projects.json` only when some restored Session has a
    /// link, so a launch without one leaves the Project store unbuilt. When
    /// the list may leave Projects out (the file unreadable, undecodable,
    /// partly dropped or newer), no link is dropped: the next layout write
    /// would save the loss, and a stale link is harmless. A Session that keeps
    /// its link also has its Tabs' startup commands checked against the Project.
    /// A Session on what runs on a server is that Project's also without it:
    /// the Project can still arrive from another Mac.
    /// The symbol is the Project's present one, since a Session has none of its
    /// own: the Project may have changed after the layout was written.
    func unlinkDeletedProjects(in restored: [WindowRuntime]) {
        let linked = restored.flatMap(\.sessions).filter { $0.projectID != nil }
        guard !linked.isEmpty else { return }
        let projectStore = self.projectStore
        guard !projectStore.listMayOmitProjects else {
            logger.notice("projects file not fully loaded; keeping the project links of \(linked.count, privacy: .public) restored session(s)")
            return
        }
        var waiting: [(session: SessionRuntime, tabs: Set<UUID>)] = []
        for session in linked {
            guard let id = session.projectID else { continue }
            if let project = projectStore.project(id: id) {
                session.linkProject(id: id, symbol: project.symbol, symbolName: project.customSymbolName)
                // By the paths alone: the first Window doesn't wait for a disk.
                let tabs = settleRestoredStartupCommands(of: session, from: project, links: FolderLinks(), isLast: false)
                if !tabs.isEmpty { waiting.append((session, tabs)) }
                continue
            }
            guard !session.showsWhatRuns else {
                logger.notice("restored session \(session.id, privacy: .public) shows a running project that isn't in the list here; keeping it")
                continue
            }
            logger.notice("restored session \(session.id, privacy: .public) names a deleted project; restoring it as a plain session")
            session.unlinkProject()
        }
        if !waiting.isEmpty { settleStartupCommandsWhenFoldersAnswer(waiting) }
    }

    deinit {
        if let keyWindowObservation {
            NotificationCenter.default.removeObserver(keyWindowObservation)
        }
    }

    // MARK: - Per-window forwarding shims
    //
    // Read-property shims resolve to windows[0]. They are only used from
    // unit-test and UITestDriver contexts where a single window is present;
    // view code uses the per-window `WindowRuntime` from the environment
    // directly. Redefining them to call `keyWindowRuntime()` would break
    // the observation contract — `keyWindowRuntime()` reads
    // `NSApplication.shared.keyWindow`, which is not @Observable, so views
    // reading these computed properties would not re-invalidate when the key
    // window changes (#0248 view-read-path caution).
    //
    // Action shims (below) resolve to the key window so that operations
    // dispatched from NSEvent monitors and other app-global paths target the
    // window the user is interacting with, not always windows[0].

    public var sessions: [SessionRuntime] {
        // windows[0]: read-only shim used only in unit tests and UITestDriver.
        windows[0].sessions
    }

    public internal(set) var selectedSessionID: UUID? {
        // windows[0]: shim used only in unit tests and UITestDriver. The
        // setter is test-only; it writes directly, so `nil` is allowed.
        get { windows[0].selectedSessionID }
        set { windows[0].selectedSessionID = newValue }
    }

    public var selectedSession: SessionRuntime? {
        // windows[0]: read-only shim used only in unit tests and UITestDriver.
        windows[0].selectedSession
    }

    public var pendingCloseRequest: PendingCloseRequest? {
        // windows[0]: read-only shim used only in unit tests and UITestDriver.
        get { windows[0].pendingCloseRequest }
        set { windows[0].pendingCloseRequest = newValue }
    }

    /// Returns `nil` (#0316) only in the deliberate post-last-window-close
    /// state — `windows` empty and no registered content window —
    /// `terminateIfLastContentWindowGone()`'s doc comment describes: the
    /// process is already committed to quitting, so there is no window left
    /// to receive a new session, and creating one would fight the pending
    /// termination rather than serve a request the user can even see acted
    /// on. Both current callers (`BattyURLHandler`, a `batty://` URL delivered
    /// in exactly that race, and `UITestDriver`) already discard the return
    /// value or handle a missing match, so dropping the request with a log
    /// line — rather than reviving a phantom window to hold it — does not
    /// change observable behavior outside that one-runloop-turn race.
    @discardableResult
    public func addSession(title: String? = nil, workingDirectory: String? = nil) -> SessionRuntime? {
        // defaultTargetWindow() (#0439): key window first (the normal in-app
        // path), then the most recently key registered window, then the
        // newest registered one (the URL-handler path when the key window
        // hasn't been registered yet, e.g. batty <path> delivered before
        // WindowIDRegistrar fires — #0251), then windows.first in unit-test
        // contexts where no NSWindow is registered at all.
        guard let target = defaultTargetWindow() else {
            logger.error("addSession: no window available (windows empty); dropping request workingDirectory=\(workingDirectory ?? "<nil>", privacy: .public)")
            return nil
        }
        logger.debug("addSession: targeting windowID=\(target.id.value, privacy: .public) totalWindows=\(self.windows.count, privacy: .public) registeredContentWindows=\(self.nsWindowMap.count, privacy: .public) workingDirectory=\(workingDirectory ?? "<nil>", privacy: .public)")
        let result = target.addSession(title: title, workingDirectory: workingDirectory)

        // #0145: notify the active XPC watchers of a session creation.
        let event = WatchEventPayload(type: "session_created", sessionID: result.id)
        AppEventWatcher.shared.send(eventType: event.type, payload: event)

        return result
    }

    public enum ProjectOpenMode: Sendable {
        /// Select the Project's existing Session (in any Window) if one is
        /// open, otherwise open a new one.
        case focusExistingOrOpen
        /// Always open another Session, even if one is already open.
        case openNew
    }

    public struct ProjectOpenResult {
        public let session: SessionRuntime
        /// `false` when an existing Session was selected instead.
        public let wasCreated: Bool
        /// The Session shows what was already running on the server; nothing was
        /// started. Not set when it was open already.
        public var attached = false
        /// What the user should know about it.
        var note: ProjectRunProblem?
    }

    /// Ids of Projects that currently have an open Session in any Window.
    public var openProjectIDs: Set<UUID> {
        // `windows` is ignored; this read is what re-runs readers on a close.
        _ = closedWindowCount
        return Set(windows.flatMap(\.sessions).compactMap(\.projectID))
    }

    /// Applies a Project Editor save to every open Session of that Project,
    /// in every Window. Only fields the save changed (all of them when
    /// `previous` is nil) are applied, so a Sidebar override of a field the
    /// save left alone survives: name, color (nearest palette entry for a
    /// custom hex), Theme and background. The symbol is always written, and so
    /// is what `named` has: a request asked for it, so it must show.
    /// Pane and Tab backgrounds apply to every Pane and Tab still showing the
    /// value the Project gave it; one the user changed in the Session keeps
    /// it. When the save adds, removes or changes the kind of a Pane, or adds
    /// or removes a Tab, those wait for the next open, with the layout, Tab
    /// directories and mute. Startup commands are never typed here; each Tab's
    /// record of its saved command is brought up to date. A Session stays on
    /// the host it was opened on.
    /// What the Session was given here is also taken into its base
    /// (`SessionProjectBase`), so a later Update takes it for no edit.
    ///
    /// `source` names the Session the save was captured from, whose Tabs are
    /// matched exactly instead of by the place they opened at.
    ///
    /// `merged` names one whose layout was merged into the saved one instead.
    /// Only what it is compared with changes.
    func applyProjectSave(previous: Project?, saved: Project, named: Set<ProjectRebaseGroup> = [], source: ProjectSessionSource? = nil, merged: ProjectSessionSource? = nil) {
        applyProjectSave(previous: previous, saved: saved, named: named, source: source, merged: merged, isDark: NSApp?.effectiveAppearance.isDark ?? true)
    }

    func applyProjectSave(previous: Project?, saved: Project, named: Set<ProjectRebaseGroup> = [], source: ProjectSessionSource? = nil, merged: ProjectSessionSource? = nil, isDark: Bool, userInitiated: Bool = true) {
        let nameChanged = previous?.name != saved.name || named.contains(.name)
        let colorChanged = previous?.color != saved.color || previous?.customColorHex != saved.customColorHex || named.contains(.color)
        let backgroundChanged = previous?.background != saved.background
        let themeChanged = previous?.theme != saved.theme || named.contains(.theme)
        var applied: Set<ProjectRebaseGroup> = []
        if nameChanged { applied.insert(.name) }
        if colorChanged { applied.insert(.color) }
        if backgroundChanged { applied.insert(.background) }
        if themeChanged { applied.insert(.theme) }
        let resolution = saved.tabImages.isEmpty ? (project: saved, cachedDigests: Set<String>()) : resolveTabImages(of: saved)
        var waiting = false
        for window in windows {
            for session in window.sessions where session.projectID == saved.id {
                if session.projectSymbol != saved.symbol { session.projectSymbol = saved.symbol }
                if session.projectSymbolName != saved.customSymbolName { session.projectSymbolName = saved.customSymbolName }
                // Before `followProjectBase` moves the base.
                if nameChanged, userInitiated || previous.map({ showsName(of: $0, in: session) }) ?? true {
                    if session.title != saved.name { session.title = saved.name }
                    if !session.titleOverride { session.titleOverride = true }
                }
                if colorChanged { window.setSessionColor(id: session.id, to: saved.color.rawValue) }
                if backgroundChanged { _ = seedProjectBackground(saved, on: session) }
                var placesAreFresh = false
                if let source, source.sessionID == session.id {
                    placesAreFresh = refreshProjectPlaces(of: session, source: source, saved: saved)
                    if !source.tookStoredLayout {
                        session.wasSavedWithoutHeldTabs = true
                        session.lacksUnsavedTabs = false
                    }
                } else if let previous {
                    updateStartupCommands(of: session, previous: previous.layout, saved: saved.layout)
                }
                if let previous {
                    waiting = applyProjectSlotBackgrounds(previous: previous, saved: resolution.project, to: session, placesAreFresh: placesAreFresh) || waiting
                }
                if themeChanged {
                    if session.themeOverride != saved.theme { session.themeOverride = saved.theme }
                    applyActiveSessionTheme(for: session, isDark: isDark)
                }
                // Another Mac can change only the image.
                noteWaitedImage(of: saved, in: session)
                let own = [source, merged].compactMap { $0 }.first { $0.sessionID == session.id }
                // Also when the user took the saved layout: that was the answer.
                if own != nil { session.baseIsRearranged = false }
                let captured = own?.captured
                session.followProjectBase(captured: captured, applied: applied, saved: saved)
                session.clearImageProblemIfNoneIsMissing()
            }
        }
        // A folder that is known already brings no changed answer.
        if previous?.rootPath != saved.rootPath { updateRemoteHomes() }
        askForRemoteHomeFolders(onlyUnknown: true)
        if waiting { requestTabImages(for: resolution.project, touching: resolution.cachedDigests, userInitiated: userInitiated) }
        if userInitiated, let previous, previous.name != saved.name {
            retagRemoteProjectTerminals(projectID: saved.id, from: previous.name, to: saved.name)
        }
    }

    /// Whether every open Session of `project` shows its symbol and the parts
    /// in `named`.
    func openSessionsShow(_ project: Project, named: Set<ProjectRebaseGroup>) -> Bool {
        windows.flatMap(\.sessions).filter { $0.projectID == project.id }.allSatisfy { session in
            session.projectSymbol == project.symbol && session.projectSymbolName == project.customSymbolName
                && (!named.contains(.name) || session.title == project.name)
                && (!named.contains(.color) || session.colorIndex == project.color.rawValue)
                && (!named.contains(.theme) || session.themeOverride == project.theme)
        }
    }

    /// Whether `session` is titled with `project`'s name, or with an older one
    /// it was given when a rename didn't reach it. Any other title is the
    /// user's own.
    private func showsName(of project: Project, in session: SessionRuntime) -> Bool {
        session.title == project.name || session.title == session.projectBase(for: project.id)?.name
    }

    /// Gives an open `session` the Project's background with the same
    /// checks `openProject` makes, marking a missing image or one still
    /// waiting on sync.
    @discardableResult
    func seedProjectBackground(_ project: Project, on session: SessionRuntime) -> BackgroundImageState? {
        let checked = project.background.map(projectBackgrounds.checked)
        // A write of the same settings doesn't end a wait.
        session.pendingProjectImage = false
        session.setBackgroundOverride(checked?.settings)
        if let problem = checked?.problem { session.projectBackgroundImageProblem = problem }
        if project.background != nil, checked?.problem != nil || project.pendingSharedImage != nil {
            session.pendingProjectImage = true
        }
        noteWaitedImage(of: project, in: session)
        return checked?.problem
    }

    /// Opens a saved Project as a Session. Startup commands are not run here.
    ///
    /// `fromCli` marks the `session_created` / `session_focused` watch events
    /// as driven by a `batty` call.
    ///
    /// `folders` holds the answer for each folder of `projectFolders(for:)`;
    /// nothing here looks at a disk, and a folder without an answer counts as
    /// one that didn't. It isn't read when a Session of the Project is focused.
    ///
    /// `contentFactory` is a test seam forwarded to every non-terminal
    /// Pane; production callers leave it nil.
    ///
    /// The tree is built with `isSessionSelected: target.isWindowVisible` and
    /// the Session is selected in the same synchronous call, so its
    /// non-terminal Panes start active only while the target window can be
    /// seen; in an occluded window they start suspended and
    /// `WindowRuntime.setWindowVisible(true)` resumes them.
    @discardableResult
    func openProject(
        id projectID: UUID,
        folders: [String: FolderPresence],
        mode: ProjectOpenMode = .focusExistingOrOpen,
        onServer requested: ProjectRemote? = nil,
        contentFactory: (@MainActor (PaneContentKind) -> (any PaneContentLifecycle)?)? = nil,
        fromCli: Bool = false,
        program: ProgramOpenOrigin? = nil
    ) throws -> ProjectOpenResult {
        let projectStore = self.projectStore
        guard let project = projectStore.project(id: projectID) else {
            logger.notice("openProject: unknown project id=\(projectID, privacy: .public)")
            throw ProjectOpenError.unknownProject(projectID)
        }
        let onServer = Self.remoteOverride(requested, for: project)
        let matches = { (session: SessionRuntime) in
            Self.isFocusable(session, projectID: projectID, onServerPin: requested?.serverKeyHash)
        }
        let effective = onServer.map(project.opening(on:)) ?? project
        if mode == .focusExistingOrOpen,
           let existing = focusProjectSession(of: project, fromCli: fromCli, program: program, where: { matches($0) && !showsNothingThatRuns($0, of: effective) })
            ?? focusProjectSession(of: project, fromCli: fromCli, program: program, where: matches) {
            return ProjectOpenResult(session: existing, wasCreated: false)
        }
        guard mayShowForProgram(effective.layout, program) else { throw ProjectOpenError.cancelled }
        guard let target = projectWindow(for: program) else {
            logger.error("openProject: no window available")
            throw ProjectOpenError.noWindow
        }
        let resolved = effective.tabImages.isEmpty ? (project: effective, cachedDigests: Set<String>()) : resolveTabImages(of: effective)
        // `resolveTabImages` returns the stored Project, which drops the
        // one-off server, so it is put back on here.
        let opened = onServer.map(resolved.project.opening(on:)) ?? resolved.project
        let projectBackgrounds = self.projectBackgrounds
        var tabProblem: BackgroundImageState?
        let presence = { (path: String) in folders[path] ?? .noAnswer }
        let openTarget = try projectOpenTarget(for: opened, presence: presence)
        let tree = try ProjectTreeBuilder.build(
            project: opened,
            contentFactory: contentFactory,
            isSessionSelected: program == nil && target.isWindowVisible,
            flags: featureFlags,
            presence: presence,
            checkBackground: { value in
                let checked = projectBackgrounds.checked(value)
                if tabProblem == nil { tabProblem = checked.problem }
                return checked.settings
            },
            target: openTarget,
            remoteTab: { [remoteTabSpecFactory, remoteControl] server, request in
                var spec = remoteTabSpecFactory(server, request)
                if spec.controls == nil { spec.controls = remoteControl }
                return spec
            },
            remoteViews: projectRemoteViews(for: openTarget)
        )
        let session = makeProjectSession(
            of: project, opened: opened, cachedDigests: resolved.cachedDigests, tree: tree, tabProblem: tabProblem,
            openTarget: openTarget, onServer: onServer, in: target, fromCli: fromCli, program: program)
        return ProjectOpenResult(session: session, wasCreated: true)
    }

    /// Brings the first Session that matches to the front, as an open of
    /// `project`. Nil when there is none. For a `program` the one in its own
    /// Window counts first, and it comes to the front only as
    /// `selectForProgram` allows.
    func focusProjectSession(of project: Project, fromCli: Bool, program: ProgramOpenOrigin? = nil, where matches: (SessionRuntime) -> Bool) -> SessionRuntime? {
        let own = program.flatMap(projectWindow).flatMap { $0.sessions.contains(where: matches) ? $0 : nil }
        guard let window = own ?? windows.first(where: { $0.sessions.contains(where: matches) }),
              let existing = window.sessions.first(where: matches) else { return nil }
        if let program {
            selectForProgram(existing, in: window, program)
            return existing
        }
        window.setSelectedSession(id: existing.id)
        window.visitFocusedTab()
        activateWindow(window)
        let event = WatchEventPayload(type: "session_focused", sessionID: existing.id, fromCli: fromCli)
        AppEventWatcher.shared.send(eventType: event.type, payload: event)
        guard projectStore.project(id: project.id) != nil else { return existing }
        recordProjectOpen(projectStore, id: project.id, of: existing)
        reconcileSharedImage(of: project)
        if !project.tabImages.isEmpty { requestTabImages(for: resolveTabImages(of: project).project) }
        return existing
    }

    /// Makes `tree`, just built for `opened`, a Session of `project` in
    /// `target` and selects it, for a `program` only as `selectForProgram`
    /// allows. `project` is as stored. `opened` is what the
    /// tree was built from: with the one-off server `onServer`, if any, and
    /// the image files that are here (`resolveTabImages`).
    func makeProjectSession(
        of project: Project,
        opened: Project,
        cachedDigests: Set<String>,
        tree: SplitTree,
        tabProblem: BackgroundImageState?,
        openTarget: ProjectOpenTarget,
        onServer: ProjectRemote?,
        in target: WindowRuntime,
        fromCli: Bool,
        program: ProgramOpenOrigin? = nil
    ) -> SessionRuntime {
        let background = opened.background.map(projectBackgrounds.checked)
        let session = target.addProjectSession(opened, tree: tree, background: background?.settings, selects: program == nil)
        // As stored: a one-off server isn't part of the Project.
        session.setProjectBase(project)
        if case .remote(let server, let root, let localRoot) = openTarget {
            // Only a remote landing records the override, so it always
            // describes where the Tabs are: restore and refresh re-apply it.
            session.remoteOverride = onServer
            session.remoteHome = SessionRemoteHome(server: server, folder: root, localRoot: localRoot)
            for tab in session.tree.allPanes.flatMap(\.tabs) where tab.isRemote {
                wireCreateRefusal(tab)
                wireDemotion(tab)
                wireProgramRequests(tab)
            }
        }
        if opened.opensRemotely, let remote = opened.remote, case .thisMac(let root) = openTarget,
           root == remote.rootPathOnThisMac(home: NSHomeDirectory()) {
            session.landedHere = remote
        }
        if opened.opensRemotely, featureFlags.remoteTerminals { startFollowingRemoteServers() }
        if let problem = background?.problem ?? tabProblem { session.projectBackgroundImageProblem = problem }
        if opened.background != nil, background?.problem != nil || opened.pendingSharedImage != nil {
            session.pendingProjectImage = true
        }
        noteWaitedImage(of: opened, in: session)
        // A CLI create brings Batty forward like `batty new` does (its
        // `open -a` activates the app). A GUI open normally starts from the
        // content window, but from Settings, Help or the Project Editor the
        // target is hidden behind that window, so it comes forward too.
        if let program {
            selectForProgram(session, in: target, program)
        } else if fromCli || auxiliaryWindowIsKey {
            activateWindow(target)
        }
        let event = WatchEventPayload(type: "session_created", sessionID: session.id, fromCli: fromCli)
        AppEventWatcher.shared.send(eventType: event.type, payload: event)
        // One that only runs on a server isn't saved here.
        guard projectStore.project(id: project.id) != nil else { return session }
        recordProjectOpen(projectStore, id: project.id, of: session)
        reconcileSharedImage(of: project)
        if !opened.tabImages.isEmpty { requestTabImages(for: opened, touching: cachedDigests) }
        return session
    }

    /// The host the user chose for one open, or nil when `project` stands for
    /// what runs there and isn't saved here, which makes it an ordinary open.
    static func remoteOverride(_ requested: ProjectRemote?, for project: Project) -> ProjectRemote? {
        guard let requested else { return nil }
        if project.opensRemotely, project.remote?.serverKeyHash == requested.serverKeyHash,
           project.remote?.rootPath == requested.rootPath {
            return nil
        }
        return requested
    }

    /// An open of `projectID` focuses a Session of it, but an Open on Server
    /// focuses only one already on that server. `onServerPin` is the server
    /// as requested, before `remoteOverride` drops a request for the saved
    /// server: that open must not focus a one-off Session on another server.
    static func isFocusable(_ session: SessionRuntime, projectID: UUID, onServerPin: String?) -> Bool {
        guard session.projectID == projectID else { return false }
        guard let onServerPin else { return true }
        return session.remoteHome?.server.pin == onServerPin
    }

    /// The Project as `session` opened it: with its one-off server, if any.
    func effectiveProject(_ project: Project, for session: SessionRuntime) -> Project {
        session.remoteOverride.map(project.opening(on:)) ?? project
    }

    /// The folders to ask about before `project` opens (`ProjectOpenTarget.folders`).
    func projectFolders(for project: Project) -> [String: Duration] {
        ProjectOpenTarget.folders(
            for: project,
            remoteFlag: featureFlags.remoteTerminals,
            gateOpen: remoteTerminalsEnabled,
            pairedServers: remoteServerDirectory.servers,
            serversLoaded: remoteServerDirectory.hasLoaded,
            home: NSHomeDirectory(),
            localServerKeyHashes: remoteServerDirectory.localServerKeyHashes)
    }

    /// Where `project` opens, by what was last known of its folders.
    func keptProjectOpenTarget(for project: Project) throws(ProjectOpenError) -> ProjectOpenTarget {
        try projectOpenTarget(for: project) { localFolders.keptPresence(of: $0) ?? .noAnswer }
    }

    /// Where `project` opens on this Mac now (`ProjectOpenTarget.resolve`).
    func projectOpenTarget(for project: Project, presence: (String) -> FolderPresence) throws(ProjectOpenError) -> ProjectOpenTarget {
        try ProjectOpenTarget.resolve(
            project: project,
            remoteFlag: featureFlags.remoteTerminals,
            gateOpen: remoteTerminalsEnabled,
            pairedServers: remoteServerDirectory.servers,
            serversLoaded: remoteServerDirectory.hasLoaded,
            presence: presence,
            home: NSHomeDirectory(),
            localServerKeyHashes: remoteServerDirectory.localServerKeyHashes)
    }

    /// The key of this Mac's own Belfry when `project`, which opens here, may
    /// already run in it: this Mac is the host that was chosen, or one the
    /// Project was opened on before. Else nil.
    func ownServerKeyHash(for project: Project) -> String? {
        guard project.opensRemotely else {
            guard featureFlags.remoteTerminals, remoteTerminalsEnabled else { return nil }
            return remoteServerDirectory.localServerKeyHashes.sorted().first { project.hosts[$0] != nil }
        }
        return ProjectOpenTarget.isServersOwnMac(
            project: project,
            remoteFlag: featureFlags.remoteTerminals,
            gateOpen: remoteTerminalsEnabled,
            localServerKeyHashes: remoteServerDirectory.localServerKeyHashes) ? project.remote?.serverKeyHash : nil
    }

    /// The folder that decides whether `project` opens here or on its server
    /// (`ProjectOpenTarget.folderDecidingThePlace`).
    func folderDecidingWhereItOpens(_ project: Project) -> String? {
        ProjectOpenTarget.folderDecidingThePlace(
            of: project,
            remoteFlag: featureFlags.remoteTerminals,
            gateOpen: remoteTerminalsEnabled,
            pairedServers: remoteServerDirectory.servers,
            home: NSHomeDirectory(),
            localServerKeyHashes: remoteServerDirectory.localServerKeyHashes)
    }

    /// Whether `project` should wait for the paired servers before it opens.
    func projectNeedsServerList(_ project: Project, presence: (String) -> FolderPresence) -> Bool {
        ProjectOpenTarget.needsServerList(
            project: project,
            remoteFlag: featureFlags.remoteTerminals,
            gateOpen: remoteTerminalsEnabled,
            serversLoaded: remoteServerDirectory.hasLoaded,
            presence: presence,
            home: NSHomeDirectory(),
            localServerKeyHashes: remoteServerDirectory.localServerKeyHashes)
    }

    /// A restored Session that was opened on a host makes new
    /// terminals there again. A Project that can't open remotely now leaves
    /// the Session local, until the paired servers arrive. A folder here that
    /// nobody has asked about yet counts as not there until it answers.
    func restoreRemoteHomes(in restored: [WindowRuntime]) {
        var opensRemotely = false
        for session in restored.flatMap(\.sessions) {
            if session.runPlace != nil {
                opensRemotely = true
                session.remoteHome = homeOfRun(session)
                continue
            }
            guard let id = session.projectID, let saved = projectStore.project(id: id) else { continue }
            if session.remoteOverride == nil, session.landedHere == nil { session.remoteOverride = formerPlace(of: session, saved) }
            let project = effectiveProject(saved, for: session)
            guard project.opensRemotely else { continue }
            opensRemotely = true
            guard case .remote(let server, let root, let localRoot)? = try? keptProjectOpenTarget(for: project) else { continue }
            session.remoteHome = SessionRemoteHome(server: server, folder: root, localRoot: localRoot)
        }
        if opensRemotely { askForRemoteHomeFolders() }
        if opensRemotely, featureFlags.remoteTerminals { startFollowingRemoteServers() }
    }

    /// Where Batty 1.6.10 or older opened `session`, whose Project was set to
    /// that server, so the layout file doesn't say. Its base does; without one,
    /// a server that has all its terminals and that the Project was opened on.
    private func formerPlace(of session: SessionRuntime, _ project: Project) -> ProjectRemote? {
        if let former = session.projectBase?.formerRemote, session.projectBase?.project.id == project.id {
            let isThere = session.tree.allPanes.contains { pane in
                pane.source.server?.pin == former.serverKeyHash || pane.tabs.contains { $0.remote?.server.pin == former.serverKeyHash }
            }
            return isThere || heldRemoteLayout?.holds(sessionID: session.id) == true ? former : nil
        }
        guard session.projectBase == nil else { return nil }
        let tabs = SessionTerminalHome.terminalTabs(of: session.tree)
        guard let server = tabs.first?.remote?.server, project.hosts[server.pin] != nil,
              tabs.allSatisfy({ $0.remote?.server.pin == server.pin }) else { return nil }
        return ProjectServerChoice.remote(for: project, on: server)
    }

    /// A failed write is logged, never thrown: the Session already exists and
    /// a stale timestamp is the lesser harm.
    private func recordProjectOpen(_ store: ProjectStore, id: UUID, of session: SessionRuntime) {
        do {
            try store.recordOpen(id: id, at: projectUsageClock(), onHost: session.remoteHome?.server.pin)
        } catch {
            logger.error("openProject: recording lastOpenedAt failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// `fromCli` forwards to `WindowRuntime.removeSession(id:fromCli:)`,
    /// which is now the sole `session_destroyed` emitter (#0396) — this
    /// wrapper no longer emits its own copy, so a stale/unknown `id` (for
    /// which `windowOwning` finds nothing) emits nothing, fixing the
    /// phantom-event-before-validation defect the old duplicate emission
    /// here had.
    public func removeSession(id: UUID, fromCli: Bool = false) {
        // Locate the owning window by session ID — the session may be in any window.
        windowOwning(sessionID: id)?.removeSession(id: id, fromCli: fromCli)
    }

    public func renameSession(id: UUID, to newTitle: String, remembering: Bool = true) {
        // Locate the owning window by session ID — the session may be in any window.
        windowOwning(sessionID: id)?.renameSession(id: id, to: newTitle, remembering: remembering)
        // Cancel any in-flight AI naming — an explicit user rename pins
        // the title and must not be overwritten by a late suggestion.
        cancelNameSuggestion(forSessionID: id)
    }

    /// Returns the wait for the folder's name, or nil when the name is set.
    @discardableResult
    public func clearSessionName(id: UUID, remembering: Bool = true) -> Task<Void, Never>? {
        // Locate the owning window by session ID — the session may be in any window.
        windowOwning(sessionID: id)?.clearSessionName(id: id, remembering: remembering)
    }

    @discardableResult
    public func duplicateSession(id: UUID) -> SessionRuntime? {
        windowOwning(sessionID: id)?.duplicateSession(id: id)
    }

    /// No production caller today (#0316: views and `BattyCommands`/
    /// `BattyShortcuts` call the per-window `WindowRuntime` method directly);
    /// kept total anyway so a future caller of this public shim can't
    /// reintroduce the #0311 trap class. No-ops (with a log line) when
    /// `windows` is empty rather than acting on a phantom window.
    public func moveSessions(fromOffsets source: IndexSet, toOffset destination: Int) {
        guard let window = keyWindowOrFirstRegistered() else {
            logger.notice("moveSessions: no window available (windows empty); ignoring")
            return
        }
        window.moveSessions(fromOffsets: source, toOffset: destination)
    }

    /// No production caller today (#0316: see `moveSessions`'s note above;
    /// same reasoning applies here).
    public func selectSession(at index: Int) {
        guard let window = keyWindowOrFirstRegistered() else {
            logger.notice("selectSession: no window available (windows empty); ignoring")
            return
        }
        window.selectSession(at: index)
    }

    public func closeTab(id tabID: UUID) {
        // Locate the owning window to route the close to the correct
        // WindowRuntime rather than defaulting to windows[0].
        for window in windows {
            if window.locate(tabID: tabID) != nil {
                window.closeTab(id: tabID)
                return
            }
        }
        // An orphan view for a tab in no window can only be closed here,
        // from its own "press any key to close" request (#0535).
        if TerminalHostStore.shared.hasTerminalView(forTabID: tabID) {
            logger.warning("closeTab: tab \(tabID, privacy: .public) is in no window but still has a terminal view; releasing orphan")
            TerminalHostStore.shared.releaseTerminalView(forTabID: tabID)
        }
    }

    /// Called by `UITestDriver` (#0316: env-var-gated, compiled into the
    /// product but not a production caller today). Kept total anyway — see
    /// `moveSessions`'s note above. Closes without the running-command
    /// confirmation; a user-facing close goes through
    /// `requestCloseFocusedTab()` instead.
    public func closeFocusedTab() {
        guard let window = keyWindowOrFirstRegistered() else {
            logger.notice("closeFocusedTab: no window available (windows empty); ignoring")
            return
        }
        window.closeFocusedTab()
    }

    public func requestCloseTab(id tabID: UUID) {
        // Locate the owning window so the close-confirmation sheet appears
        // on the correct window's session, not always windows[0].
        for window in windows {
            if window.locate(tabID: tabID) != nil {
                window.requestCloseTab(id: tabID)
                return
            }
        }
    }

    /// No production caller today (#0316: see `moveSessions`'s note above).
    public func requestCloseFocusedTab() {
        guard let window = keyWindowOrFirstRegistered() else {
            logger.notice("requestCloseFocusedTab: no window available (windows empty); ignoring")
            return
        }
        window.requestCloseFocusedTab()
    }

    public func requestCloseOtherTabs(paneID: UUID, keepingTabID: UUID) {
        // Locate the owning window via pane ID so the operation targets
        // the correct window, not always windows[0].
        for window in windows {
            if window.sessions.contains(where: { $0.tree.allPanes.contains(where: { $0.id == paneID }) }) {
                window.requestCloseOtherTabs(paneID: paneID, keepingTabID: keepingTabID)
                return
            }
        }
    }

    /// No production caller today (#0316: see `moveSessions`'s note above).
    public func confirmPendingClose() {
        guard let window = keyWindowOrFirstRegistered() else {
            logger.notice("confirmPendingClose: no window available (windows empty); ignoring")
            return
        }
        window.confirmPendingClose()
    }

    /// No production caller today (#0316: see `moveSessions`'s note above).
    public func cancelPendingClose() {
        guard let window = keyWindowOrFirstRegistered() else {
            logger.notice("cancelPendingClose: no window available (windows empty); ignoring")
            return
        }
        window.cancelPendingClose()
    }

    public func focusPane(id: UUID) {
        // Locate the pane's owning window so focus is applied to the
        // correct WindowRuntime rather than always windows[0].
        for window in windows {
            if window.sessions.contains(where: { $0.tree.allPanes.contains(where: { $0.id == id }) }) {
                window.focusPane(id: id)
                if window.selectedSession?.tree.focusedPaneID == id {
                    window.visitFocusedTab()
                }
                return
            }
        }
    }

    /// Creates a Tab in the Pane `id` and moves Pane focus there, so the new
    /// Tab is typeable even when another Pane was focused. Both writes happen
    /// in the caller's event handler and request focus through the model
    /// setters (`SplitTree.focusedPaneID`, `PaneRuntime.activeTabID`); the
    /// last, the `activeTabID` write, targets the new Tab. Call
    /// only from user-event handlers (see docs/swiftui-observation-rules.md).
    /// Returns `nil` for an unknown Pane.
    @discardableResult
    public func addTab(toPaneID id: UUID, inheritingCWDFrom source: TabRuntime? = nil) -> TabRuntime? {
        guard let (window, pane) = locatePane(id: id) else { return nil }
        window.focusPane(id: id)
        return pane.addTab(inheritingCWDFrom: source)
    }

    func locatePane(id: UUID) -> (WindowRuntime, PaneRuntime)? {
        for window in windows {
            for session in window.sessions {
                if let pane = session.tree.allPanes.first(where: { $0.id == id }) {
                    return (window, pane)
                }
            }
        }
        return nil
    }

    /// Hides the pane with `id`, routing to the owning window. No-op when the
    /// pane is the last visible pane in its session (≥1 visible invariant).
    public func hidePane(id: UUID) {
        for window in windows {
            if window.sessions.contains(where: { $0.tree.allPanes.contains(where: { $0.id == id }) }) {
                window.hidePane(id: id)
                return
            }
        }
    }

    /// Un-hides the pane with `id`, routing to the owning window.
    public func showPane(id: UUID) {
        for window in windows {
            if window.sessions.contains(where: { $0.tree.allPanes.contains(where: { $0.id == id }) }) {
                window.showPane(id: id)
                return
            }
        }
    }

    // MARK: - XPC pane hide/show (#0382)

    /// Outcome of `hidePaneForXPC(id:)` — the app-side source of the XPC
    /// `pane hide` verb.
    public enum PaneHideOutcome: Equatable, Sendable {
        /// The pane was visible and is now hidden.
        case hidden
        /// The pane was already hidden — `pane hide` on a hidden pane
        /// succeeds quietly (idempotent), matching `pane show`'s own
        /// already-visible case.
        case alreadyHidden
        /// No pane with that id exists in any window — the
        /// stale/unknown-id case `AppXPCService` turns into a failure
        /// reply (CLI exit `4`).
        case unknownPane
        /// The pane is its session's only visible pane. `hidePane(id:)`
        /// already enforces the ≥1-visible-pane invariant (#0256) as a
        /// silent no-op (Void return, nothing for a caller to read); over
        /// XPC that would read as a false success (exit `0` for a hide
        /// that never happened), so this makes the refusal a visible
        /// failure instead — the same "visible failure over silent no-op"
        /// shape `PaneCloseOutcome.refusedLastPane` already established
        /// one tier up, applied to this pane-hide-specific invariant.
        case refusedLastVisiblePane
    }

    /// `pane hide` (#0382): hides `paneID`, reusing `hidePane(id:)` (the
    /// same entry point the sidebar's eye toggle uses) for the actual
    /// mutation — this method only classifies the outcome, it never
    /// duplicates `hidePane`'s hide/focus-move logic. Searches every
    /// window's every session, same as `closePane`/`splitPane`, so a
    /// background-session target resolves identically to a foreground one
    /// (#0257); never touches `selectedSessionID`.
    @discardableResult
    public func hidePaneForXPC(id paneID: UUID) -> PaneHideOutcome {
        for window in windows {
            guard let session = window.sessions.first(where: { $0.tree.allPanes.contains(where: { $0.id == paneID }) }),
                  let pane = session.tree.allPanes.first(where: { $0.id == paneID })
            else { continue }
            if pane.isHidden { return .alreadyHidden }
            guard session.tree.visiblePanes.count > 1 else {
                logger.notice("hidePaneForXPC: refused pane=\(paneID, privacy: .public) reason=last-visible-pane")
                return .refusedLastVisiblePane
            }
            window.hidePane(id: paneID)
            return .hidden
        }
        return .unknownPane
    }

    /// Outcome of `showPaneForXPC(id:)` — the app-side source of the XPC
    /// `pane show` verb.
    public enum PaneShowOutcome: Equatable, Sendable {
        /// The pane was hidden and is now visible.
        case shown
        /// The pane was already visible — `pane show` on a visible pane
        /// succeeds quietly (idempotent).
        case alreadyVisible
        /// No pane with that id exists in any window — the
        /// stale/unknown-id case `AppXPCService` turns into a failure
        /// reply (CLI exit `4`). The only failure mode: unlike `pane
        /// hide`, showing a pane never violates the ≥1-visible-pane
        /// invariant.
        case unknownPane
    }

    /// `pane show <pane-id>` (#0382): un-hides `paneID`, reusing
    /// `showPane(id:)` for the actual mutation. **No fallback target** —
    /// the CLI never resolves `BATTY_PANE_ID`/the focused pane for this
    /// verb (#0257: a hidden pane has no shell to run `batty` from), so
    /// `paneID` always names an explicit id by the time it reaches here.
    @discardableResult
    public func showPaneForXPC(id paneID: UUID) -> PaneShowOutcome {
        for window in windows {
            guard let session = window.sessions.first(where: { $0.tree.allPanes.contains(where: { $0.id == paneID }) }),
                  let pane = session.tree.allPanes.first(where: { $0.id == paneID })
            else { continue }
            if !pane.isHidden { return .alreadyVisible }
            window.showPane(id: paneID)
            return .shown
        }
        return .unknownPane
    }

    public func focusPane(containingTabID tabID: UUID) {
        // Locate the owning window via tab ID. This is also called from
        // TerminalClickFocusMonitor (event origin), so using the owning
        // window is more precise than keyWindowRuntime() — the clicked
        // terminal's window IS the target, and it may not yet be key
        // (the AppKit makeFirstResponder call comes in the same event).
        for window in windows {
            if window.locate(tabID: tabID) != nil {
                window.focusPane(containingTabID: tabID)
                return
            }
        }
    }

    public func jumpToTab(sessionID: UUID, tabID: UUID) {
        // Locate the owning window by session ID so the jump navigates the
        // correct window's state, not always windows[0].
        windowOwning(sessionID: sessionID)?.jumpToTab(sessionID: sessionID, tabID: tabID)
    }

    // MARK: - XPC focus verbs (#0381)

    /// Outcome of `focusSessionForXPC(id:)` — the app-side source of the
    /// XPC `session focus` verb.
    public enum SessionFocusOutcome: Equatable, Sendable {
        case focused
        /// No session with that id exists in any window — the
        /// stale/unknown-id case `AppXPCService` turns into a failure
        /// reply (CLI exit `4`).
        case unknownSession
    }

    /// `session focus <id>` (#0381): selects the target session and
    /// activates its window — #0257's 2026-07-27 terminology amendment
    /// names the `focus` verbs as the CLI's one sanctioned exception to
    /// "a mutation aimed at a background session must not switch the
    /// active session." Unlike `pane focus`/`tab focus`, there is no pane
    /// or tab to touch — this only ever changes `selectedSessionID` and
    /// brings the window forward. Reuses `windowOwning(sessionID:)` (the
    /// same lookup `renameSession`/`removeSession`/`duplicateSession` use)
    /// and `WindowRuntime.setSelectedSession(id:)` (the sidebar's own
    /// selection entry point).
    @discardableResult
    public func focusSessionForXPC(id sessionID: UUID) -> SessionFocusOutcome {
        focusSession(id: sessionID, activates: true)
    }

    /// A focus that the user doesn't see leaves the Tab's Bell Feed rows and the Session's Reminder.
    private func noteFocusVisit(in window: WindowRuntime, activates: Bool) {
        // With another app in front, the last used Window counts as looked at; here it must not.
        let isSeen = isBattyActiveProvider() && keyWindowProvider() != nil && userIsLooking(at: window, battyActive: true)
        if activates || isSeen { window.visitFocusedTab() }
    }

    /// `activates: false` leaves the key window and the app in front as they are, for a program in a
    /// remote terminal (`AppStateStore+ProgramFocus`).
    func focusSession(id sessionID: UUID, activates: Bool) -> SessionFocusOutcome {
        guard let window = windowOwning(sessionID: sessionID) else { return .unknownSession }
        window.setSelectedSession(id: sessionID)
        noteFocusVisit(in: window, activates: activates)
        if activates { activateWindow(window) }
        let event = WatchEventPayload(type: "session_focused", sessionID: sessionID, fromCli: true)
        AppEventWatcher.shared.send(eventType: event.type, payload: event)
        return .focused
    }

    /// Outcome of `focusPaneForXPC(id:)` — the app-side source of the XPC
    /// `pane focus` verb. Only one failure mode exists (unlike
    /// `PaneCloseOutcome`'s three cases), so this mirrors `NotifyOutcome`'s
    /// two-case shape.
    public enum PaneFocusOutcome: Equatable, Sendable {
        case focused
        /// No pane with that id exists in any window — the stale/unknown-id
        /// case `AppXPCService` turns into a failure reply (CLI exit `4`).
        case unknownPane
    }

    /// Outcome of `focusTabForXPC(id:)` — the app-side source of the XPC
    /// `tab focus` verb.
    public enum TabFocusOutcome: Equatable, Sendable {
        case focused
        /// No tab with that id exists in any window — the stale/unknown-id
        /// case `AppXPCService` turns into a failure reply (CLI exit `4`).
        case unknownTab
    }

    /// `pane focus <id>` (#0381): selects the pane's owning session and
    /// activates its window — #0257's 2026-07-27 terminology amendment
    /// names the `focus` verbs as the CLI's one sanctioned exception to
    /// "a mutation aimed at a background session must not switch the
    /// active session" — but leaves the pane's `activeTabID` untouched:
    /// moving focus between panes must never re-select tabs.
    ///
    /// Reuses `WindowRuntime.setSelectedSession(id:)` (the sidebar's own
    /// selection entry point, not a direct `selectedSessionID` write) and
    /// `WindowRuntime.focusPane(id:)` (already idempotent — re-asserting the
    /// focused pane writes nothing), and the
    /// same pane-owner search shape `splitPane`/`closePane`/`hidePane`/
    /// `showPane` above already use.
    @discardableResult
    public func focusPaneForXPC(id paneID: UUID) -> PaneFocusOutcome {
        focusPane(id: paneID, activates: true)
    }

    /// `activates` as in `focusSession(id:activates:)`.
    func focusPane(id paneID: UUID, activates: Bool) -> PaneFocusOutcome {
        for window in windows {
            guard let session = window.sessions.first(where: { $0.tree.allPanes.contains(where: { $0.id == paneID }) }) else { continue }
            // #0256's invariant ("focus must never land on a hidden pane")
            // holds for this verb too — un-hide before the focus write
            // below, same as `jumpToBellEntry`'s un-hide-before-navigating
            // rule. The Session is selected last: the selection runs the
            // focus and mark-seen effects against the Session's focused
            // Pane at the moment of the write (`WindowRuntime.selectedSessionID`).
            if let pane = session.tree.allPanes.first(where: { $0.id == paneID }), pane.isHidden {
                window.showPane(id: paneID)
            }
            window.focusPane(id: paneID)
            window.setSelectedSession(id: session.id)
            noteFocusVisit(in: window, activates: activates)
            if activates { activateWindow(window) }
            let event = WatchEventPayload(type: "pane_focused", sessionID: session.id, targetPaneID: paneID, fromCli: true)
            AppEventWatcher.shared.send(eventType: event.type, payload: event)
            return .focused
        }
        return .unknownPane
    }

    /// `tab focus <id>` (#0381): selects the tab if it isn't already its
    /// pane's active tab, and implies focusing that pane — the tab-level
    /// counterpart of `focusPaneForXPC(id:)`, one tier further down, both
    /// activating per the same terminology amendment. Mirrors
    /// `WindowRuntime.jumpToTab`'s write order (focus pane, set
    /// `activeTabID`, select session last) and, per #0145, also emits
    /// `active_tab_changed` when the write actually flips the active tab —
    /// `jumpToTab` emits it (`WindowRuntime.swift`), and a `batty watch`
    /// subscriber relying on that event to track the active tab must not
    /// silently miss a change driven by `tab focus`. Reuses
    /// `WindowRuntime.locate(tabID:)` rather than re-walking the tree.
    @discardableResult
    public func focusTabForXPC(id tabID: UUID) -> TabFocusOutcome {
        focusTab(id: tabID, activates: true)
    }

    /// `activates` as in `focusSession(id:activates:)`.
    func focusTab(id tabID: UUID, activates: Bool) -> TabFocusOutcome {
        for window in windows {
            guard let location = window.locate(tabID: tabID) else { continue }
            // Same #0256 invariant as `focusPaneForXPC`: un-hide the
            // containing pane before the focus write, since `tab focus`
            // implies focusing its pane.
            if location.pane.isHidden {
                window.showPane(id: location.pane.id)
            }
            window.focusPane(id: location.pane.id)
            let oldTabID = location.pane.activeTabID
            if oldTabID != tabID {
                let oldTabTitle = location.pane.tabs.first(where: { $0.id == oldTabID })?.titleOverride ?? ""
                location.pane.activeTabID = tabID
                let newTabTitle = location.pane.tabs.first(where: { $0.id == tabID })?.titleOverride ?? ""
                let activeTabChangedEvent = WatchEventPayload(
                    type: "active_tab_changed",
                    sessionID: location.session.id,
                    targetPaneID: location.pane.id,
                    oldTabTitle: oldTabTitle,
                    newTabTitle: newTabTitle,
                    fromCli: true
                )
                AppEventWatcher.shared.send(eventType: activeTabChangedEvent.type, payload: activeTabChangedEvent)
            }
            // Selected last, as in `focusPaneForXPC`.
            window.setSelectedSession(id: location.session.id)
            noteFocusVisit(in: window, activates: activates)
            if activates { activateWindow(window) }
            let event = WatchEventPayload(type: "tab_focused", sessionID: location.session.id, targetPaneID: location.pane.id, tabID: tabID, fromCli: true)
            AppEventWatcher.shared.send(eventType: event.type, payload: event)
            return .focused
        }
        return .unknownTab
    }

    // MARK: - XPC tab new (#0667)

    /// Outcome of `newTabForXPC` — the app-side source of `tab new`.
    public enum TabNewOutcome: Equatable, Sendable {
        case created(sessionID: UUID, paneID: UUID, tabID: UUID)
        case unknownPane
        case notTerminal
    }

    /// The Tab a new Tab inherits its working directory from: the caller's
    /// Tab when it lives in `pane`, else the Pane's active Tab.
    static func tabNewSource(in pane: PaneRuntime, sourceTabID: UUID?) -> TabRuntime? {
        if let sourceTabID, let tab = pane.tabs.first(where: { $0.id == sourceTabID }) {
            return tab
        }
        return pane.activeTab
    }

    /// `tab new`: adds a terminal Tab to the Pane without touching the
    /// focused Pane, the selected Session or the key window, so an agent
    /// never moves the user's typing out of the Pane they're in. Without
    /// `background` the new Tab becomes the Pane's active Tab.
    @discardableResult
    public func newTabForXPC(paneID: UUID, sourceTabID: UUID?, command: String?, workingDirectory: String?, background: Bool, notifyOnExit: Bool = false) -> TabNewOutcome {
        for window in windows {
            for session in window.sessions {
                guard let pane = session.tree.allPanes.first(where: { $0.id == paneID }) else { continue }
                // Checked here because `addTab`'s own kind gate returns the
                // existing active Tab instead of failing.
                guard pane.kind == .terminal else { return .notTerminal }
                let oldTabID = pane.activeTabID
                let oldTabTitle = pane.tabs.first(where: { $0.id == oldTabID })?.titleOverride ?? ""
                let tab = pane.addTab(
                    inheritingCWDFrom: Self.tabNewSource(in: pane, sourceTabID: sourceTabID),
                    workingDirectory: workingDirectory,
                    command: command.flatMap { $0.isEmpty ? nil : $0 },
                    notifyOnExit: notifyOnExit,
                    select: !background
                )
                tab.markOpenedByAgent()
                let created = WatchEventPayload(type: "tab_created", sessionID: session.id, targetPaneID: pane.id, tabID: tab.id, fromCli: true)
                AppEventWatcher.shared.send(eventType: created.type, payload: created)
                if pane.activeTabID != oldTabID {
                    let changed = WatchEventPayload(
                        type: "active_tab_changed",
                        sessionID: session.id,
                        targetPaneID: pane.id,
                        oldTabTitle: oldTabTitle,
                        newTabTitle: tab.titleOverride ?? "",
                        fromCli: true
                    )
                    AppEventWatcher.shared.send(eventType: changed.type, payload: changed)
                }
                return .created(sessionID: session.id, paneID: pane.id, tabID: tab.id)
            }
        }
        return .unknownPane
    }

    /// Makes `window`'s `NSWindow` key and front and brings the app itself
    /// forward — the cross-window bring-forward half of the focus verbs'
    /// activation. The XPC focus verbs are always the out-of-app case (an
    /// agent runs `batty` from a shell while the human is in another app or
    /// Space), and so is a click on a banner (`jumpToBellEntry`,
    /// `openReminderSession`, a banner's Tab), hence
    /// `NSApp.activate(ignoringOtherApps:)`.
    /// Also deminiaturizes first — `makeKeyAndOrderFront` does not restore
    /// a minimized window, so `pane focus` into one would otherwise be a
    /// silent visual no-op. A responder/app-activation-changing AppKit
    /// call: legal here for the same reason it's legal in
    /// `jumpToBellEntry`/`BellNotifier` — every caller is event-origin: the
    /// XPC-dispatched `Task { @MainActor }` in `AppXPCService.perform`, the
    /// trust sheet's button via `resolveStartupTrust`, and `openProject`'s
    /// focus-existing branch, reached from GUI project opens (Command
    /// Palette, project editor) via `ProjectOpenPresenter` and from
    /// `UITestDriver`; and `openProject`'s create path and
    /// `requestOpenProject`'s trust-sheet path when a GUI open starts with an
    /// auxiliary window key —
    /// never from view-update code. No-op when the window has no
    /// registered `NSWindow` yet (unit tests, headless CLI-only contexts)
    /// — the selection/focus writes above already ran regardless, which is
    /// what the store-state assertions in tests exercise.
    func activateWindow(_ window: WindowRuntime) {
        guard raiseWindow(window) else { return }
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Makes `window` the key one of Batty's, without bringing Batty in front of another app.
    @discardableResult
    func raiseWindow(_ window: WindowRuntime) -> Bool {
        windowActivationObserver?(window)
        guard let nsWindow = nsWindow(for: window.id) else { return false }
        if nsWindow.isMiniaturized {
            nsWindow.deminiaturize(nil)
        }
        nsWindow.makeKeyAndOrderFront(nil)
        return true
    }

    /// Shows Tab `tabID` wherever it is open, and brings its Window forward
    /// when that isn't `window`, the one the user acted in. A nil `window` is
    /// `defaultTargetWindow()`: while a popover is key, the Window it belongs
    /// to. Only for the user's own actions, and event-origin only, like
    /// `activateWindow`.
    func revealTab(id tabID: UUID, from window: WindowRuntime?) {
        guard let owner = self.window(holdingTab: tabID), let location = owner.locate(tabID: tabID) else { return }
        let actedIn = window ?? defaultTargetWindow()
        owner.jumpToTab(sessionID: location.session.id, tabID: tabID)
        if owner !== actedIn { activateWindow(owner) }
    }

    // MARK: - Bell event routing (global — searches across all windows)

    /// Routes `count` BELs from the tab with `tabID`, each stamped `at`
    /// (the ring instant the delegate captured; `count > 1` only for bells
    /// buffered in `TabRuntime` before ``wireBellReporting(for:)`` ran).
    /// The tab's own counters were already advanced by
    /// `TabRuntime.receiveRingBell(at:)`. The `windowID` on each entry is
    /// the owning window's ID. A bell counts as "seen at creation" only when
    /// the tab is the active focused tab AND the user is looking at its
    /// window (`userIsLooking(at:battyActive:)`). A seen bell while Batty is
    /// active, or any bell from a muted Session, adds no entry
    /// (`routeRealTabBell`).
    func recordBell(forTabID tabID: UUID, count: Int, at: Date, surfaceID: UUID = UUID()) {
        guard count > 0 else { return }
        for window in windows {
            guard let location = window.locate(tabID: tabID) else { continue }
            for _ in 0..<count {
                let battyActive = isBattyActiveProvider()
                let entry = BellFeedEntry(
                    timestamp: at,
                    windowID: window.id.value,
                    sessionID: location.session.id,
                    paneID: location.pane.id,
                    tabID: location.tab.id,
                    surfaceID: surfaceID,
                    message: nil,
                    seen: location.isFocused && userIsLooking(at: window, battyActive: battyActive),
                    source: .bell
                )
                routeRealTabBell(entry, in: window, at: location, trigger: .bel, battyActive: battyActive)
            }
            return
        }
    }

    /// Routes one desktop notification (OSC 9 / OSC 777) from the tab with
    /// `tabID`, with the formatted `message` and ring instant `at` the
    /// delegate passed. Seen-ness follows ``recordBell(forTabID:count:at:surfaceID:)``.
    /// A seen notification while Batty is active, or any notification from a
    /// muted Session, adds no entry (`routeRealTabBell`).
    func recordDesktopNotification(forTabID tabID: UUID, message: String?, at: Date, surfaceID: UUID = UUID()) {
        for window in windows {
            guard let location = window.locate(tabID: tabID) else { continue }
            let battyActive = isBattyActiveProvider()
            let entry = BellFeedEntry(
                timestamp: at,
                windowID: window.id.value,
                sessionID: location.session.id,
                paneID: location.pane.id,
                tabID: location.tab.id,
                surfaceID: surfaceID,
                message: message,
                seen: location.isFocused && userIsLooking(at: window, battyActive: battyActive),
                source: .osc
            )
            routeRealTabBell(entry, in: window, at: location, trigger: .oscNotification, battyActive: battyActive)
            return
        }
    }

    /// What rang in the Tab with `tabID` while Batty was closed, as one row with
    /// the time it rang. Mute, the front Tab and repeats follow
    /// ``recordBell(forTabID:count:at:surfaceID:)``. Returns the row it added.
    /// `banner: false` leaves the banner to the caller.
    func recordMissedAlerts(_ missed: MissedAlerts, forTabID tabID: UUID, banner: Bool) -> BellFeedEntry? {
        guard let window = window(holdingTab: tabID), let location = window.locate(tabID: tabID),
              let alert = location.tab.noteMissedAlerts(missed) else { return nil }
        let battyActive = isBattyActiveProvider()
        logger.info("missed while closed: tab=\(tabID.uuidString, privacy: .public) kind=\(alert.source.rawValue, privacy: .public)")
        let entry = BellFeedEntry(
            timestamp: alert.at,
            windowID: window.id.value,
            sessionID: location.session.id,
            paneID: location.pane.id,
            tabID: tabID,
            surfaceID: tabID,
            message: alert.message,
            seen: location.isFocused && userIsLooking(at: window, battyActive: battyActive),
            source: alert.source
        )
        let route = routeRealTabBell(entry, in: window, at: location, trigger: alert.source == .bell ? .bel : .oscNotification, battyActive: battyActive, banner: banner, byTime: true)
        if case .recorded(let row) = route { return row }
        return nil
    }

    /// Outcome of `recordCLINotification` — #0284's XPC `notify` verb.
    public enum NotifyOutcome: Equatable, Sendable {
        /// The reply says whether the row was recorded, collapsed into the
        /// row of the same text, or dropped (muted Session, or a Tab the user is
        /// looking at).
        case posted(NotifyReply)
        /// No tab with that id exists in any window — the stale/unknown-id
        /// case `AppXPCService` turns into a failure reply (CLI exit `4`).
        case unknownTab
    }

    /// Posts a CLI-originated notification into the Bell Feed, unless the
    /// user is looking at it or its Session is muted (`routeRealTabBell`), attributed to a real tab — #0284's `notify` verb, the terminal step of the
    /// agent loop (#0257). Deliberately rides the same `BellFeedEntry`
    /// shape every other entry uses rather than growing a kind/placeholder-
    /// id path: `BellFeedView.pathLabel(for:)`'s `(closed)` fallback and
    /// `jumpToBellEntry`'s dead-window no-op both assume a live tab, so
    /// resolving to one for real makes click-to-jump, cleanup-on-close
    /// (`cleanUpBellState(forTabIDs:)`), and the AI summarizer all work
    /// unmodified instead of needing new UI-facing plumbing for a
    /// placeholder shape.
    ///
    /// Shares its post-resolution plumbing (`BellFeedEntry` construction,
    /// unseen propagation, `postNotification`, `scheduleSummarization`)
    /// with `recordBell`/`recordDesktopNotification` — it diverges only
    /// in how the tab id and message are obtained. It never passes through
    /// `TabRuntime`'s bell counters (which the delegate-driven BEL/OSC
    /// intake advances): a CLI `notify` invocation is deliberately exactly
    /// one entry per call.
    ///
    /// `surfaceID` is set to the resolved tab id, not a fresh random UUID
    /// like the other two record methods' `surfaceID: UUID = UUID()`
    /// default — #0281's Gotchas flagged that default as vestigial (nothing
    /// reads it) and worth cleaning up "whenever the feed model is next
    /// touched." This is that touch, scoped to this new call site only; the
    /// existing two are left alone.
    @discardableResult
    public func recordCLINotification(tabID: UUID, title: String, body: String?, playSound: Bool) -> NotifyOutcome {
        for window in windows {
            guard let location = window.locate(tabID: tabID) else { continue }
            let battyActive = isBattyActiveProvider()
            let entry = BellFeedEntry(
                timestamp: Date(),
                windowID: window.id.value,
                sessionID: location.session.id,
                paneID: location.pane.id,
                tabID: location.tab.id,
                surfaceID: location.tab.id,
                message: Self.formatNotifyMessage(title: title, body: body),
                seen: location.isFocused && userIsLooking(at: window, battyActive: battyActive),
                source: .cli
            )
            let route = routeRealTabBell(entry, in: window, at: location, trigger: .cliNotification, battyActive: battyActive, playSound: playSound)
            let ids = (sessionID: location.session.id, paneID: location.pane.id, tabID: location.tab.id)
            switch route {
            case .recorded(let row):
                return .posted(NotifyReply(result: .recorded, bellID: row.id, sessionID: ids.sessionID, paneID: ids.paneID, tabID: ids.tabID))
            case .collapsed(let row):
                return .posted(NotifyReply(result: .collapsed, bellID: row.id, sessionID: ids.sessionID, paneID: ids.paneID, tabID: ids.tabID))
            case .dropped(let reason):
                return .posted(NotifyReply(result: .dropped, dropReason: reason, sessionID: ids.sessionID, paneID: ids.paneID, tabID: ids.tabID))
            }
        }
        return .unknownTab
    }

    /// Another client took control of a remote Tab the user was typing in:
    /// one unseen row on that Tab, with no sound and no system notification
    /// (Batty was frontmost). Bypasses the focused-Tab drop that ordinary
    /// bells take, since the row is for exactly that Tab. Nothing when the
    /// Tab is no longer the focused Tab of the key Window, or no Batty
    /// Window is key.
    func recordRemoteDemotion(tabID: UUID, message: String) {
        guard let key = keyWindowProvider(), let keyWindowID = nsWindowMap[ObjectIdentifier(key)] else { return }
        for window in windows {
            guard let location = window.locate(tabID: tabID) else { continue }
            guard location.isFocused, window.id == keyWindowID else { return }
            let entry = BellFeedEntry(
                timestamp: Date(),
                windowID: window.id.value,
                sessionID: location.session.id,
                paneID: location.pane.id,
                tabID: location.tab.id,
                surfaceID: location.tab.id,
                message: message,
                seen: false,
                source: .remote
            )
            bellFeed.record(entry)
            window.propagateUnseenForced(at: location)
            logger.notice("remote demotion row for tab \(tabID, privacy: .public)")
            return
        }
    }

    private static func formatNotifyMessage(title: String, body: String?) -> String {
        guard let body, !body.isEmpty else { return title }
        return "\(title)\n\(body)"
    }

    // MARK: - Footprint warning (#0290)

    /// Fired by `footprintMonitor.onWarn` when a sample crosses a new
    /// soft-limit step. Records a Bell Feed entry stating the current
    /// footprint and Terminal Session count — so the user has something
    /// actionable to close — then asks `notifier` for the paired system
    /// notification (`BellNotifier.postWithoutTab` only fires it when
    /// Batty isn't frontmost, since the Bell Feed's unseen dot already covers
    /// the frontmost case).
    ///
    /// `sessionCount` is read from `TerminalHostStore.shared` at call time
    /// so the number always reflects what's actually open when the warning
    /// fires, not a stale count captured when the sampling timer started.
    func recordFootprintWarning(footprintBytes: UInt64, step: Int) {
        let sessionCount = TerminalHostStore.shared.terminalSessionCount
        let footprintText = Self.formatGB(footprintBytes)
        let message = Self.footprintWarningMessage(footprintText: footprintText, sessionCount: sessionCount)
        logger.notice("recordFootprintWarning: step=\(step, privacy: .public) footprint=\(footprintBytes, privacy: .public) sessionCount=\(sessionCount, privacy: .public)")
        let entry = BellFeedEntry(
            timestamp: Date(),
            windowID: BellFeedEntry.systemID,
            sessionID: BellFeedEntry.systemID,
            paneID: BellFeedEntry.systemID,
            tabID: BellFeedEntry.systemID,
            surfaceID: BellFeedEntry.systemID,
            message: message,
            seen: false,
            source: .system
        )
        bellFeed.record(entry)
        notifier?.postWithoutTab(
            title: String(localized: "Batty — Memory Usage"),
            body: message,
            identifier: entry.id.uuidString
        )
    }

    /// One Bell Feed row, with no banner or sound, when the terminal layout
    /// couldn't be read in full (#1099). `recoveredCount` terminals were
    /// running without a Tab and have one now.
    func recordLayoutProblem(recoveredCount: Int) {
        bellFeed.record(BellFeedEntry(
            timestamp: Date(),
            windowID: BellFeedEntry.systemID,
            sessionID: BellFeedEntry.systemID,
            paneID: BellFeedEntry.systemID,
            tabID: BellFeedEntry.systemID,
            surfaceID: BellFeedEntry.systemID,
            message: Self.layoutProblemMessage(recoveredCount: recoveredCount),
            seen: false,
            source: .system
        ))
    }

    /// One Bell Feed row each, with no banner or sound, for terminals that
    /// were ended without the user's asking (#1122).
    func recordEndedTerminals(_ entries: [HostEndedRecord.Entry]) {
        for entry in entries {
            bellFeed.record(BellFeedEntry(
                timestamp: entry.date,
                windowID: BellFeedEntry.systemID,
                sessionID: BellFeedEntry.systemID,
                paneID: BellFeedEntry.systemID,
                tabID: BellFeedEntry.systemID,
                surfaceID: BellFeedEntry.systemID,
                message: Self.endedTerminalsMessage(entry),
                seen: false,
                source: .system
            ))
        }
    }

    static func endedTerminalsMessage(_ entry: HostEndedRecord.Entry, bundle: Bundle = .main, locale: Locale = .autoupdatingCurrent) -> String {
        let count = entry.terminals
        return switch entry.reason {
        case .appRemoved:
            String(localized: "Batty's app was gone for an hour, so \(count) terminals were ended.", bundle: bundle, locale: locale)
        case .incompatible:
            String(localized: "This version of Batty can't take over terminals from the other one, so \(count) terminals were ended.", bundle: bundle, locale: locale)
        case .lostInUpdate:
            String(localized: "\(count) terminals couldn't be carried over in an update and were ended.", bundle: bundle, locale: locale)
        case .untrusted:
            String(localized: "The terminal helper wasn't signed by Batty's developer. It was replaced, and \(count) terminals were ended.", bundle: bundle, locale: locale)
        }
    }

    static func layoutProblemMessage(recoveredCount: Int, bundle: Bundle = .main, locale: Locale = .autoupdatingCurrent) -> String {
        let problem = String(localized: "Batty couldn't read all of its saved layout.", bundle: bundle, locale: locale)
        guard recoveredCount > 0 else { return problem }
        return problem + " " + String(localized: "\(recoveredCount) terminals kept running and are in the Sidebar.", bundle: bundle, locale: locale)
    }

    /// The plural rule lives in `Localizable.xcstrings` (a manually-added
    /// "plural" variation, matching the other BattyKit strings extracted
    /// there by hand — see #0295), not an English ternary baked into the
    /// interpolation. All 15 locales currently carry the same English text
    /// (non-en marked `needs_review`), so every locale applies its own CLDR
    /// plural rule to the same words and gets correct singular/plural
    /// grammar today; translating the sentence itself into the other 14
    /// languages is separate future work, not blocked on this.
    ///
    /// `bundle`/`locale` default to the environment (`String(localized:)`'s
    /// own defaults) so production call sites don't need to pass anything;
    /// the parameters exist so a test can point `String(localized:)` at a
    /// bundle it compiled itself from the real catalog on disk. That's
    /// necessary, not just convenient: under `BattyKitTests`, `Bundle.main`
    /// resolves to the xctest runner, not `Batty.app`, so with no bundle
    /// override `String(localized:)` can't reach any compiled catalog and
    /// silently falls back to this function's own English source text —
    /// which would make a test look like it verified plural resolution
    /// while actually verifying nothing.
    static func footprintWarningMessage(
        footprintText: String,
        sessionCount: Int,
        bundle: Bundle = .main,
        locale: Locale = .autoupdatingCurrent
    ) -> String {
        String(
            localized: "Batty is using \(footprintText) across \(sessionCount) Terminal Sessions. Close some to free memory.",
            bundle: bundle,
            locale: locale
        )
    }

    /// `ByteCountFormatter` rounds to as few significant digits as it can
    /// (a footprint just over a 4 GB limit can render as "4 GB", making a
    /// warning look like it fired for no reason), and its `.memory` count
    /// style already uses 1024-based units under a decimal "GB" label — the
    /// same convention `SettingsPreference.resolvedFootprintSoftLimitBytes()`
    /// uses to turn the Settings GB stepper into bytes. Formatting by hand
    /// with a fixed two decimal places keeps the warning text visibly above
    /// whatever limit it just crossed.
    ///
    /// The divisor is `1_073_741_824` (2³⁰), i.e. GiB, not decimal GB — this
    /// is deliberate, not a bug to "correct" toward 1_000_000_000. Verified
    /// empirically (#0295): a process whose exact `phys_footprint` was known
    /// from `task_info` was independently reported by both `footprint -p`
    /// and `top` as bytes ÷ 2²⁰, and `ByteCountFormatter.CountStyle.memory`
    /// — Apple's own memory-display style — is likewise 1024-based under a
    /// decimal-looking "GB" label. Activity Monitor follows the same
    /// convention. So this divisor already matches both the number and the
    /// label Activity Monitor shows; switching to 1_000_000_000 would create
    /// the mismatch it might look like it's fixing.
    ///
    /// `locale` defaults to the environment so `formatted(_:)` renders the
    /// decimal separator the user's locale expects (comma, not always ".")
    /// — the app ships 15 locales via `Batty/Localizable.xcstrings`. The
    /// parameter exists so tests can pin a specific locale deterministically
    /// instead of depending on the test machine's locale.
    static func formatGB(_ bytes: UInt64, locale: Locale = .autoupdatingCurrent) -> String {
        let gb = Double(bytes) / 1_073_741_824
        let number = gb.formatted(.number.precision(.fractionLength(2)).locale(locale))
        return "\(number) GB"
    }

    public func markBellSeen(id: UUID) {
        let wasUnread = bellFeed.entries.contains { $0.id == id && !$0.seen }
        // A row that was read already has left every unseen counter.
        guard let entry = bellFeed.markSeen(id: id), wasUnread else { return }
        for window in windows {
            window.decrementUnseen(for: entry)
        }
    }

    public func markAllBellsSeen() {
        let touched = bellFeed.markAllSeen()
        for entry in touched {
            for window in windows {
                window.decrementUnseen(for: entry)
            }
        }
        // Nothing is unread now, so no count may stay, whatever it drifted to.
        for window in windows {
            for session in window.sessions {
                if session.unseenBellCount != 0 { session.unseenBellCount = 0 }
                for pane in session.tree.allPanes {
                    if pane.unseenBellCount != 0 { pane.unseenBellCount = 0 }
                    for tab in pane.tabs where tab.unseenBellCount != 0 { tab.unseenBellCount = 0 }
                }
            }
        }
    }

    /// A read row has already left every unseen counter, so none changes.
    public func clearReadBells() {
        bellFeed.removeReadEntries()
    }

    /// Navigates to the bell feed entry's session/pane/tab in its owning
    /// window, then brings that window forward, from the Dock too
    /// (event-origin call — legal only from a user gesture such as a feed
    /// click or notification tap, never from view-update code). In this order,
    /// because a window that becomes key marks its front Tab's bells read, and
    /// the user goes to this Tab. If the entry's window is no longer registered
    /// (the window was closed), the entry is marked seen and the jump no-ops.
    /// A system entry (`BellFeedEntry.systemID`, e.g. the footprint warning)
    /// takes the same no-op path — it never had an owning window to begin
    /// with, not a closed one.
    public func jumpToBellEntry(_ entry: BellFeedEntry) {
        // Resolve owning window by matching windowID in the entry.
        let owningWindowID = WindowID(entry.windowID)
        guard let owningWindow = windows.first(where: { $0.id == owningWindowID }) else {
            if entry.windowID == BellFeedEntry.systemID {
                logger.info("jumpToBellEntry: entry \(entry.id, privacy: .public) is a system entry with no owning window; marking seen")
            } else {
                logger.info("jumpToBellEntry: owning windowID=\(entry.windowID, privacy: .public) no longer live; marking entry seen")
            }
            markBellSeen(id: entry.id)
            return
        }
        owningWindow.jumpToBellEntry(entry)
        owningWindow.noteUserSelection()
        activateWindow(owningWindow)
    }

    /// Visits the newest unread row the way a row click does (mark read, then
    /// jump), and brings its Window forward. Rows whose Window, Session, Pane
    /// or Tab is gone are marked read and skipped. Returns the visited row, or
    /// nil when nothing was unread. Event-origin only (XPC dispatch, a key
    /// event); shared by `batty bell jump` and the #0699 shortcut.
    @discardableResult
    public func jumpToLatestUnreadBell() -> BellFeedEntry? {
        for _ in 0..<bellFeed.entries.count {
            guard let entry = bellFeed.latestUnreadEntry else { return nil }
            guard let window = windows.first(where: { $0.id.value == entry.windowID }),
                  window.canJumpToBellEntry(entry) else {
                markBellSeen(id: entry.id)
                continue
            }
            markBellSeen(id: entry.id)
            window.jumpToBellEntry(entry)
            activateWindow(window)
            return entry
        }
        return nil
    }

    /// Returns the `NSWindow` registered for `windowID`, if any.
    public func nsWindow(for windowID: WindowID) -> NSWindow? {
        for (key, id) in nsWindowMap where id == windowID {
            // Reverse-lookup: ObjectIdentifier → NSWindow requires iterating
            // all windows to find the one whose identifier matches. Since the
            // map is small (one entry per content window), this is fine.
            return NSApp.windows.first { ObjectIdentifier($0) == key }
        }
        return nil
    }

    /// The Window that holds a Tab, wherever it was moved.
    func window(holdingTab tabID: UUID) -> WindowRuntime? {
        windows.first { $0.locate(tabID: tabID) != nil }
    }

    /// Whether a sheet or sheet-style dialog is attached to `windowID`'s window.
    public func windowHasAttachedSheet(_ windowID: WindowID) -> Bool {
        nsWindow(for: windowID)?.attachedSheet != nil
    }

    // MARK: - Terminal signals

    /// Connects what the Tab's terminal tells: its end, its folder and its
    /// alerts. Can run again without harm. Bells that rang before the first
    /// time are delivered now, which writes observed state: call it from an
    /// action, never from a view update.
    public func wireTerminalSignals(for tab: TabRuntime) {
        // Stored on `tab.terminal`, so capturing the Tab would retain it forever.
        let tabID = tab.id
        tab.terminal.onClose = { [weak self] processAlive in
            logger.info("onClose tab=\(tabID, privacy: .public) processAlive=\(processAlive)")
            self?.closeTab(id: tabID)
        }
        wireWorkingDirectoryReporting(for: tab)
        wireBellReporting(for: tab)
        tab.onMissedAlerts = { [weak self] tab, report in self?.receiveMissedAlerts(report, from: tab) }
    }

    // MARK: - Bell intake wiring (#0561)

    /// Routes this Tab's delegate-driven BEL and OSC 9/777 events into the
    /// Bell Feed, synchronously from the libghostty callback (#0561).
    /// Idempotent: re-wiring replaces the intake. Bells rung before the
    /// first wiring are flushed from `TabRuntime`'s buffer here.
    public func wireBellReporting(for tab: TabRuntime) {
        tab.setBellIntake { [weak self] tab, event in
            self?.receiveBellIntake(event, fromTabID: tab.id)
        }
    }

    /// The intake ``wireBellReporting(for:)`` installs. A Tab no Window
    /// locates gets no Bell Feed entry.
    func receiveBellIntake(_ event: BellIntakeEvent, fromTabID tabID: UUID) {
        let located = windows.contains { $0.locate(tabID: tabID) != nil }
        switch event {
        case let .bel(count, at):
            logger.info("bell intake: tab=\(tabID.uuidString, privacy: .public) kind=bel count=\(count) located=\(located)")
            guard located else {
                logger.debug("bell intake skipped: no window locates tab=\(tabID.uuidString, privacy: .public)")
                return
            }
            recordBell(forTabID: tabID, count: count, at: at)
        case let .desktopNotification(message, at):
            logger.info("bell intake: tab=\(tabID.uuidString, privacy: .public) kind=osc located=\(located)")
            guard located else {
                logger.debug("bell intake skipped: no window locates tab=\(tabID.uuidString, privacy: .public)")
                return
            }
            recordDesktopNotification(forTabID: tabID, message: message, at: at)
        }
    }

    // MARK: - pwd delegate wiring (#0436)

    /// Installs the pwd delegate callback for `tab`: libghostty's
    /// authoritative pwd report drives session and tab auto-naming through
    /// ``applyReportedWorkingDirectory(_:to:)``. Part of
    /// ``wireTerminalSignals(for:)``.
    public func wireWorkingDirectoryReporting(for tab: TabRuntime) {
        tab.terminalDelegate.onWorkingDirectoryChange = { [weak self, weak tab] path in
            guard let self, let tab else { return }
            self.applyReportedWorkingDirectory(path, to: tab)
        }
    }

    /// The pwd delegate callback's single entry point. `path` is
    /// non-optional by design: the round-1 review found that an
    /// optional-with-`nil`-default `reportedPath` parameter on the naming
    /// methods let a caller silently reintroduce the stale read this issue
    /// fixes (passing `nil`, or a call site that dropped the argument,
    /// compiled and passed every existing test). Making the reported path
    /// required here means that mistake fails to compile instead.
    ///
    /// Returns the wait for the folder to answer, or nil when everything was
    /// settled in this turn. Only tests await it.
    @discardableResult
    public func applyReportedWorkingDirectory(_ path: String, to tab: TabRuntime) -> Task<Void, Never>? {
        tab.applyReportedWorkingDirectory(path)
        return Self.joined([
            applySessionAutoNaming(forTabID: tab.id, reportedPath: path),
            applyTabAutoNaming(for: tab, reportedPath: path),
        ])
    }

    private static func joined(_ tasks: [Task<Void, Never>?]) -> Task<Void, Never>? {
        let waiting = tasks.compactMap { $0 }
        guard waiting.count > 1 else { return waiting.first }
        return Task { for task in waiting { await task.value } }
    }

    // MARK: - CWD-driven auto-naming (global — AI machinery stays process-wide)

    /// When the anchor tab (first leaf pane's first tab) of a session moves
    /// to a CWD that has a cached name OR matches a project-name rule,
    /// apply the derived name as the session title — but only if the user
    /// hasn't explicitly renamed the session (`titleOverride == true`).
    /// Mirrors the write rule in `renameSession` — only the anchor tab's CWD
    /// drives auto-naming. Cache hits beat project-name extraction so that
    /// a previously-typed rename in this CWD always wins (`#0058` + `#0089`).
    ///
    /// Single-pane sessions also reset to the default `Session N` title
    /// when CWD moves *out* of any project directory (no cache hit, no
    /// project rule match). Multi-pane sessions are skipped entirely —
    /// each pane has its own CWD and picking one would be arbitrary
    /// (`#0213`).
    ///
    /// On-demand path only: resolves the cwd from the live
    /// `terminal.workingDirectory`/`configuration.workingDirectory`. Do
    /// **not** call this from the pwd delegate callback — at that point
    /// `terminal.workingDirectory` is still the *previous* directory,
    /// because `TerminalViewState`'s write is deferred to the next
    /// main-queue turn (`publishSoon`, libghostty-spm). The callback path
    /// goes through ``applyReportedWorkingDirectory(_:to:)`` instead, which
    /// takes the reported path directly (#0436).
    ///
    /// Returns the wait for the folder to answer, or nil when everything was
    /// settled in this turn. Only tests await it.
    @discardableResult
    public func handleWorkingDirectoryChange(forTabID tabID: UUID) -> Task<Void, Never>? {
        applySessionAutoNaming(forTabID: tabID, reportedPath: nil)
    }

    /// Shared core of ``handleWorkingDirectoryChange(forTabID:)`` and
    /// ``applyReportedWorkingDirectory(_:to:)``. `reportedPath`, when given,
    /// is used as-is instead of re-reading `terminal.workingDirectory`;
    /// `nil` falls back to the live property for the on-demand callers.
    /// A remote anchor Tab's folder is on its server, so nothing is looked up.
    /// Kept `private` and defaulted only internally — the public surface
    /// has no optional-path entry point a caller could silently pass `nil`
    /// to and reintroduce the stale read (round-1 review finding).
    ///
    /// Remembered names, colors and symbols, and a folder that is never a
    /// project, are settled in this turn. A name from project files needs the
    /// folder: the last answer applies now and a new one is asked for, and
    /// the old title stays until it comes. Returns that wait.
    private func applySessionAutoNaming(forTabID tabID: UUID, reportedPath: String?) -> Task<Void, Never>? {
        // Search across ALL windows — the `sessions` shim resolves to
        // windows[0] only, so using it here would silently skip sessions in
        // every other window (#0248 trigger bug).
        for window in windows {
            for (index, session) in window.sessions.enumerated() {
                let anchorTab = session.tree.root.firstLeafPane.tabs[0]
                guard anchorTab.id == tabID else { continue }
                guard !anchorTab.isRemote else {
                    dropAutomaticLook(for: session)
                    return nil
                }
                let current = if let reportedPath { anchorTab.localFolder(reported: reportedPath) } else { anchorTab.localFolder }
                guard let folder = current else { return nil }
                applyRememberedColor(to: session, folder: folder)
                let symbolWait = applySessionSymbol(to: session, folder: folder, anchorTabID: tabID)
                scheduleAppearanceSettle(for: session, folder: folder)
                session.dropNameRequest()
                guard !session.titleOverride, session.tree.allPanes.count == 1 else { return symbolWait }
                guard nameNeedsFolder(folder) else {
                    settleAutoTitle(of: session, at: index, folder: folder, names: nil)
                    return symbolWait
                }
                if let kept = localFolders.keptNames(of: folder.path) {
                    settleAutoTitle(of: session, at: index, folder: folder, names: kept, asksForSuggestion: false)
                } else {
                    cancelNameSuggestion(forSessionID: session.id, unlessFor: folder.path)
                }
                return Self.joined([symbolWait, requestAutoTitle(for: session, folder: folder, anchorTabID: tabID)])
            }
        }
        return nil
    }

    /// Whether naming a Session in `folder` depends on its project files.
    private func nameNeedsFolder(_ folder: LocalFolder) -> Bool {
        nameCache.isProjectDirectory(folder.path)
            && !nameCache.hasRememberedName(forPath: folder.path)
            && SettingsPreference.resolvedAutoNameFromFiles(defaults: preferences)
    }

    /// Asks the folder for its names and settles the title with the answer.
    /// A newer report, a rename, a cleared name and closing the Session cancel
    /// the request, which is how an answer for an earlier folder is told
    /// apart: inside the pwd callback libghostty's own folder is still the
    /// previous one, so comparing folders would not do.
    private func requestAutoTitle(for session: SessionRuntime, folder: LocalFolder, anchorTabID: UUID) -> Task<Void, Never> {
        let sessionID = session.id
        let folders = localFolders
        let task = Task { [weak self] in
            let names = await folders.names(of: folder.path)
            guard !Task.isCancelled, let self else { return }
            self.finishAutoTitle(forSessionID: sessionID, anchorTabID: anchorTabID, folder: folder, names: names)
        }
        session.nameRequest = task
        return task
    }

    private func finishAutoTitle(forSessionID sessionID: UUID, anchorTabID: UUID, folder: LocalFolder, names: FolderNames?) {
        guard let (session, index) = sessionAndIndex(id: sessionID) else { return }
        session.nameRequest = nil
        let anchorTab = session.tree.root.firstLeafPane.tabs[0]
        guard anchorTab.id == anchorTabID, !anchorTab.isRemote,
              !session.titleOverride, session.tree.allPanes.count == 1 else { return }
        if let names {
            settleAutoTitle(of: session, at: index, folder: folder, names: names)
        } else if let settled = session.titleFolder, settled != folder.path {
            // The folder it came from named the title, which would be wrong here.
            session.titleFolder = folder.path
            setAutoTitle(String(localized: "Session \(index + 1)"), of: session, folder: folder)
        }
        // No answer in the folder the title is from, or a restored Session's
        // first report: the title stays.
    }

    private func sessionAndIndex(id: UUID) -> (SessionRuntime, Int)? {
        for window in windows {
            if let index = window.sessions.firstIndex(where: { $0.id == id }) { return (window.sessions[index], index) }
        }
        return nil
    }

    /// Names the Session now. `asksForSuggestion` is off for a kept answer,
    /// whose folder may no longer be there to show to the model.
    private func settleAutoTitle(of session: SessionRuntime, at index: Int, folder: LocalFolder, names: FolderNames?, asksForSuggestion: Bool = true) {
        let cwd = folder.path
        var resolved = Self.resolveAutoTitle(
            forCWD: cwd,
            sessionIndex: index,
            cache: nameCache,
            names: names,
            nameFromFiles: SettingsPreference.resolvedAutoNameFromFiles(defaults: preferences)
        )
        if Self.isDefaultSessionTitle(resolved), nameCache.isProjectDirectory(cwd) {
            // Deterministic chain missed — AI fallback (#0231). A
            // memoized suggestion stands in for the default directly;
            // an unknown path kicks off an async request. The settings
            // toggle (#0233) gates the whole AI step, memo included —
            // a memoized AI name is still automatic naming.
            if !SettingsPreference.resolvedAutoNameWithAI(defaults: preferences) {
                cancelNameSuggestion(forSessionID: session.id)
            } else if let memoized = nameSuggestionMemo[cwd] {
                cancelNameSuggestion(forSessionID: session.id)
                if let name = memoized {
                    resolved = name
                }
            } else if asksForSuggestion {
                scheduleNameSuggestion(for: session, folder: folder)
            } else {
                cancelNameSuggestion(forSessionID: session.id, unlessFor: cwd)
            }
        } else {
            cancelNameSuggestion(forSessionID: session.id)
        }
        session.titleFolder = cwd
        setAutoTitle(resolved, of: session, folder: folder)
    }

    private func setAutoTitle(_ title: String, of session: SessionRuntime, folder: LocalFolder) {
        guard title != session.title else { return }
        logger.info("auto-rename session \(session.title, privacy: .public) -> \(title, privacy: .public) for cwd=\(folder.path, privacy: .public)")
        session.title = title
    }

    /// Stops the name, symbol and appearance work running for a Session whose
    /// first Tab is now remote: it was asked for the folder of a local Tab.
    /// What the Session shows stays. Does nothing while the first Tab is local.
    func dropAutomaticLook(for session: SessionRuntime) {
        guard session.tree.root.firstLeafPane.tabs[0].isRemote else { return }
        session.dropFolderRequests()
        cancelNameSuggestion(forSessionID: session.id)
        cancelSymbolSuggestion(forSessionID: session.id)
        cancelAppearanceSettle(forSessionID: session.id)
    }

    /// A folder's remembered color (#0723) on an unpinned, single-Pane,
    /// non-Project Session. Never sets `colorOverride`; a folder with no
    /// record leaves the color as it is.
    private func applyRememberedColor(to session: SessionRuntime, folder: LocalFolder) {
        guard session.tree.allPanes.count == 1,
              session.projectID == nil,
              !session.colorOverride,
              nameCache.isProjectDirectory(folder.path),
              let index = nameCache.rememberedColorIndex(forPath: folder.path),
              index != session.colorIndex else { return }
        session.colorIndex = index
    }

    /// Unlike color, a symbol has a "none" state, so leaving a remembered
    /// folder returns an unpinned Session to the dot, as the name does.
    /// A remembered symbol outranks the AI symbol (#0725).
    /// Returns the wait for the folder when the AI symbol depends on it.
    private func applySessionSymbol(to session: SessionRuntime, folder: LocalFolder, anchorTabID: UUID) -> Task<Void, Never>? {
        session.dropSymbolRequest()
        guard session.tree.allPanes.count == 1,
              session.projectID == nil,
              !session.symbolOverride else {
            cancelSymbolSuggestion(forSessionID: session.id)
            return nil
        }
        let remembered = nameCache.isProjectDirectory(folder.path) ? nameCache.rememberedSymbolName(forPath: folder.path) : nil
        let target: String?
        var wait: Task<Void, Never>?
        if let remembered {
            cancelSymbolSuggestion(forSessionID: session.id)
            target = remembered
        } else if let picked = session.pickedSymbolName {
            cancelSymbolSuggestion(forSessionID: session.id)
            target = picked
        } else {
            let asked = aiSymbolName(for: session, folder: folder, anchorTabID: anchorTabID)
            target = asked.name
            wait = asked.wait
        }
        if session.sessionSymbolName != target {
            session.sessionSymbolName = target
        }
        return wait
    }

    /// The memoized AI symbol for `folder`, or `nil` while a request runs or
    /// when the feature doesn't apply. Shows the deterministic result (the
    /// dot) first; `applySuggestedSymbol` fills it in later. A folder without
    /// a memoized answer is asked whether it is a project first.
    private func aiSymbolName(for session: SessionRuntime, folder: LocalFolder, anchorTabID: UUID) -> (name: String?, wait: Task<Void, Never>?) {
        let cwd = folder.path
        guard SettingsPreference.resolvedAutoSymbolWithAI(defaults: preferences),
              !SettingsPreference.resolvedAutoAppearanceWithAI(defaults: preferences),
              symbolSuggester != nil,
              nameCache.isProjectDirectory(cwd),
              session.declinedAISymbolCWD != cwd else {
            cancelSymbolSuggestion(forSessionID: session.id)
            return (nil, nil)
        }
        if let memoized = symbolSuggestionMemo[cwd] {
            cancelSymbolSuggestion(forSessionID: session.id)
            return (memoized?.systemName, nil)
        }
        if let inflight = symbolSuggestionTasks[session.id] {
            if inflight.path == cwd { return (nil, nil) }
            cancelSymbolSuggestion(forSessionID: session.id)
        }
        let sessionID = session.id
        let folders = localFolders
        let task = Task { [weak self] in
            let names = await folders.names(of: cwd)
            guard !Task.isCancelled, let self else { return }
            self.finishSymbolRequest(forSessionID: sessionID, anchorTabID: anchorTabID, folder: folder, names: names)
        }
        session.symbolRequest = task
        return (nil, task)
    }

    /// `applySuggestedSymbol` checks everything again before the symbol is
    /// shown; this only keeps the model from being asked for nothing.
    private func finishSymbolRequest(forSessionID sessionID: UUID, anchorTabID: UUID, folder: LocalFolder, names: FolderNames?) {
        guard let (session, _) = sessionAndIndex(id: sessionID) else { return }
        session.symbolRequest = nil
        let anchorTab = session.tree.root.firstLeafPane.tabs[0]
        guard let names, names.hasProjectSignal,
              anchorTab.id == anchorTabID, !anchorTab.isRemote,
              session.tree.allPanes.count == 1, session.projectID == nil,
              !session.symbolOverride, session.pickedSymbolName == nil,
              session.declinedAISymbolCWD != folder.path else { return }
        scheduleSymbolSuggestion(for: session, folder: folder, ruleID: names.ruleID)
    }

    private func cancelSymbolSuggestion(forSessionID sessionID: UUID) {
        guard let inflight = symbolSuggestionTasks[sessionID] else { return }
        inflight.task.cancel()
        symbolSuggestionTasks[sessionID] = nil
    }

    private func scheduleSymbolSuggestion(for session: SessionRuntime, folder: LocalFolder, ruleID: String?) {
        guard let suggester = symbolSuggester else { return }
        let cwd = folder.path
        if let inflight = symbolSuggestionTasks[session.id] {
            if inflight.path == cwd { return }
            inflight.task.cancel()
            symbolSuggestionTasks[session.id] = nil
        }
        let sessionID = session.id
        let task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let raw = await suggester.suggestSymbol(forPath: cwd)
            guard let self, !Task.isCancelled else { return }
            self.symbolSuggestionTasks[sessionID] = nil
            let accepted = SessionSymbolConfidence.accept(raw, ruleID: ruleID)
            if self.symbolSuggestionMemo.count >= Self.nameSuggestionMemoCap {
                self.symbolSuggestionMemo.removeAll(keepingCapacity: true)
            }
            self.symbolSuggestionMemo.updateValue(accepted, forKey: cwd)
            guard let accepted else { return }
            self.applySuggestedSymbol(accepted, toSessionID: sessionID, for: folder)
        }
        symbolSuggestionTasks[sessionID] = (path: cwd, task: task)
    }

    /// Applies only if nothing moved on since the request. Never writes
    /// `nameCache` and never sets `symbolOverride`: an AI symbol has the
    /// standing of an AI name.
    private func applySuggestedSymbol(_ symbol: ProjectSymbol, toSessionID sessionID: UUID, for folder: LocalFolder) {
        let cwd = folder.path
        for window in windows {
            guard let session = window.sessions.first(where: { $0.id == sessionID }) else { continue }
            guard session.tree.allPanes.count == 1,
                  session.projectID == nil,
                  !session.symbolOverride,
                  session.anchorLocalFolder == folder,
                  nameCache.rememberedSymbolName(forPath: cwd) == nil,
                  session.declinedAISymbolCWD != cwd,
                  SettingsPreference.resolvedAutoSymbolWithAI(defaults: preferences) else { return }
            guard session.sessionSymbolName != symbol.systemName else { return }
            logger.info("AI symbol \(symbol.rawValue, privacy: .public) for cwd=\(cwd, privacy: .public)")
            session.sessionSymbolName = symbol.systemName
            return
        }
    }

    /// The per-Window hooks both wiring sites (`init`, `openWindowRuntime`)
    /// install, so the two can't drift.
    private func installWindowHooks(on window: WindowRuntime) {
        window.reminderCancelHandler = { [weak self] sessionID in
            self?.cancelReminderState(sessionID: sessionID, keepSystemRequest: false)
        }
        window.reminderTimeContext = { [weak self] in
            guard let scheduler = self?.reminderScheduler else { return (Date(), .current) }
            return (scheduler.now, scheduler.calendar)
        }
        window.tabsClosingHandler = { [weak self, weak window] ids in
            self?.cancelAIWork(forClosingTabIDs: ids)
            self?.noteClosingRemoteTabs(ids, withSession: window?.isClosingSessions == true)
            self?.pasteRequests.forget(tabIDs: ids)
            for id in ids {
                self?.remoteEndsInFlight[id] = nil
                self?.remoteClosesInFlight.removeValue(forKey: id)?.drop()
            }
            self?.movePromptEntries(offClosing: ids)
        }
        window.tabsClosedHandler = { [weak self] session in
            self?.dropAutomaticLook(for: session)
        }
        window.remoteEndHandler = { [weak self, weak window] request in
            self?.confirmRemoteEnd(request, in: window)
        }
        window.remoteCloseHandler = { [weak self] tabID in
            self?.closeRemoteTabForUser(tabID)
        }
        window.remoteCloseConfirmHandler = { [weak self] request in
            self?.confirmRemoteClose(request)
        }
        window.closeSeveralHandler = { [weak self, weak window] list in
            guard let self, let window else { return false }
            return closeSeveralForUser(list, in: window)
        }
        window.closeSeveralAnswerHandler = { [weak self, weak window] request, answer in
            guard let self, let window else { return }
            answerCloseSeveral(request, answer, in: window)
        }
        window.remoteCloseEffect = { [weak self] tab in self?.closeEffect(of: tab) ?? .disconnects }
        window.takeOverHandler = { [weak self] request in
            self?.confirmTakeOver(request)
        }
        window.sessionClosingHandler = { [weak self] id in
            if let session = self?.sessionAndIndex(id: id)?.0 {
                session.dropFolderRequests()
                self?.stopFollowingArrangement(of: session)
            }
            self?.cancelNameSuggestion(forSessionID: id)
            self?.cancelSymbolSuggestion(forSessionID: id)
            self?.cancelAppearanceSettle(forSessionID: id)
            self?.appearanceLastLog[id] = nil
            self?.sessionRecency.remove(id)
        }
        window.selectionChangedHandler = { [weak self] window, previous in
            self?.noteSessionsShown(in: window, after: previous)
        }
        window.detachesProject = { [weak self] session in self?.canDetach(session) ?? false }
        window.selectionThemeHandler = { [weak self] window in
            self?.applySelectionTheme(for: window)
        }
        // Focus that moves without a visit marks nothing in a window the
        // user isn't looking at, nor while another app is active: an agent
        // may have closed the selected Session.
        window.passiveFocusHandler = { [weak self] window in
            guard let self, self.isBattyActiveProvider(), self.userIsLooking(at: window, battyActive: true) else { return }
            window.markActiveTabSeen()
        }
        window.becameVisibleHandler = { [weak self] window in
            self?.noteUserLooked(at: window)
        }
        window.tabSignalWirer = { [weak self] tab in self?.wireTerminalSignals(for: tab) }
        window.remoteViewsGate = { [weak self] in self?.remoteViewsGateOpen ?? false }
        installSessionPromotionHooks(on: window)
    }

    private func cancelAIWork(forClosingTabIDs tabIDs: Set<UUID>) {
        for tabID in tabIDs {
            cancelTabNameSuggestion(forTabID: tabID)
            folderTitleTasks.removeValue(forKey: tabID)?.cancel()
        }
    }

    /// Cancels without removing, so `summarizationTaskForTesting(entryID:)`
    /// keeps answering "was one scheduled"; the next
    /// `scheduleSummarization` prunes the handle.
    private func cancelSummarizations(forEntryIDs entryIDs: Set<UUID>) {
        for entryID in entryIDs {
            summarizationTasks[entryID]?.cancel()
        }
    }

    /// Keeps a request for the folder at `path`, when one is given.
    private func cancelNameSuggestion(forSessionID sessionID: UUID, unlessFor path: String? = nil) {
        guard let inflight = nameSuggestionTasks[sessionID], path == nil || inflight.path != path else { return }
        inflight.task.cancel()
        nameSuggestionTasks[sessionID] = nil
    }

    /// Kicks off the async AI naming request for `folder`. The deterministic
    /// title has already settled synchronously; the suggestion applies later
    /// only if nothing superseded it (see `applySuggestedName`). The result —
    /// including "no name" — is memoized so repeat visits don't re-prompt.
    private func scheduleNameSuggestion(for session: SessionRuntime, folder: LocalFolder) {
        guard let suggester = nameSuggester else { return }
        let cwd = folder.path
        if let inflight = nameSuggestionTasks[session.id] {
            if inflight.path == cwd { return }
            inflight.task.cancel()
            nameSuggestionTasks[session.id] = nil
        }
        let sessionID = session.id
        let task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let raw = await suggester.suggestName(forPath: cwd)
            guard let self, !Task.isCancelled else { return }
            self.nameSuggestionTasks[sessionID] = nil
            let name = raw.flatMap(SessionNameSuggestion.sanitize)
            if self.nameSuggestionMemo.count >= Self.nameSuggestionMemoCap {
                self.nameSuggestionMemo.removeAll(keepingCapacity: true)
            }
            self.nameSuggestionMemo.updateValue(name, forKey: cwd)
            guard let name else { return }
            self.applySuggestedName(name, toSessionID: sessionID, for: folder)
        }
        nameSuggestionTasks[sessionID] = (path: cwd, task: task)
    }

    /// Applies an AI suggestion only if the world hasn't moved on since the
    /// request was issued: the session still exists, is still single-pane,
    /// the user hasn't renamed it, the anchor cwd is unchanged, and the title
    /// is still the default (no newer resolution superseded the request).
    /// Deliberately never writes `nameCache` and never sets `titleOverride` —
    /// an AI suggestion has the same standing as a rules-derived name: a
    /// later cd re-resolves it and only an explicit user rename is stored.
    private func applySuggestedName(_ name: String, toSessionID sessionID: UUID, for folder: LocalFolder) {
        // Search across ALL windows — the `sessions` shim resolves to
        // windows[0] only, so using it here would silently fail for sessions
        // in other windows (#0248).
        let session = windows.lazy.flatMap(\.sessions).first { $0.id == sessionID }
        guard let session else { return }
        guard !session.titleOverride else { return }
        guard session.tree.allPanes.count == 1 else { return }
        guard session.anchorLocalFolder == folder else { return }
        guard Self.isDefaultSessionTitle(session.title) else { return }
        logger.info("AI auto-name session \(session.title, privacy: .public) -> \(name, privacy: .public) for cwd=\(folder.path, privacy: .public)")
        session.title = name
    }

    /// Pure decision function for the single-pane CWD-driven auto-naming
    /// chain: cache hit > project-name extraction > default `Session N`.
    /// The default is the only branch that resets a title when the shell
    /// walks *out* of a project directory (`#0213`). Caller is responsible
    /// for the single-pane and `titleOverride` gates, and for resolving
    /// `nameFromFiles` from settings (#0233) — no `UserDefaults` reads here.
    /// Cache hits stay live with `nameFromFiles` off: they record explicit
    /// user renames, not automatic naming. `names` is what the folder's
    /// project files say, or nil when they weren't asked.
    static func resolveAutoTitle(
        forCWD cwd: String,
        sessionIndex: Int,
        cache: SessionNameCache,
        names: FolderNames?,
        nameFromFiles: Bool = true
    ) -> String {
        let defaultTitle = String(localized: "Session \(sessionIndex + 1)")
        guard cache.isProjectDirectory(cwd) else { return defaultTitle }
        if let cachedName = cache.lookup(path: cwd) {
            return cachedName
        }
        if nameFromFiles, let derivedName = names?.projectName {
            return derivedName
        }
        return defaultTitle
    }

    public static func isDefaultSessionTitle(_ title: String) -> Bool {
        title.wholeMatch(of: defaultSessionTitlePattern) != nil
    }

    private static let defaultSessionTitlePattern: Regex<Substring> = {
        // swiftlint:disable:next force_try
        try! Regex(#"^Session \d+$"#)
    }()

    // MARK: - Tab-level CWD-driven auto-naming (#0260)

    /// Pins (or with an empty or nil title, unpins) a Tab's title, the same
    /// writes the Tab chip's inline rename makes.
    public func renameTab(_ tab: TabRuntime, to title: String?) {
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = (trimmed?.isEmpty ?? true) ? nil : trimmed
        let changed = tab.titleOverride != value
        tab.commitRename(value)
        guard changed else { return }
        updateTabAutoName(for: tab)
    }

    /// Auto-names a single Tab's chip from its working directory, using the
    /// same on-device suggester and per-cwd memo as session auto-naming
    /// (`handleWorkingDirectoryChange(forTabID:)` above). Runs for every
    /// tab in every pane — unlike session naming there is no multi-pane
    /// ambiguity to dodge (#0213): each tab has its own cwd, so each tab
    /// gets its own suggestion. The sidebar pane row (#0259) shows this
    /// same value for a pane's first tab; see `SessionSidebarView.PaneRow`.
    ///
    /// Never overwrites `tab.titleOverride` — an explicit rename pins the
    /// chip until the user resets it, mirroring the session pin.
    ///
    /// On-demand path only: resolves the cwd from the live
    /// `terminal.workingDirectory`/`configuration.workingDirectory`. Do
    /// **not** call this from the pwd delegate callback — see
    /// ``handleWorkingDirectoryChange(forTabID:)``'s doc comment for why;
    /// the callback path goes through
    /// ``applyReportedWorkingDirectory(_:to:)`` instead (#0436).
    ///
    /// Returns the wait for the folder the title comes from, if any. Only
    /// tests await it.
    @discardableResult
    public func updateTabAutoName(for tab: TabRuntime) -> Task<Void, Never>? {
        applyTabAutoNaming(for: tab, reportedPath: nil)
    }

    /// Shared core of ``updateTabAutoName(for:)`` and
    /// ``applyReportedWorkingDirectory(_:to:)``. See
    /// ``applySessionAutoNaming(forTabID:reportedPath:)`` for why this stays
    /// `private` with an internally-defaulted override rather than exposing
    /// an optional-path parameter publicly.
    private func applyTabAutoNaming(for tab: TabRuntime, reportedPath: String?) -> Task<Void, Never>? {
        let current = if let reportedPath { tab.localFolder(reported: reportedPath) } else { tab.localFolder }
        let wait = current.flatMap { requestFolderTitle(for: tab, folder: $0) }
        applyTabSuggestion(to: tab, folder: current)
        return wait
    }

    private func applyTabSuggestion(to tab: TabRuntime, folder current: LocalFolder?) {
        guard tab.titleOverride == nil else {
            cancelTabNameSuggestion(forTabID: tab.id)
            return
        }
        guard SettingsPreference.resolvedAutoNameWithAI(defaults: preferences) else {
            cancelTabNameSuggestion(forTabID: tab.id)
            return
        }
        guard let folder = current, nameCache.isProjectDirectory(folder.path) else {
            cancelTabNameSuggestion(forTabID: tab.id)
            if tab.aiSuggestedName != nil {
                tab.aiSuggestedName = nil
            }
            return
        }
        if let memoized = nameSuggestionMemo[folder.path] {
            cancelTabNameSuggestion(forTabID: tab.id)
            if tab.aiSuggestedName != memoized {
                tab.aiSuggestedName = memoized
            }
            return
        }
        // Not memoized yet — clear any name left over from a prior cwd so
        // the chip falls through to the deterministic chain (project name /
        // prettified path) while the request is in flight, exactly as
        // session naming lets the deterministic title stand until the AI
        // fallback resolves.
        if tab.aiSuggestedName != nil {
            tab.aiSuggestedName = nil
        }
        scheduleTabNameSuggestion(for: tab, folder: folder)
    }

    // MARK: - Tab titles from a folder

    /// Asks `folder` for the name the Tab's title ends on, when nothing more
    /// specific names the Tab. The Tab keeps the title it had until the
    /// answer comes or the wait is over, then shows the project name or the
    /// folder's own.
    private func requestFolderTitle(for tab: TabRuntime, folder: LocalFolder) -> Task<Void, Never>? {
        let tabID = tab.id
        folderTitleTasks.removeValue(forKey: tabID)?.cancel()
        let path = folder.path
        guard TabTitleFormatter.needsFolderTitle(tab), path != "~", path != NSHomeDirectory() else {
            // The question that would have replaced the borrowed title is gone.
            if tab.folderTitle?.isFromPreviousFolder == true { tab.setFolderTitle(nil) }
            return nil
        }
        if let kept = localFolders.keptNames(of: path) {
            tab.setFolderTitle(FolderTitle(folder: path, text: kept.projectName))
        } else if let before = tab.folderTitle {
            if before.folder != path {
                let shown = before.text ?? TabTitleFormatter.prettifyPath(before.folder)
                tab.setFolderTitle(FolderTitle(folder: path, text: shown, isFromPreviousFolder: true))
            }
        } else {
            tab.setFolderTitle(FolderTitle(folder: path, text: nil))
        }
        let folders = localFolders
        let task = Task { [weak self, weak tab] in
            let names = await folders.names(of: path)
            guard !Task.isCancelled else { return }
            self?.folderTitleTasks[tabID] = nil
            guard let tab, let waiting = tab.folderTitle, waiting.folder == path else { return }
            if let names {
                tab.setFolderTitle(FolderTitle(folder: path, text: names.projectName))
            } else if waiting.isFromPreviousFolder {
                tab.setFolderTitle(FolderTitle(folder: path, text: nil))
            }
        }
        folderTitleTasks[tabID] = task
        return task
    }

    /// Asks once for every local Tab whose title depends on a folder nobody
    /// has asked about: after a restore, and for Tabs no view has shown yet.
    private func requestMissingFolderTitles() {
        for tab in windows.flatMap(\.sessions).flatMap({ $0.tree.allPanes }).filter({ $0.kind == .terminal }).flatMap(\.tabs) {
            guard let folder = tab.localFolder, tab.folderTitle?.folder != folder.path else { continue }
            _ = requestFolderTitle(for: tab, folder: folder)
        }
    }

    /// For a reply that lists titles: returns when each Tab's title is the
    /// final one, after the time one folder gets at most.
    func settleFolderTitles() async {
        requestMissingFolderTitles()
        for task in Array(folderTitleTasks.values) { await task.value }
    }

    private func cancelTabNameSuggestion(forTabID tabID: UUID) {
        guard let inflight = tabNameSuggestionTasks[tabID] else { return }
        inflight.task.cancel()
        tabNameSuggestionTasks[tabID] = nil
    }

    private func scheduleTabNameSuggestion(for tab: TabRuntime, folder: LocalFolder) {
        guard let suggester = nameSuggester else { return }
        let cwd = folder.path
        let tabID = tab.id
        if let inflight = tabNameSuggestionTasks[tabID] {
            if inflight.path == cwd { return }
            inflight.task.cancel()
            tabNameSuggestionTasks[tabID] = nil
        }
        let task = Task { [weak self, weak tab] in
            guard !Task.isCancelled else { return }
            let raw = await suggester.suggestName(forPath: cwd)
            guard let self, !Task.isCancelled else { return }
            self.tabNameSuggestionTasks[tabID] = nil
            let name = raw.flatMap(SessionNameSuggestion.sanitize)
            if self.nameSuggestionMemo.count >= Self.nameSuggestionMemoCap {
                self.nameSuggestionMemo.removeAll(keepingCapacity: true)
            }
            self.nameSuggestionMemo.updateValue(name, forKey: cwd)
            guard let name, let tab else { return }
            self.applySuggestedTabName(name, tab: tab, for: folder)
        }
        tabNameSuggestionTasks[tabID] = (path: cwd, task: task)
    }

    /// Applies an AI suggestion only if the tab hasn't moved on since the
    /// request was issued: the tab hasn't closed (its terminal view was not
    /// released), no user rename landed, and the cwd is unchanged.
    /// Never writes `titleOverride` — same standing as session naming, a
    /// later `cd` re-resolves it.
    private func applySuggestedTabName(_ name: String, tab: TabRuntime, for folder: LocalFolder) {
        guard !TerminalHostStore.shared.isReleased(tabID: tab.id) else { return }
        guard tab.titleOverride == nil else { return }
        guard tab.localFolder == folder else { return }
        tab.aiSuggestedName = name
    }

    // MARK: - Private helpers

    /// Returns the `WindowRuntime` that owns the session with `sessionID`,
    /// searching across all registered windows. Used by the action shims that
    /// route operations by session ID (rename, remove, clear, duplicate) so
    /// they always target the correct window rather than defaulting to windows[0].
    func windowOwning(sessionID: UUID) -> WindowRuntime? {
        windows.first { $0.sessions.contains(where: { $0.id == sessionID }) }
    }

    /// Resolves a `SessionRuntime` by id across all windows. Used to route
    /// a tab-scoped event (e.g. a clipboard-read confirmation) up to its
    /// owning Session, whose id is already known once `TabRuntime.attachContext(paneID:sessionID:)`
    /// has run (#0281).
    public func session(id sessionID: UUID) -> SessionRuntime? {
        windows.flatMap(\.sessions).first { $0.id == sessionID }
    }

    private enum BellRoute {
        case recorded(BellFeedEntry)
        case collapsed(BellFeedEntry)
        case dropped(NotifyReply.DropReason)
    }

    /// The three real-tab bell paths call this once per bell, after their
    /// `TabRuntime` delta bookkeeping and entry construction. The result
    /// names the Bell Feed row, or why there is none; only `notify` reads it.
    @discardableResult
    private func routeRealTabBell(
        _ entry: BellFeedEntry,
        in window: WindowRuntime,
        at location: WindowRuntime.BellLocation,
        trigger: BellTriggerKind,
        battyActive: Bool,
        playSound: Bool = true,
        banner: Bool = true,
        byTime: Bool = false
    ) -> BellRoute {
        // An entry is dropped when its Session is muted or when the notifier
        // would decline the banner. Neither posts a banner, so no
        // notification tap can name a dropped entry
        // (`AppStateStore.notificationTapRoute(for:)`'s lookup). The #0297 decision
        // history and the #0523 capture log still record the bell.
        guard !location.session.notificationsMuted,
              BellNotifier.evaluateShouldPost(isBattyActive: battyActive, entrySeen: entry.seen) else {
            recordDroppedBell(entry, at: location, trigger: trigger, battyActive: battyActive)
            return .dropped(location.session.notificationsMuted ? .muted : .focused)
        }
        let outcome = bellFeed.recordOrCollapse(entry, byTime: byTime)
        if !entry.seen {
            window.propagateUnseenForced(at: location)
        }
        handleBellOutcome(outcome, incoming: entry, at: location, trigger: trigger, playSound: playSound, banner: banner, battyActive: battyActive)
        switch outcome {
        case .recorded(let row): return .recorded(row)
        case .collapsed(let row): return .collapsed(row)
        }
    }

    private func recordDroppedBell(
        _ entry: BellFeedEntry,
        at location: WindowRuntime.BellLocation,
        trigger: BellTriggerKind,
        battyActive: Bool
    ) {
        let decision = makeBellDecisionRecord(for: entry, at: location, trigger: trigger, battyActive: battyActive)
        bellDecisionHistory.record(decision)
        if isBellCaptureEnabled {
            captureBellEvent(entry: entry, at: location, decision: decision, collapsed: false, summarization: .notApplicableNotRecorded, feedRecorded: false)
        }
    }

    /// Shared tail of the three record paths: posts or collapses, schedules the
    /// summary, then hands the capture log (#0523) one snapshot taken from the
    /// same decision record the history just received.
    ///
    /// Ordering: the summarization `Task` is main-actor isolated and cannot
    /// start until this synchronous method returns, so the `event` record is
    /// always enqueued before any `summary` record for the same entry.
    private func handleBellOutcome(
        _ outcome: BellFeedStore.RecordOutcome,
        incoming entry: BellFeedEntry,
        at location: WindowRuntime.BellLocation,
        trigger: BellTriggerKind,
        playSound: Bool = true,
        banner: Bool = true,
        battyActive: Bool
    ) {
        let capturing = isBellCaptureEnabled
        switch outcome {
        case .recorded:
            let decision = postNotification(for: entry, at: location, trigger: trigger, playSound: playSound, banner: banner, battyActive: battyActive)
            let summarization = scheduleSummarization(
                for: entry,
                trigger: trigger,
                tabTitle: location.tab.terminalTitle,
                sessionTitle: location.session.title,
                capturing: capturing
            )
            if capturing {
                captureBellEvent(entry: entry, at: location, decision: decision, collapsed: false, summarization: summarization, feedRecorded: true)
            }
        case .collapsed(let surviving):
            let decision = recordCollapsedNotificationDecision(for: entry, at: location, trigger: trigger, battyActive: battyActive)
            if capturing {
                captureBellEvent(entry: surviving, at: location, decision: decision, collapsed: true, summarization: .notApplicableCollapsed, feedRecorded: true)
            }
        }
    }

    /// #0297's single choke point: every real-tab bell path (BEL, OSC
    /// 9/777, CLI `notify`) — `recordBell`, `recordDesktopNotification`,
    /// `recordCLINotification` — calls this exactly once per entry, so
    /// capturing the decision here before the early-return suppression
    /// gates covers all three trigger kinds and every gate (nil notifier,
    /// session mute, the notifications setting, `BellNotifier`'s
    /// frontmost-and-seen check) with one `BellDecisionHistory` record.
    /// `recordFootprintWarning` (#0290's system entry) never calls this
    /// method — it posts via `BellNotifier.postWithoutTab` directly —
    /// so a system entry can never masquerade as a real-bell decision here.
    /// `routeRealTabBell` already drops a muted Session's bells before this
    /// runs (via `recordDroppedBell`), so the mute guard below is defensive.
    ///
    /// Capture is unconditional (no Settings toggle — see
    /// `BellDecisionHistory`'s type doc comment for why) and unconditionally
    /// cheap: two reads of the Tab's process (`foregroundPID`/`foregroundTTYName`), a
    /// `UserDefaults` read, and a couple of
    /// linear scans over a Session's Panes/Tabs, all triggered by a bell —
    /// a human-scale, discrete event, not a hot path — so paying this cost
    /// every time, including on the nil-notifier/muted-session cases below
    /// that return early, is negligible.
    @discardableResult
    private func postNotification(
        for entry: BellFeedEntry,
        at location: WindowRuntime.BellLocation,
        trigger: BellTriggerKind,
        playSound: Bool = true,
        banner: Bool = true,
        battyActive: Bool
    ) -> BellDecisionRecord {
        var decision = makeBellDecisionRecord(for: entry, at: location, trigger: trigger, battyActive: battyActive)
        if !banner, decision.outcome == .submitted {
            decision = makeBellDecisionRecord(for: entry, at: location, trigger: trigger, battyActive: battyActive, forcedOutcome: .suppressed(.groupedAtLaunch))
        }
        bellDecisionHistory.record(decision)

        guard banner, let notifier else { return decision }
        guard !location.session.notificationsMuted else { return decision }
        postedBannerIDs.insert(entry.id)
        notifier.post(for: entry, banner: bellBannerText(for: entry, at: location), playSound: playSound)
        return decision
    }

    /// The banner that ``recordMissedAlerts(_:forTabID:banner:)`` left out.
    func postOwnBanner(for entry: BellFeedEntry) {
        guard let notifier, let location = window(holdingTab: entry.tabID)?.locate(tabID: entry.tabID),
              !location.session.notificationsMuted else { return }
        postedBannerIDs.insert(entry.id)
        notifier.post(for: entry, banner: bellBannerText(for: entry, at: location), playSound: true)
    }

    /// One banner for several rows. A click opens `newest`, and it leaves
    /// Notification Center with the last of them.
    func postMissedSummary(of entries: [BellFeedEntry], newest: BellFeedEntry) {
        guard let notifier else { return }
        let rows = Set(entries.map(\.id))
        let own = postedBannerIDs.intersection(rows)
        if !own.isEmpty {
            postedBannerIDs.subtract(own)
            notifier.withdraw(entryIDs: Array(own))
        }
        // The same id again replaces the banner.
        let id = missedSummary?.id ?? UUID()
        missedSummary = (id, rows)
        notifier.postMissedSummary(Self.missedAlertsMessage(tabCount: Set(entries.map(\.tabID)).count), newest: newest, id: id)
    }

    /// For a permission prompt whose terminal has no Tab here.
    func postBannerWithoutTab(for entry: BellFeedEntry, title: String) {
        guard let notifier, let message = entry.message else { return }
        postedBannerIDs.insert(entry.id)
        notifier.postWithoutTab(title: title, body: message, identifier: entry.id.uuidString)
    }

    /// One banner for several permission prompts. It leaves Notification Center
    /// with the last of them.
    func postPromptSummary(of entries: [BellFeedEntry], newest: BellFeedEntry, body: String, id: UUID) {
        guard let notifier else { return }
        promptSummaries[id] = Set(entries.map(\.id))
        notifier.postMissedSummary(body, newest: newest, id: id)
    }

    /// Takes back the banners of rows the user has dealt with, so Notification
    /// Center holds only what still waits. No call to macOS for a row without
    /// one: this runs on every click in a terminal. None during a quit that
    /// keeps the terminals: closing the last Window clears its rows too, but
    /// what rang still waits, and a click finds its Tab after the relaunch.
    /// `evenIfForgotten` asks macOS also for rows that aren't known to have one.
    func withdrawBanners(forEntryIDs ids: Set<UUID>, evenIfForgotten: Bool = false) {
        guard hostQuit.state == .running else { return }
        if let (id, rows) = missedSummary {
            let waiting = rows.subtracting(ids)
            missedSummary = waiting.isEmpty ? nil : (id, waiting)
            if waiting.isEmpty { notifier?.withdraw(entryIDs: [id]) }
        }
        for (id, rows) in promptSummaries where !rows.isDisjoint(with: ids) {
            let waiting = rows.subtracting(ids)
            promptSummaries[id] = waiting.isEmpty ? nil : waiting
            if waiting.isEmpty { notifier?.withdraw(entryIDs: [id]) }
        }
        let posted = evenIfForgotten ? ids : postedBannerIDs.intersection(ids)
        guard !posted.isEmpty else { return }
        postedBannerIDs.subtract(posted)
        notifier?.withdraw(entryIDs: Array(posted))
    }

    /// The banner `postNotification` posts and the capture log records. The
    /// foreground program is looked up only for a bell with no message.
    func bellBannerText(for entry: BellFeedEntry, at location: WindowRuntime.BellLocation) -> BellBannerText {
        let panes = location.session.tree.allPanes
        let paneIndex = (panes.firstIndex { $0.id == location.pane.id } ?? 0) + 1
        let tabIndex = (location.pane.tabs.firstIndex { $0.id == location.tab.id } ?? 0) + 1
        var program: String?
        if entry.message?.isEmpty ?? true {
            if let running = location.tab.runningCommandDisplayName, !running.isEmpty {
                program = running
            } else if let pid = location.tab.foregroundPID,
                      let name = processIdentity(pid).name, !name.isEmpty {
                program = name
            }
        }
        var banner = BellText.banner(
            sessionTitle: location.session.title,
            paneIndex: paneIndex,
            paneCount: panes.count,
            tabLabel: Self.tabLabel(for: location.tab, tabIndex: tabIndex),
            message: entry.message,
            source: entry.source,
            foregroundProgram: program)
        // Cleaning would change the names in Batty's own sentence.
        if entry.prompt != nil, let message = entry.message { banner.body = message }
        return banner
    }

    /// Override → terminal title → "Tab N" fallback, shared by the real
    /// notification content (`postNotification`) and the #0297 decision
    /// record (`makeBellDecisionRecord`) so the two can never disagree
    /// about what a Tab is called.
    static func tabLabel(for tab: TabRuntime, tabIndex: Int) -> String {
        if let override = tab.titleOverride, !override.isEmpty {
            return override
        }
        if !tab.terminalTitle.isEmpty {
            return tab.terminalTitle
        }
        return String(localized: "Tab \(tabIndex)")
    }

    /// Builds the #0297 decision record handed to `bellDecisionHistory
    /// .record(_:)`. `sessionTitle`/`tabLabel`/`message` are truncated to
    /// `BellDecisionFormat.maxFieldLength` here, not just at format time —
    /// see `BellDecisionFormat.truncateForRetention`'s doc comment for why
    /// storing more than that per field is dead weight the ring buffer
    /// would otherwise carry ×`BellDecisionHistory.capacity`, for the
    /// process lifetime, with nothing bounding an OSC 9/777 or CLI
    /// `notify` body upstream.
    /// `forcedOutcome`: #0298's collapsed-repeat path (`postNotification`'s
    /// caller passes `.suppressed(.collapsedIntoUnread)` or `…IntoRead` here rather than
    /// letting this method compute the gate outcome as usual) — a collapsed
    /// repeat never reaches `notifier.post`, so the notifier/mute/settings
    /// gates below were never evaluated for it and reporting their verdict
    /// as this record's outcome would misrepresent what happened. The gate
    /// *facts* (`notifierPresent`, `sessionMuted`, etc.) are still captured
    /// normally either way — only `outcome` is overridden.
    private func makeBellDecisionRecord(
        for entry: BellFeedEntry,
        at location: WindowRuntime.BellLocation,
        trigger: BellTriggerKind,
        battyActive: Bool,
        forcedOutcome: BellDecisionRecord.Outcome? = nil
    ) -> BellDecisionRecord {
        let tabIndex = (location.pane.tabs.firstIndex { $0.id == location.tab.id } ?? 0) + 1
        let systemNotificationsEnabled = SettingsPreference.resolvedSystemNotifications(defaults: preferences)
        let notifierPresent = notifier != nil
        let sessionMuted = location.session.notificationsMuted
        let window = windows.first { $0.id.value == entry.windowID }
        // hasMessage reads the untruncated entry.message so an
        // all-whitespace-past-maxLength message can't flip empty; a real
        // message truncated to maxLength (>= 1) is never empty either way.
        let hasMessage = entry.message?.isEmpty == false
        return BellDecisionRecord(
            trigger: trigger,
            entryID: entry.id,
            windowID: entry.windowID,
            sessionID: entry.sessionID,
            paneID: entry.paneID,
            tabID: entry.tabID,
            bellTimestamp: entry.timestamp,
            sessionTitle: BellDecisionFormat.truncateForRetention(location.session.title),
            tabLabel: BellDecisionFormat.truncateForRetention(Self.tabLabel(for: location.tab, tabIndex: tabIndex)),
            hasMessage: hasMessage,
            message: entry.message.map { BellDecisionFormat.truncateForRetention($0) },
            battyActive: battyActive,
            windowVisible: window?.isWindowVisible ?? false,
            windowInUse: window.map { isWindowInUse($0, battyActive: battyActive) } ?? false,
            entrySeenAtCreation: entry.seen,
            notifierPresent: notifierPresent,
            sessionMuted: sessionMuted,
            systemNotificationsEnabled: systemNotificationsEnabled,
            foregroundPid: location.tab.foregroundPID,
            ttyName: location.tab.foregroundTTYName,
            outcome: forcedOutcome ?? BellDecisionRecord.outcome(
                notifierPresent: notifierPresent,
                sessionMuted: sessionMuted,
                systemNotificationsEnabled: systemNotificationsEnabled,
                battyActive: battyActive,
                entrySeenAtCreation: entry.seen
            )
        )
    }

    /// #0298: called instead of `postNotification` when `entry` collapsed
    /// into an existing `BellFeedEntry` rather than becoming its own
    /// row (`BellFeedStore.recordOrCollapse`'s `.collapsed` case). Still
    /// records a #0297 decision — `outcome=suppressed:collapsedIntoUnread`,
    /// or `suppressed:collapsedIntoRead` for a read one — so the export accounts for every bell, including ones that never
    /// reached the notifier gates at all, but deliberately never calls
    /// `notifier.post`: the entire point of collapsing is to not re-post a
    /// system notification for a repeat the user hasn't acknowledged yet.
    private func recordCollapsedNotificationDecision(
        for entry: BellFeedEntry,
        at location: WindowRuntime.BellLocation,
        trigger: BellTriggerKind,
        battyActive: Bool
    ) -> BellDecisionRecord {
        let decision = makeBellDecisionRecord(for: entry, at: location, trigger: trigger, battyActive: battyActive, forcedOutcome: .suppressed(entry.seen ? .collapsedIntoRead : .collapsedIntoUnread))
        bellDecisionHistory.record(decision)
        return decision
    }

    /// Kicks off async AI summarization for a newly-recorded bell entry.
    /// The entry appears in the feed immediately with today's fallback text;
    /// the summary is written back when the model responds. A nil summarizer,
    /// disabled toggle, or model error leaves the entry unchanged.
    ///
    /// The scheduled `Task` is kept in `summarizationTasks`, keyed by entry
    /// id, so it can be cancelled when its row leaves the Feed
    /// (`cancelSummarizations(forEntryIDs:)`; the capture record then reads
    /// `cancelled`), and so tests can await the real completion signal
    /// (`docs/async-test-seams.md` §4, "returned/exposed Task") instead of
    /// polling with `Task.yield()`. A summarizer that's nil or a toggle
    /// that's off means no `Task` is ever created, which is exactly the
    /// "skipped" signal those tests need — nothing to await, not a
    /// fabricated empty wait.
    ///
    /// Entries are pruned here, before adding the new one, for every id no
    /// longer present in `bellFeed.entries` — `BellFeedStore` already caps
    /// how many entries it retains, so this bounds the dictionary the same
    /// way instead of growing it for the life of the app. This is
    /// deliberately not a `defer` inside the `Task` itself: a `Task` that
    /// removed its own entry on completion would make "was one scheduled"
    /// indistinguishable from "already finished" for any caller that looks
    /// the entry up after the `Task` ended. Pruning by
    /// feed membership instead can never remove the entry this call is
    /// about to add — it was just recorded into `bellFeed` by the caller.
    private func scheduleSummarization(
        for entry: BellFeedEntry,
        trigger: BellTriggerKind,
        tabTitle: String,
        sessionTitle: String,
        capturing: Bool
    ) -> BellCaptureSummarization {
        guard let summarizer = notificationSummarizer else { return .skippedNoSummarizer }
        guard SettingsPreference.resolvedSummarizeNotificationsWithAI(defaults: preferences) else { return .skippedDisabled }
        if let skip = Self.summarizationSkipReason(for: entry) { return skip }
        let entryID = entry.id
        let message = entry.message
        let tabTitleCopy = tabTitle
        let sessionTitleCopy = sessionTitle
        let writer = capturing ? bellCaptureWriter : nil
        let generation = writer?.generation
        let task = Task { [weak self] in
            let start = ContinuousClock.now
            let result = await summarizer.summarize(
                message: message,
                tabTitle: tabTitleCopy.isEmpty ? nil : tabTitleCopy,
                sessionTitle: sessionTitleCopy.isEmpty ? nil : sessionTitleCopy
            )
            let elapsed = start.duration(to: .now)
            let elapsedSeconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
            let cancelled = Task.isCancelled
            let sanitized = cancelled ? nil : result.rawReply.flatMap(NotificationSummary.sanitize)
            if let self, let sanitized {
                self.bellFeed.updateSummary(sanitized, forEntryID: entryID)
            }
            if let writer {
                let rowText = self?.bellFeed.entries.first(where: { $0.id == entryID })?.displayText
                writer.enqueue(Self.makeCaptureSummary(
                    entryID: entryID,
                    result: result,
                    cancelled: cancelled,
                    sanitized: sanitized,
                    elapsedSeconds: elapsedSeconds,
                    feedRowText: rowText
                ), generation: generation)
            }
        }
        let liveIDs = Set(bellFeed.entries.map(\.id))
        summarizationTasks = summarizationTasks.filter { liveIDs.contains($0.key) }
        summarizationTasks[entryID] = task
        return .scheduled
    }

    /// Only program notifications with text are summarized. A row with no
    /// message gives the model nothing but titles and its own instructions,
    /// so any reply is invented; `batty notify` text was written on purpose.
    static func summarizationSkipReason(for entry: BellFeedEntry) -> BellCaptureSummarization? {
        if entry.source == .cli { return .skippedAuthoredText }
        guard let message = entry.message,
              !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .skippedNoMessage
        }
        return nil
    }

    /// Test-only. The summarization `Task` `scheduleSummarization` started
    /// for `entryID`, if it started one at all. `nil` means a nil summarizer,
    /// a disabled toggle, or a row `summarizationSkipReason(for:)` skips made
    /// `scheduleSummarization` return before ever creating a `Task` — a
    /// synchronous "was this skipped" answer, not "not found yet". A plain read accessor rather than an awaited helper: the
    /// bounded await belongs in the test target, on the shared `ResumeOnce`
    /// (`BattyKit/Tests/BattyKitTests/ResumeOnce.swift`), not duplicated here
    /// in production source.
    func summarizationTaskForTesting(entryID: UUID) -> Task<Void, Never>? {
        summarizationTasks[entryID]
    }
}
