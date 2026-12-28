// HostRestore.swift

import AppKit
import BattyXPCCore
import Foundation
import HostProtocol
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "HostRestore")

/// Matches the restored layout against what the helper holds (#0696, U4).
/// Pure. A running program ends only because the user asked for it, so every
/// running Terminal Session is claimed, and one that no Tab has gets a place.
nonisolated enum HostRestorePlanner {
    /// A helper Terminal Session the layout doesn't list, going back to the
    /// Pane its `clientMetadata` names, or to its Session when that Pane is
    /// gone.
    struct Placement: Sendable, Equatable {
        enum Destination: Sendable, Equatable {
            case pane(UUID)
            case session(UUID)
        }

        var terminal: HostSessionInfo
        var destination: Destination
    }

    /// Terminal Sessions whose Session is gone too, oldest first. `id` is nil
    /// for those that don't say which Session they were in.
    struct RecoveredSession: Sendable, Equatable {
        var id: UUID?
        var terminals: [HostSessionInfo]
    }

    struct Plan: Sendable, Equatable {
        /// One per restored Tab.
        var outcomes: [UUID: HostTerminalBridge.RestoreOutcome]
        var placements: [Placement]
        var recovered: [RecoveredSession]
        /// Sent in `restoreComplete`: everything running, here or attached to
        /// another client, plus the exited ones a restored Tab shows.
        var claimed: [UUID]
    }

    /// `restoredPaneIDs` are terminal Panes only. `knownTabIDs` are Tabs that
    /// exist or were just closed, besides the restored ones.
    static func plan(
        restoredTabIDs: [UUID],
        restoredPaneIDs: Set<UUID>,
        restoredSessionIDs: Set<UUID> = [],
        knownTabIDs: Set<UUID> = [],
        sessions: [HostSessionInfo]
    ) -> Plan {
        let byID = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var outcomes: [UUID: HostTerminalBridge.RestoreOutcome] = [:]
        var claimed: [UUID] = []
        for id in restoredTabIDs {
            switch byID[id]?.state {
            case .running:
                outcomes[id] = .attach
                claimed.append(id)
            case .exited(let status):
                outcomes[id] = .exited(status: status)
                claimed.append(id)
            case .closing, nil:
                outcomes[id] = .fresh
            }
        }
        let restored = Set(restoredTabIDs)
        var placements: [Placement] = []
        var recovered: [RecoveredSession] = []
        for info in sessions.sorted(by: { $0.createdAt < $1.createdAt }) where !restored.contains(info.id) && info.state == .running {
            claimed.append(info.id)
            guard !info.attached, !knownTabIDs.contains(info.id) else { continue }
            let old = HostClientPlacement.decode(info.clientMetadata)
            if let paneID = old?.paneID, restoredPaneIDs.contains(paneID) {
                placements.append(Placement(terminal: info, destination: .pane(paneID)))
            } else if let sessionID = old?.sessionID, restoredSessionIDs.contains(sessionID) {
                placements.append(Placement(terminal: info, destination: .session(sessionID)))
            } else if let index = recovered.firstIndex(where: { $0.id == old?.sessionID }) {
                recovered[index].terminals.append(info)
            } else {
                recovered.append(RecoveredSession(id: old?.sessionID, terminals: [info]))
            }
        }
        return Plan(outcomes: outcomes, placements: placements, recovered: recovered, claimed: claimed)
    }
}

/// Runs the launch restore pass: asks the helper what it holds, tells each
/// restored Tab whether to attach, show an exit or start fresh, shows the
/// running Terminal Sessions the layout missed, then sends `restoreComplete`.
/// Everything happens on the main actor after the helper's reply (event
/// origin), never from a view update.
@MainActor
final class HostRestoreCoordinator {
    private var bridges: [UUID: HostTerminalBridge] = [:]
    private var tabOrder: [UUID] = []
    private(set) var hasRun = false
    private var client: HostClient?

    /// How many Tabs that aren't shown attach at the same time. Each answer can
    /// bring 2 MB.
    static let listenLimit = 2
    private var toListen: [HostTerminalBridge] = []
    /// The terminals that rang while Batty was closed.
    private var haveMissedAlerts: Set<UUID> = []
    private var listensUnderWay = 0
    private var listenCounts = (tabs: 0, failed: 0)
    private var listenBegan: Duration?
    private let clock: any SchedulingClock

