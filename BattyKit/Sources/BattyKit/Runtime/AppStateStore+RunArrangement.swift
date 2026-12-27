// AppStateStore+RunArrangement.swift

import BelfryProtocol
import Foundation
import GatewayProtocol
import Observation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "AppStateStore+RunArrangement")

/// What is followed of a Session that shows a running Project.
@MainActor
final class RunArrangementWatch {
    let run: SessionRun
    /// What the user's next change is measured from. The names are those of the last change of a
    /// Pane or a Tab, so a new name goes along with the next one.
    var shown: ShownArrangement
    /// The server's, when `shown` was measured.
    var home: String?
    /// Runs from a change until nothing changes any more.
    var look: Task<Void, Never>?

    init(run: SessionRun, shown: ShownArrangement, home: String?) {
        (self.run, self.shown, self.home) = (run, shown, home)
    }
}

/// Saves what the user changes in the Panes and Tabs of a running Project on its server (#1134).
/// Behind `FeatureFlags.projectRuns`: without it no Session is followed and `arrangementSender` is
/// never made.
///
/// A Session is followed with `withObservationTracking`, outside any view. A change only starts the
/// looks, and those write nothing that is observed.
extension AppStateStore {
    static let arrangementLookInterval: Duration = .seconds(1)

    func makeArrangementSender() -> RunArrangementSender {
        RunArrangementSender(
            ask: { [weak self] call in await self?.askAboutRuns(call) ?? .failure(.helperNotConnected) },
            rights: { [weak self] run in self?.arrangementRights(run) ?? RunArrangementRights(isPaired: false) })
    }

    private func arrangementRights(_ run: SessionRun) -> RunArrangementRights {
        let snapshot = remoteTerminalRegistry.snapshots[run.pin]
        var rights = RunArrangementRights(isPaired: featureFlags.projectRuns && listedEndStillApplies(pin: run.pin))
        guard let access = snapshot?.access, let keyHash = access.deviceKeyHash else { return rights }
        rights.permissions = access.permissions
        let mine = RunRestoreCheck.Rights(keyHash: keyHash, permissions: access.permissions)
        let listed = snapshot?.terminals ?? []
        let running = listed.filter { $0.state == .running && $0.labels[ProjectRuns.runLabel] == run.runID }
        // One that was just made here isn't in the list yet, and is this Mac's.
        let ids = Set(listed.map(\.id))
        let isListOld = windows.flatMap(\.sessions).contains { session in
            session.run == run && runTabs(of: session).contains { $0.remote?.terminalID.map { !ids.contains($0) } == true }
        }
        if !running.isEmpty, !isListOld { rights.controllable = Set(running.filter(mine.mayControl).map(\.id)) }
        return rights
    }

    /// Follows `session` from what it shows now, which its user didn't change: after an attach, a
    /// Start Again, or a relaunch.
    func followArrangement(of session: SessionRuntime) {
        guard featureFlags.projectRuns, let run = session.run, session.runPlace != nil else { return stopFollowingArrangement(of: session) }
        if arrangementWatches[session.id]?.run == run { return noteArrangementShown(session) }
        stopFollowingArrangement(of: session)
        let home = arrangementHome(of: session)
        guard let shown = shownArrangement(of: session, home: home) else { return }
        let watch = RunArrangementWatch(run: run, shown: shown, home: home)
        arrangementWatches[session.id] = watch
        follow(session, watch)
    }

    /// After Batty itself changed the Tabs of a followed `session`: that isn't the user's change.
    /// Take the user's own first (`takeArrangement`).
    func noteArrangementShown(_ session: SessionRuntime) {
        guard let watch = followed(session), var now = shownArrangement(of: session, home: watch.home) else { return }
        for slot in Set(now.slots).intersection(watch.shown.slots) { now.titles[slot] = watch.shown.titles[slot] }
        watch.shown = now
    }

    /// Hands over what the user changed in `session` since the last look, without waiting for more.
    func takeArrangement(of session: SessionRuntime, atQuit: Bool = false) {
        // The Tabs that close now are the End's. `setEnding` comes back for the rest, but not once
        // Batty quits. Nothing is asked about a run that was ended from here.
        guard let watch = followed(session), !session.isEndingRun || atQuit, session.endedRunID != watch.run.runID, let now = shownArrangement(of: session, home: watch.home) else { return }
        // Also when there turns out to be nothing to write: the room of a closed Pane would hide
        // the next change of a size.
        if now.root != watch.shown.root {
            arrangementSender.add(RunArrangementChange(from: watch.shown, to: now), for: watch.run)
            watch.shown = now
        }
        // A folder that can be measured only now wasn't changed.
        let home = arrangementHome(of: session)
        if home != watch.home, let measured = shownArrangement(of: session, home: home) {
            watch.home = home
            watch.shown.root = measured.root
        }
    }

