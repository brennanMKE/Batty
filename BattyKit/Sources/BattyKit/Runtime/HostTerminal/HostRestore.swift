// HostRestore.swift

import AppKit
import BattyXPCCore
import Foundation
import HostProtocol
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "HostRestore")

/// Matches the restored layout against what the helper holds (#0696,
/// decisions 3 and 4, U4). Pure.
nonisolated enum HostRestorePlanner {
    /// A helper Terminal Session the snapshot doesn't list, going back into
    /// the restored Pane its `clientMetadata` names.
    struct Placement: Sendable, Equatable {
        var tabID: UUID
        var paneID: UUID
    }

    struct Plan: Sendable, Equatable {
        /// One per restored Tab.
        var outcomes: [UUID: HostTerminalBridge.RestoreOutcome]
        var placements: [Placement]
        /// Sent in `restoreComplete`; every other helper Terminal Session not
        /// attached to a client is closed after the grace window.
        var claimed: [UUID]
    }

    static func plan(restoredTabIDs: [UUID], restoredPaneIDs: Set<UUID>, sessions: [HostSessionInfo]) -> Plan {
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
        for info in sessions where !restored.contains(info.id) && !info.attached && info.state == .running {
            guard let paneID = HostClientPlacement.decode(info.clientMetadata)?.paneID, restoredPaneIDs.contains(paneID) else { continue }
            placements.append(Placement(tabID: info.id, paneID: paneID))
            claimed.append(info.id)
        }
        return Plan(outcomes: outcomes, placements: placements, claimed: claimed)
    }
}

/// Runs the launch restore pass: asks the helper what it holds, tells each
/// restored Tab whether to attach, show an exit or start fresh, places
/// Terminal Sessions the snapshot missed, then sends `restoreComplete`.
/// Everything happens on the main actor after the helper's reply (event
/// origin), never from a view update.
@MainActor
final class HostRestoreCoordinator {
    private var bridges: [UUID: HostTerminalBridge] = [:]
    private var tabOrder: [UUID] = []
    private(set) var paneIDs: Set<UUID> = []
    private(set) var hasRun = false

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

    func noteRestoredPanes(_ ids: [UUID]) {
        paneIDs.formUnion(ids)
    }

    var pendingTabIDs: [UUID] {
        tabOrder.filter { bridges[$0] != nil }
    }

    func run(client: HostClient, store: AppStateStore) {
        guard !hasRun else { return }
        hasRun = true
        client.listSessions { [weak self] list in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.apply(list, client: client, store: store)
                }
            }
        }
    }

    /// `list` is nil when the helper couldn't be asked: every restored Tab
    /// starts fresh (falling back to an in-process PTY if the helper stays
    /// unreachable) and nothing is reported, so nothing in the helper is
    /// reaped.
    func apply(_ list: [HostSessionInfo]?, client: HostClient, store: AppStateStore) {
        let pending = bridges
        bridges.removeAll()
        let order = tabOrder
        tabOrder.removeAll()
        guard let list else {
            logger.notice("restore: helper unavailable; \(order.count, privacy: .public) restored tabs start fresh")
            for id in order { pending[id]?.resolveRestore(.fresh) }
            return
        }
        let plan = HostRestorePlanner.plan(restoredTabIDs: order, restoredPaneIDs: paneIDs, sessions: list)
        for id in order {
            pending[id]?.resolveRestore(plan.outcomes[id] ?? .fresh)
        }
        for placement in plan.placements {
            guard let pane = store.windows.lazy.flatMap({ $0.sessions }).lazy.flatMap({ $0.tree.allPanes }).first(where: { $0.id == placement.paneID }) else { continue }
            let tab = TabRuntime(id: placement.tabID, hostBridgeFactory: .restoring(client))
            tab.startupCommandRecord = .unsure
            pane.adoptRestoredTab(tab)
            tab.hostBridge?.resolveRestore(.attach)
        }
        let attached = plan.outcomes.values.filter { $0 == .attach }.count
        let exited = plan.outcomes.values.filter { if case .exited = $0 { true } else { false } }.count
        logger.info("restore: tabs=\(order.count, privacy: .public) attach=\(attached, privacy: .public) exited=\(exited, privacy: .public) fresh=\(order.count - attached - exited, privacy: .public) placed=\(plan.placements.count, privacy: .public) helperSessions=\(list.count, privacy: .public)")
        client.send(.restoreComplete(claimed: plan.claimed))
    }
}

/// Keeps the layout snapshot current while the gate is on (a timer, plus
/// final writes at quit and when the last Window closes), and reads it at
/// launch. Nothing here reads or writes the file while Keep terminals
/// running is off.
@MainActor
final class HostSessionPersistence {
    static let shared = HostSessionPersistence(
        file: HostLayoutFile.standard(),
        gate: { SettingsPreference.hostTerminalsEnabled(defaults: .standard) }
    )

    static let interval: TimeInterval = 2

    private let file: HostLayoutFile?
    private let gate: @MainActor () -> Bool
    private var lastWritten: Data?
    private var timer: Timer?
    /// Set by the final write at quit or last-Window close, so the teardown
    /// that follows never overwrites the layout being restored.
    private(set) var isFrozen = false

    init(file: HostLayoutFile?, gate: @escaping @MainActor () -> Bool) {
        self.file = file
        self.gate = gate
    }

    /// The snapshot to rebuild at launch, or nil (gate off, none saved,
    /// unreadable, or empty).
    static func launchSnapshot(file: HostLayoutFile? = .standard(), gateOn: Bool) -> HostLayoutSnapshot? {
        guard gateOn, let snapshot = file?.read(), !snapshot.isEmpty else { return nil }
        return snapshot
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
        let snapshot = HostLayoutSnapshot.capture(windows: store.windows, frame: { store.nsWindow(for: $0)?.frame }, held: store.heldRemoteLayout)
        if snapshot.isEmpty {
            guard lastWritten != Data() else { return false }
            file.remove()
            lastWritten = Data()
            return true
        }
        guard let data = try? snapshot.encoded(), data != lastWritten else { return false }
        do {
            try file.write(data)
            lastWritten = data
            return true
        } catch {
            logger.error("layout snapshot write failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Cmd-Q, File › Restart, and the last Window closing: one last write,
    /// then no more.
    func writeFinal(store: AppStateStore) {
        guard !isFrozen else { return }
        persist(store: store)
        if gate() { isFrozen = true }
        timer?.invalidate()
        timer = nil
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
        HostTerminalLifecycle.markTerminating()
        guard SettingsPreference.hostTerminalsEnabled(defaults: .standard) else {
            if isRequested { logger.notice("restart: dropped; keeping terminals running is off") }
            isRequested = false
            return
        }
        HostSessionPersistence.shared.writeFinal(store: store)
        if !HostClient.shared.flushPending() {
            logger.notice("quit: some frames to the helper were not sent")
        }
        launchRelauncherIfRequested()
    }

    /// The last content Window is closing, which quits Batty (U2): its
    /// Terminal Sessions detach like Cmd-Q and the layout is written first.
    public static func lastWindowWillClose(store: AppStateStore = .shared) {
        guard SettingsPreference.hostTerminalsEnabled(defaults: .standard) else { return }
        HostSessionPersistence.shared.writeFinal(store: store)
        HostTerminalLifecycle.markTerminating()
    }
}