    init(clock: any SchedulingClock = SystemClock()) {
        self.clock = clock
    }

    /// The factory for snapshot Tabs: each gets a `.restore` bridge that this
    /// coordinator resolves.
    func makeTab(_ tab: HostLayoutSnapshot.Tab, sessionTheme: ThemePair? = nil, factory: HostBridgeFactory) -> TabRuntime {
        let runtime = TabRuntime(id: tab.id, titleOverride: tab.titleOverride, workingDirectory: tab.workingDirectory, sessionThemeOverride: sessionTheme, hostBridgeFactory: factory)
        track(runtime)
        return runtime
    }

    func track(_ tab: TabRuntime) {
        guard let bridge = tab.hostBridge, bridge.mode == .restore else { return }
        bridges[tab.id] = bridge
        tabOrder.append(tab.id)
    }

    var pendingTabIDs: [UUID] {
        tabOrder.filter { bridges[$0] != nil }
    }

    /// `layoutWasDamaged`: the launch read of the layout failed or lost
    /// something, which the Bell Feed says once. So it does for terminals in
    /// `endedRecord`, which were ended without the user's asking.
    func run(client: HostClient, store: AppStateStore, layoutWasDamaged: Bool, endedRecord: HostEndedRecord? = nil) {
        guard !hasRun else { return }
        hasRun = true
        self.client = client
        client.listSessions { [weak self] list in
            let ended = endedRecord?.take() ?? []
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.apply(list, client: client, store: store, layoutWasDamaged: layoutWasDamaged)
                    store.recordEndedTerminals(ended)
                }
            }
        }
        guard let endedRecord else { return }
        // A later connection can be to a helper that has just had to end some.
        client.observeStatus { [weak store] status in
            guard case .connected = status else { return }
            let ended = endedRecord.take()
            guard !ended.isEmpty else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { store?.recordEndedTerminals(ended) }
            }
        }
    }

    /// `list` is nil when the helper couldn't be asked: every restored Tab
    /// starts fresh (falling back to an in-process PTY if the helper stays
    /// unreachable) and nothing is reported, so nothing in the helper is
    /// reaped.
    func apply(_ list: [HostSessionInfo]?, client: HostClient, store: AppStateStore, layoutWasDamaged: Bool = false) {
        let pending = bridges
        bridges.removeAll()
        let order = tabOrder
        tabOrder.removeAll()
        self.client = client
        // Before any bridge attaches or starts a shell.
        Self.tellCommands(list, store: store)
        guard let list else {
            logger.notice("restore: helper unavailable; \(order.count, privacy: .public) restored tabs start fresh")
            for id in order { pending[id]?.resolveRestore(.fresh, isAnswered: false) }
            if layoutWasDamaged { store.recordLayoutProblem(recoveredCount: 0) }
            return
        }
        // From the live store, not the layout: a Pane this build didn't build
        // can't take a terminal, and a Tab opened since isn't an orphan.
        let live = store.windows.flatMap(\.sessions)
        let panes = live.flatMap { $0.tree.allPanes }
        let plan = HostRestorePlanner.plan(
            restoredTabIDs: order,
            restoredPaneIDs: Set(panes.filter { $0.kind == .terminal }.map(\.id)),
            restoredSessionIDs: Set(live.map(\.id)),
            knownTabIDs: Set(panes.flatMap(\.tabs).map(\.id)),
            sessions: list
        )
        for id in order {
            pending[id]?.resolveRestore(plan.outcomes[id] ?? .fresh)
        }
        // One that isn't running, or has its size already, is passed over later.
        toListen = order.compactMap { pending[$0] }
        let shown = store.windows.first.map { show(plan, client: client, store: store, window: $0) } ?? 0
        // Their layout normally gives them a size any moment, and with it their
        // connection. The last place is for a Window that never gets one.
        let onScreen = Self.tabsOnScreen(store)
        toListen = toListen.filter { !onScreen.contains($0.tabID) } + toListen.filter { onScreen.contains($0.tabID) }
        let attached = plan.outcomes.values.filter { $0 == .attach }.count
        let exited = plan.outcomes.values.filter { if case .exited = $0 { true } else { false } }.count
        logger.info("restore: tabs=\(order.count, privacy: .public) attach=\(attached, privacy: .public) exited=\(exited, privacy: .public) fresh=\(order.count - attached - exited, privacy: .public) recovered=\(shown, privacy: .public) helperSessions=\(list.count, privacy: .public)")
        client.send(.restoreComplete(claimed: plan.claimed))
        haveMissedAlerts = Set(list.lazy.filter { $0.missedAlerts != nil }.map(\.id))
        // A Tab that starts afresh won't tell what the closing terminal before it said.
        let asked = toListen.map(\.tabID).filter { plan.outcomes[$0] != .fresh }
        store.expectMissedAlerts(fromHelper: haveMissedAlerts.intersection(asked))
        if layoutWasDamaged { store.recordLayoutProblem(recoveredCount: shown) }
        listenBegan = clock.uptime
        listenNext()
    }

    private static func tabsOnScreen(_ store: AppStateStore) -> Set<UUID> {
        let panes = store.windows.compactMap(\.selectedSession).flatMap { $0.tree.visiblePanes }
        return Set(panes.compactMap(\.activeTabID))
    }

    /// Lets the restored Tabs that nobody has looked at listen for alerts.
    private func listenNext() {
        while listensUnderWay < Self.listenLimit, !toListen.isEmpty {
            let bridge = toListen.removeFirst()
            let starts = bridge.startListening(hasMissedAlerts: haveMissedAlerts.contains(bridge.tabID)) { [weak self] listens in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.listenAnswered(listens) } }
            }
            guard starts else { continue }
            listensUnderWay += 1
            listenCounts.tabs += 1
        }
        guard listensUnderWay == 0, let began = listenBegan, listenCounts.tabs > 0 else { return }
        listenBegan = nil
        logger.info("restore: listening tabs=\(self.listenCounts.tabs, privacy: .public) failed=\(self.listenCounts.failed, privacy: .public) ms=\(Int((self.clock.uptime - began) / .milliseconds(1)), privacy: .public)")
    }

    private func listenAnswered(_ listens: Bool) {
        listensUnderWay -= 1
        if !listens { listenCounts.failed += 1 }
        listenNext()
    }

    /// Tells each Tab whose command only the helper knows about what it said.
    /// No list: a command said to run before may have ended since.
    private static func tellCommands(_ list: [HostSessionInfo]?, store: AppStateStore) {
        let byID = Dictionary((list ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for tab in store.windows.flatMap(\.sessions).flatMap({ $0.tree.allPanes }).flatMap(\.tabs) where tab.commandRun.asksHelper {
            if let list {
                tab.commandRun.helperAnswered(byID[tab.id], others: Set(list.lazy.filter { $0.id != tab.id && $0.state == .running }.map(\.pid)))
            } else {
                tab.commandRun.helperDidNotAnswer()
            }
        }
    }

    /// Asks the helper again, for a command in a Tab that isn't attached.
    /// Returns once it has answered, or after `limit` on `clock`; a later
    /// answer still counts. Attaches and starts nothing.
    func refreshCommands(store: AppStateStore, limit: Duration, clock: any SchedulingClock) async {
        guard let client else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let once = HostOnce()
            let timer = Task { @MainActor [weak store] in
                await clock.sleep(for: limit)
                guard once.claim() else { return }
                if let store { Self.tellCommands(nil, store: store) }
                continuation.resume()
            }
            client.listSessions { [weak store] list in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        if let store { Self.tellCommands(list, store: store) }
                        if once.claim() { continuation.resume() }
                        timer.cancel()
                    }
                }
            }
        }
    }

    /// Gives every placed and recovered terminal a Tab without changing any
    /// selection. Returns how many. Every Tab made here must end up in a
    /// Pane: one that is dropped closes its bridge, which ends the program.
    private func show(_ plan: HostRestorePlanner.Plan, client: HostClient, store: AppStateStore, window: WindowRuntime) -> Int {
        let sessions = store.windows.flatMap(\.sessions)
        var recovered = plan.recovered
        var count = 0
        func makeTab(_ terminal: HostSessionInfo) -> TabRuntime {
            let tab = TabRuntime(id: terminal.id, workingDirectory: terminal.cwd, hostBridgeFactory: .restoring(client))
            tab.startupCommandRecord = .unsure
            if let bridge = tab.hostBridge { toListen.append(bridge) }
            count += 1
            return tab
        }
        for placement in plan.placements {
            let pane: PaneRuntime? = switch placement.destination {
            case .pane(let id):
                sessions.lazy.flatMap { $0.tree.allPanes }.first { $0.id == id }
            case .session(let id):
                sessions.first { $0.id == id }.flatMap { session in
                    let terminals = session.tree.allPanes.filter { $0.kind == .terminal }
                    return terminals.first { !$0.isHidden } ?? terminals.first
                }
            }
            guard let pane else {
                // Its Session has only view Panes.
                recovered.append(HostRestorePlanner.RecoveredSession(id: nil, terminals: [placement.terminal]))
                continue
            }
            let tab = makeTab(placement.terminal)
            pane.adoptRestoredTab(tab)
            tab.hostBridge?.resolveRestore(.attach)
        }
        for session in recovered {
            let tabs = session.terminals.map(makeTab)
            // Programs inside still have the old ids in their environment.
            let paneID = session.terminals.lazy.compactMap { HostClientPlacement.decode($0.clientMetadata)?.paneID }.first
            let live = store.windows.flatMap(\.sessions)
            let isPaneIDFree = !live.contains { $0.tree.allPanes.contains { $0.id == paneID } }
            let isSessionIDFree = !live.contains { $0.id == session.id }
            window.adoptRecoveredSession(
                id: isSessionIDFree ? session.id ?? UUID() : UUID(),
                paneID: isPaneIDFree ? paneID ?? UUID() : UUID(),
                tabs: tabs,
                folder: session.terminals.lazy.compactMap(\.cwd).first
            )
            for tab in tabs { tab.hostBridge?.resolveRestore(.attach) }
        }
        return count
    }
}