    func stopFollowingArrangement(of session: SessionRuntime) {
        arrangementWatches.removeValue(forKey: session.id)?.look?.cancel()
    }

    /// The watch of `session`, if it still shows that run.
    private func followed(_ session: SessionRuntime) -> RunArrangementWatch? {
        guard let watch = arrangementWatches[session.id] else { return nil }
        guard watch.run == session.run else {
            stopFollowingArrangement(of: session)
            return nil
        }
        return watch
    }

    private func shownArrangement(of session: SessionRuntime, home: String?) -> ShownArrangement? {
        guard let place = session.runPlace else { return nil }
        return ShownArrangement(tree: session.tree, pin: place.pin, folder: place.folder, home: home)
    }

    private func arrangementHome(of session: SessionRuntime) -> String? {
        SessionTerminalHome.serverHome(of: runTabs(of: session))
    }

    // MARK: - The looks

    private func follow(_ session: SessionRuntime, _ watch: RunArrangementWatch) {
        withObservationTracking {
            _ = shownArrangement(of: session, home: watch.home)
        } onChange: { [weak self, weak session, weak watch] in
            guard let self, let session, let watch else { return }
            arrangementChanges(of: session, watch)
        }
    }

    /// Before the new value is stored, so it only starts a task.
    nonisolated private func arrangementChanges(of session: SessionRuntime, _ watch: RunArrangementWatch) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { startLooking(at: session, watch) }
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated { self.startLooking(at: session, watch) } }
        }
    }

    /// Once a second until two looks are the same, so that a drag is one change.
    private func startLooking(at session: SessionRuntime, _ watch: RunArrangementWatch) {
        guard watch.look == nil, arrangementWatches[session.id] === watch else { return }
        let clock = arrangementClock
        watch.look = Task { [weak self, weak session, weak watch] in
            @MainActor func now() -> ShownArrangement? {
                guard !Task.isCancelled, let self, let session, let watch, arrangementWatches[session.id] === watch else { return nil }
                return shownArrangement(of: session, home: watch.home)
            }
            guard var last = now() else { return }
            while true {
                await clock.sleep(for: Self.arrangementLookInterval)
                guard let next = now() else { return }
                if next.root == last.root { break }
                last = next
            }
            guard let self, let session, let watch else { return }
            watch.look = nil
            takeArrangement(of: session)
            if arrangementWatches[session.id] === watch { follow(session, watch) }
        }
    }

    // MARK: - Quit and relaunch

    /// Before the layout is written for the last time. Nothing waits for a server: what has no answer
    /// yet is in the layout.
    func takeLastArrangementsBeforeQuit() {
        for session in windows.flatMap(\.sessions) where arrangementWatches[session.id] != nil { takeArrangement(of: session, atQuit: true) }
    }

    /// What waits for the server of `run`, for the layout file.
    func unsentArrangement(of run: SessionRun) -> String? {
        featureFlags.projectRuns ? arrangementSender.keptText(for: run) : nil
    }

    /// Right after a launch, before any server has answered: what waited at the quit waits again, and
    /// the user's changes are measured from what came back. So a Pane that didn't isn't taken for closed.
    func restoreArrangements(in restored: [WindowRuntime], from layout: HostLayoutSnapshot) {
        guard featureFlags.projectRuns else { return }
        for session in restored.flatMap(\.sessions) {
            guard let run = session.run else { continue }
            if let text = layout.projectRuns?[session.id.uuidString]?.unsent {
                if let changes = KeptArrangementChanges.read(text) {
                    arrangementSender.restore(changes, for: run)
                } else {
                    logger.error("arrangement: what waited for run \(run.runID, privacy: .public) can't be read; it is dropped")
                }
            }
            // Its Tabs or views come back only at another launch.
            if heldRemoteLayout?.holds(sessionID: session.id) != true { followArrangement(of: session) }
        }
    }

    // MARK: - The end

    /// Before the Tabs `ids` go with their whole Sessions. The write goes on without them.
    func takeLastArrangements(closing ids: Set<UUID>) {
        for session in windows.flatMap(\.sessions) where arrangementWatches[session.id] != nil && session.tree.allPanes.flatMap(\.tabs).allSatisfy({ ids.contains($0.id) }) {
            takeArrangement(of: session)
        }
    }

    /// The server has no such run any more.
    func dropArrangementChanges(ofRunAt key: ProjectRunKey) {
        guard featureFlags.projectRuns else { return }
        arrangementSender.drop(key)
    }
}