/// Keeps the layout snapshot current while the gate is on (a timer, plus
/// final writes at quit and when the last Window closes), and reads it at
/// launch. While Keep terminals running is off nothing here reads or writes the
/// file; turning it off takes the unread texts out (`forgetUnread()`).
@MainActor
final class HostSessionPersistence {
    static let shared = HostSessionPersistence(
        file: userFile,
        gate: { SettingsPreference.hostTerminalsEnabled(defaults: .standard) }
    )

    private static var userFile: HostLayoutFile? {
        UITestDriver.layoutFileOverride().map { HostLayoutFile(url: $0) } ?? .standard()
    }

    static let interval: TimeInterval = 2

    private let file: HostLayoutFile?
    private let gate: @MainActor () -> Bool
    private var lastWritten: Data?
    private var timer: Timer?
    /// The launch read failed or lost something, so what is in the file isn't
    /// all in the restored layout.
    private(set) var launchReadWasDamaged = false
    private var oldFileIsSafe = false
    /// Set by the final write at quit or last-Window close, so the teardown
    /// that follows never overwrites the layout being restored.
    private(set) var isFrozen = false

    init(file: HostLayoutFile?, gate: @escaping @MainActor () -> Bool) {
        self.file = file
        self.gate = gate
    }

    /// The snapshot to rebuild at launch, or nil (gate off, none saved,
    /// unreadable, or empty).
    static func launchSnapshot(file: HostLayoutFile? = userFile, gateOn: Bool) -> HostLayoutSnapshot? {
        guard gateOn, let snapshot = file?.read(), !snapshot.isEmpty else { return nil }
        return snapshot
    }

    /// ``launchSnapshot(file:gateOn:)`` for the app's own launch: also
    /// remembers whether the read lost anything.
    func loadForLaunch(gateOn: Bool) -> HostLayoutSnapshot? {
        guard gateOn, let file else { return nil }
        let loaded = file.load()
        launchReadWasDamaged = !loaded.isClean
        guard case .loaded(let snapshot, _) = loaded, !snapshot.isEmpty else { return nil }
        return snapshot
    }

    /// Before the first change to the file: a layout that couldn't be read in
    /// full is renamed, never overwritten or removed. Both the launch read and
    /// the file now count, since a read error may have passed while the launch
    /// still ran without that layout. False when the rename failed; the next
    /// tick tries again.
    private func makeOldFileSafe(_ file: HostLayoutFile) -> Bool {
        if oldFileIsSafe { return true }
        let now = file.load()
        if now != .missing, launchReadWasDamaged || !now.isClean {
            do {
                try file.setAside()
            } catch {
                logger.error("layout snapshot can't be set aside, so nothing is saved: \(error.localizedDescription, privacy: .public)")
                return false
            }
        }
        oldFileIsSafe = true
        return true
    }

    func startPersisting(store: AppStateStore) {
        guard timer == nil, gate() else { return }
        let timer = Timer(timeInterval: Self.interval, repeats: true) { [weak self, weak store] _ in
            MainActor.assumeIsolated {
                guard let self, let store else { return }
                _ = self.persist(store: store)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Writes when the layout changed. An empty layout (every Session closed)
    /// removes the file, so the next launch starts as usual. Returns whether
    /// the file changed.
    @discardableResult
    func persist(store: AppStateStore) -> Bool {
        guard !isFrozen, gate(), let file else { return false }
        let snapshot = HostLayoutSnapshot.capture(windows: store.windows, frame: { store.nsWindow(for: $0)?.frame }, held: store.heldRemoteLayout, unsent: store.unsentArrangement(of:))
        if snapshot.isEmpty {
            guard lastWritten != Data(), makeOldFileSafe(file) else { return false }
            file.remove()
            lastWritten = Data()
            return true
        }
        let data: Data
        do {
            data = try snapshot.encoded()
        } catch {
            logger.error("layout snapshot can't be encoded: \(String(describing: error), privacy: .public)")
            return false
        }
        guard data != lastWritten, makeOldFileSafe(file) else { return false }
        do {
            try file.write(data)
            lastWritten = data
            return true
        } catch {
            logger.error("layout snapshot write failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// The user turned Keep terminals running off. The file stays as it is from
    /// now on, so no unread text may stay in it. A damaged file isn't touched.
    func forgetUnread() {
        guard !isFrozen, let file, case .loaded(var snapshot, losses: 0) = file.load(), snapshot.unread != nil else { return }
        snapshot.unread = nil
        do {
            let data = try snapshot.encoded()
            try file.write(data)
            lastWritten = data
        } catch {
            logger.error("unread texts can't be taken out of the layout snapshot: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Cmd-Q, File › Restart, and the last Window closing: one last write,
    /// then no more.
    func writeFinal(store: AppStateStore) {
        guard !isFrozen else { return }
        for tab in store.remoteTabs() { tab.remoteBridge?.noteAlertsHeard() }
        store.takeLastArrangementsBeforeQuit()
        persist(store: store)
        if gate() { isFrozen = true }
        timer?.invalidate()
        timer = nil
    }

    /// Undoes `writeFinal` when the quit it was for didn't happen.
    func resume(store: AppStateStore) {
        isFrozen = false
        startPersisting(store: store)
    }
}

extension PaneRuntime {
    /// A Terminal Session the restore pass found for this Pane. Added at the
    /// end without changing the active Tab.
    func adoptRestoredTab(_ tab: TabRuntime) {
        guard kind == .terminal, !tabs.contains(where: { $0.id == tab.id }) else { return }
        tabs.append(tab)
        if let sessionID {
            tab.attachContext(paneID: id, sessionID: sessionID)
        }
        tree?.terminalWirer?(tab)
    }
}

/// File › Restart (#0696, decision 4): quit the way Cmd-Q does, then open the
/// same app again once this process has exited.
@MainActor
public enum HostRestart {
    private(set) static var isRequested = false

    /// The menu item exists only with Keep terminals running on.
    public static func isAvailable(defaults: UserDefaults) -> Bool {
        SettingsPreference.keepTerminalsRunning(defaults: defaults)
    }

    private static var quitBegan = false

    /// `terminate` either ends the process, or returns after asking
    /// `applicationShouldTerminate` (which calls ``quitRequestReceived()``)
    /// and the quit is pending or cancelled. If it returns without that
    /// call (a modal session refused it), no quit is coming, so the request
    /// is dropped rather than left for a later Cmd-Q to act on.
    ///
    /// Sudden termination is held off first, or `terminate` would end the
    /// process without asking the delegate and nothing would relaunch it.
    ///
    /// The quit is marked preconfirmed, so "Quit Batty?" is skipped (the
    /// terminals keep running); the Project Editor's unsaved-edits question
    /// still runs. A dropped request clears the mark so a later Cmd-Q asks.
    public static func request() {
        request(quitGuard: .shared, preconfirmedQuit: .shared) { NSApp.terminate(nil) }
    }

    static func request(
        quitGuard: HostQuitGuard = .shared,
        preconfirmedQuit: PreconfirmedQuit,
        terminate: () -> Void
    ) {
        logger.notice("restart: requested")
        isRequested = true
        quitBegan = false
        quitGuard.holdForRestart()
        preconfirmedQuit.mark(.restart)
        terminate()
        if !quitBegan {
            isRequested = false
            quitGuard.releaseRestart()
            preconfirmedQuit.clear()
            logger.notice("restart: dropped; the quit was refused before it was asked")
        }
    }

    /// The app delegate's first call in `applicationShouldTerminate`.
    public static func quitRequestReceived() {
        quitBegan = true
    }

    /// The quit was cancelled, so there's no restart either.
    public static func cancel() {
        cancel(quitGuard: .shared)
    }

    static func cancel(quitGuard: HostQuitGuard) {
        if isRequested { logger.notice("restart: cancelled with the quit") }
        isRequested = false
        quitGuard.releaseRestart()
    }

    /// Where the relauncher records its steps: next to the layout snapshot.
    static func outcomeURL(bundleIdentifier: String? = Bundle.main.bundleIdentifier) -> URL? {
        HostLayoutFile.standard(bundleIdentifier: bundleIdentifier)?.url
            .deletingLastPathComponent()
            .appendingPathComponent(HostRelauncher.outcomeFileName)
    }

    /// Called once the quit is certain. Starts the detached waiter only when
    /// Restart asked for it, at most once.
    static func launchRelauncherIfRequested(
        pid: pid_t = ProcessInfo.processInfo.processIdentifier,
        bundleURL: URL = Bundle.main.bundleURL,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        outcomeURL: URL? = HostRestart.outcomeURL(),
        spawn: ([String]) -> Result<pid_t, POSIXError> = HostRelauncher.spawnDetached
    ) {
        guard isRequested else { return }
        isRequested = false
        guard let bundleIdentifier, let outcomeURL else {
            logger.error("restart: no bundle id or Application Support folder; not relaunching")
            return
        }
        try? FileManager.default.createDirectory(at: outcomeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let request = HostRelauncher.Request(
            pid: pid,
            bundlePath: HostRelauncher.relaunchPath(for: bundleURL),
            bundleIdentifier: bundleIdentifier,
            outcomePath: outcomeURL.path
        )
        switch spawn(HostRelauncher.arguments(for: request)) {
        case .success(let child):
            logger.notice("restart: relauncher pid=\(child, privacy: .public) waits for pid=\(pid, privacy: .public), then opens \(request.bundlePath, privacy: .public)")
        case .failure(let error):
            logger.error("restart: couldn't start the relauncher: \(String(cString: strerror(error.code.rawValue)), privacy: .public)")
        }
    }

    /// At launch, with the gate on: logs whether this launch came from a
    /// Restart, or why the last Restart didn't relaunch.
    static func reportPreviousRestart() {
        guard let url = outcomeURL() else { return }
        HostRelauncher.reportPreviousRestart(outcomeURL: url)
    }

    /// The app delegate's one call when a quit is certain (Cmd-Q, Restart,
    /// the last Window, a system quit): detach rather than close, write the
    /// layout once more, hand everything to the socket, then relaunch if
    /// asked.
    public static func prepareForQuit(store: AppStateStore = .shared) {
        HostQuitSequence.shared.quitIsCertain(store: store)
        guard SettingsPreference.hostTerminalsEnabled(defaults: .standard) else {
            if isRequested { logger.notice("restart: dropped; keeping terminals running is off") }
            isRequested = false
            return
        }
        if !HostClient.shared.flushPending() {
            logger.notice("quit: some frames to the helper were not sent")
        }
        launchRelauncherIfRequested()
    }
}
