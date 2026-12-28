// AppStateStore+RunTabs.swift

import BelfryProtocol
import Foundation
import GatewayProtocol
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "AppStateStore+RunTabs")

/// What the Tabs of a Session that shows a running Project do differently.
/// Nothing here ends a terminal; `AppStateStore+ProjectEnd.swift` does.
extension AppStateStore {
    /// The run that a new terminal of `session` on the server `pin` joins.
    static func runToJoin(_ session: SessionRuntime?, pin: String) -> SessionRun? {
        guard let session, let run = session.run, run.pin == pin, run.projectID == session.projectID else { return nil }
        return run
    }

    /// A terminal of a running Project that has an open Session here.
    struct RunMember {
        var session: SessionRuntime
        var terminalID: String
        /// Its place in the run, when known.
        var slot: String?
    }

    /// Where the new terminals of a Session on what runs open. Nil for any
    /// other Session, and while Remote Terminals is off.
    func homeOfRun(_ session: SessionRuntime) -> SessionRemoteHome? {
        guard let place = session.runPlace, remoteTerminalsEnabled else { return nil }
        let saved = session.projectID.flatMap { projectStore.project(id: $0) }.map { effectiveProject($0, for: session) }
        let server = remoteServerDirectory.servers.first { $0.pin == place.pin }
            ?? session.tree.allPanes.lazy.flatMap(\.tabs).compactMap(\.remote?.server).first { $0.pin == place.pin }
            ?? RemoteServerRef(pin: place.pin, savedName: nil)
        var localRoot: String?
        if let saved, case .remote(_, _, let root)? = try? keptProjectOpenTarget(for: saved) { localRoot = root }
        return SessionRemoteHome(server: server, folder: place.folder, localRoot: localRoot)
    }

    /// `terminalID` as a member of a running Project, by its id or by its
    /// labels, never by its place in the saved Project. `labels` are the
    /// `TerminalInfo.placementLabels`: without a Project's a run's label proves
    /// nothing, since a program can copy that. Nil uses the registry's last listing.
    func runMember(_ terminalID: String, pin: String, labels: [String: String]?, among sessions: [SessionRuntime]) -> RunMember? {
        let labels = labels ?? remoteTerminalRegistry.placementLabels(pin: pin, terminalID: terminalID) ?? [:]
        for session in sessions {
            guard let run = session.run, run.pin == pin else { continue }
            let isLabelled = labels[ProjectRuns.runLabel] == run.runID && ProjectRuns.isLabelled(labels, for: run.projectID.uuidString)
            let known = session.runSlots[terminalID] ?? session.tree.allPanes.lazy.flatMap(\.tabs).first {
                $0.runSlot != nil && $0.remote?.terminalID == terminalID && $0.remote?.server.pin == pin
            }?.runSlot
            guard isLabelled || known != nil || session.runClosed?.contains(terminalID) == true else { continue }
            return RunMember(session: session, terminalID: terminalID, slot: known ?? labels[ProjectRuns.slotLabel])
        }
        return nil
    }

    /// Whether a terminal with these `TerminalInfo.placementLabels` is one of a
    /// running Project, also when no Session here shows that. Its Tab asks
    /// first, and takes control from nobody, also not from another program with
    /// this Mac's key (`belfry control`). A program can copy the run's label, but not
    /// the Project's.
    func isLabelledRunMember(_ labels: [String: String]) -> Bool {
        featureFlags.projectRuns && labels[ProjectRuns.runLabel] != nil
            && (labels[ProjectRuns.projectLabel] ?? labels[ProjectRuns.legacyProjectLabel]) != nil
    }

    /// The spec for a terminal that the user opens again. That of a running
    /// Project gets the role that `RunMemberControl` allows, and an observer's
    /// request only watches.
    func reopenSpec(_ server: RemoteServerRef, _ request: RemoteTerminalRequest, isAgreed: Bool, isRunMember: Bool) -> RemoteTabSpec {
        guard isRunMember, let terminalID = request.reopenedTerminalID else {
            var spec = remoteTabSpecFactory(server, request)
            spec.isAgreed = isAgreed
            return spec
        }
        var spec = remoteTabSpecFactory(server, .runMember(terminalID: terminalID))
        spec.watchesRunMember = switch request {
        case .attach(_, let role), .restore(_, let role): role != .controller
        case .create, .projectSlot, .runMember, .runSlot: false
        }
        return spec
    }

    /// The Tabs of `session` on terminals of the running Project that it shows.
    func runTabs(of session: SessionRuntime) -> [TabRuntime] {
        guard let pin = session.run?.pin ?? session.runPlace?.pin else { return [] }
        return session.tree.allPanes.flatMap(\.tabs).filter { tab in
            tab.remote?.server.pin == pin && (session.run == nil || tab.runSlot != nil || tab.remoteBridge?.isRunMember == true)
        }
    }

    /// Whether `session` has a Tab on what runs of its Project, or one that may
    /// be: also while its Tabs of the last launch wait for their servers.
    func showsRunningProject(_ session: SessionRuntime) -> Bool {
        session.showsWhatRuns && !isRunOver(session)
            && (!runTabs(of: session).isEmpty || heldRemoteLayout?.holds(sessionID: session.id) == true)
    }

    /// Whether what `session` shows of a running Project is certainly over:
    /// each of its terminals ended, or the server said so of the Project.
    func isRunOver(_ session: SessionRuntime) -> Bool {
        if let run = session.run, session.endedRunID == run.runID { return true }
        // A Tab that got no terminal says nothing, unless that is why. One whose
        // create had no answer can have a terminal that runs.
        let says = runTabs(of: session).compactMap { tab -> Bool? in
            switch tab.remote?.connection {
            case .live: false
            case .ended, .stopped(.gone): true
            // One that never started says nothing of the others.
            case .stopped(.notStarted): nil
            case .stopped(.createFailed(let error)) where error.meansRunEnded || tab.remote?.projectEnd != nil: true
            case .stopped(.createFailed(let error)): error.leavesOutcomeOpen ? false : nil
            default: tab.remote?.projectEnd != nil
            }
        }
        // The user can have closed all of its Tabs since.
        return says.isEmpty ? session.runEnd != nil : says.allSatisfy(\.self)
    }

    /// Whether closing `session` leaves a running Project that can be attached
    /// again, so the item says Detach Project and not Close. Also while its
    /// server is away.
    func canDetach(_ session: SessionRuntime) -> Bool {
        guard featureFlags.projectRuns, remoteTerminalsEnabled, let run = session.run else { return false }
        return remoteServerDirectory.servers.contains { $0.pin == run.pin } && !isRunOver(session)
    }

    /// The server to end the Project of `session` on, or nil when that isn't
    /// offered. Also while the server is away: it then says so.
    func endProjectServer(_ session: SessionRuntime) -> RemoteServerRef? {
        guard canDetach(session), let run = session.run, heldRemoteLayout?.holds(sessionID: session.id) != true,
              let server = remoteServerDirectory.servers.first(where: { $0.pin == run.pin }) else { return nil }
        return mayEndProjects(on: run.pin) ? server : nil
    }

    /// False when the server is known to let this Mac end no terminal.
    func mayEndProjects(on pin: String) -> Bool {
        guard let access = remoteTerminalRegistry.snapshots[pin]?.access, access.deviceKeyHash != nil else { return true }
        return access.permissions.contains(.controlOwn)
    }

    func canEndProject(_ session: SessionRuntime) -> Bool { endProjectServer(session) != nil }

    static func endProjectTitle(on server: RemoteServerRef) -> String { endProjectTitle(on: server.name) }

    static func endProjectTitle(on server: String) -> String {
        String(localized: "End Project on \(server)\u{2026}", comment: "Menu item that ends all terminals of a Project on a server, after a question; the argument is the server's name")
    }

    /// Closes the Session and ends nothing on the server, which isn't even
    /// asked. The user is asked first when a program runs in one of its Tabs on
    /// this Mac. Call from an event handler.
    func detachProject(sessionID: UUID) {
        guard let window = windowOwning(sessionID: sessionID) else { return }
        logger.notice("detach session \(sessionID, privacy: .public)")
        // The Project can have ended while the menu was open. Still nothing ends there.
        window.requestRemoveSession(id: sessionID, endsRemote: false)
    }

    /// The name of the Project that `session` shows, also when it isn't saved here.
    func runningProjectName(of session: SessionRuntime) -> String {
        guard let id = session.projectID else { return session.title }
        return projectStore.project(id: id)?.name ?? session.projectBase(for: id)?.name ?? session.title
    }

    func mark(_ tab: TabRuntime, as member: RunMember) {
        member.session.runClosed?.remove(member.terminalID)
        tab.runSlot = member.slot
        // Nothing says which saved Tab it is, if any.
        tab.startupCommandRecord = .unsure
    }

    /// Before the Tabs `ids` close. An ended one that the user is done with
    /// gives up its place in the running Project. When the whole Session
    /// closes, or its Project is being ended, nothing is asked or sent, and
    /// every place stays.
    func noteClosingRunTabs(_ ids: Set<UUID>, withSession: Bool) {
        if withSession { takeLastArrangements(closing: ids) }
        for session in windows.flatMap(\.sessions) {
            if !withSession { noteClosedTerminals(ids, in: session) }
            noteClosedElsewhere(ids, for: session)
            guard let run = session.run else { continue }
            for tab in session.tree.allPanes.flatMap(\.tabs) where ids.contains(tab.id) {
                if let slot = tab.remoteBridge?.startsPlace, let remote = tab.remote, remote.server.pin == run.pin {
                    if !withSession, !session.isEndingRun, !remoteTabsBeingReplaced.contains(tab.id) {
                        removeRunPlace(.unstarted(slot), in: run, of: session, on: remote.server, isExiting: false, thenForgets: false)
                    }
                    continue
                }
                guard let remote = tab.remote, let bridge = tab.remoteBridge, remote.server.pin == run.pin,
                      tab.runSlot != nil || bridge.isRunMember, let terminalID = remote.terminalID ?? bridge.snapshot.terminalID else { continue }
                if let slot = tab.runSlot { session.runSlots[terminalID] = slot }
                if withSession || session.isEndingRun || !bridge.givesUpPlace {
                    bridge.keepRecordWhenClosed()
                } else if !remoteTabsBeingReplaced.contains(tab.id) {
                    removeRunPlace(.of(terminalID), in: run, of: session, on: remote.server, isExiting: bridge.isEndAsked, thenForgets: bridge.handOverForget())
                }
            }
        }
    }

    /// A Tab that another one takes the place of isn't closed.
    private func noteClosedTerminals(_ ids: Set<UUID>, in session: SessionRuntime) {
        guard let pin = session.runPlace?.pin ?? session.run?.pin, session.runClosed != nil else { return }
        for tab in session.tree.allPanes.flatMap(\.tabs) where ids.contains(tab.id) && !remoteTabsBeingReplaced.contains(tab.id) {
            guard let remote = tab.remote, remote.server.pin == pin,
                  let terminalID = remote.terminalID ?? tab.remoteBridge?.snapshot.terminalID ?? tab.runSlot else { continue }
            session.runClosed?.insert(terminalID)
        }
    }

    /// A Tab on a terminal of `session`'s running Project can be in another
    /// Session. Closed there, it doesn't come back here either.
    private func noteClosedElsewhere(_ ids: Set<UUID>, for session: SessionRuntime) {
        guard let run = session.run, session.runClosed != nil else { return }
        let own = Set(session.tree.allPanes.flatMap(\.tabs).map(\.id))
        for tab in remoteTabs() where ids.contains(tab.id) && !own.contains(tab.id) && !remoteTabsBeingReplaced.contains(tab.id) {
            guard let remote = tab.remote, remote.server.pin == run.pin, let terminalID = remote.terminalID ?? tab.remoteBridge?.snapshot.terminalID,
                  runMember(terminalID, pin: run.pin, labels: nil, among: [session]) != nil else { continue }
            session.runClosed?.insert(terminalID)
        }
    }

    /// An end that was asked for outside the Tab counts for its Tab too, or its
    /// place would stay and the next Open would show the Tab as ended.
    func noteEndAsked(_ asked: Bool, pin: String, terminalID: String) {
        for tab in remoteTabs() where tab.remote?.server.pin == pin && tab.remote?.terminalID == terminalID {
            tab.remoteBridge?.noteEndAsked(asked)
        }
    }

    /// Before Forget: the ended `tab` gives up its place in the running Project, while the server
    /// still says which one that is.
    func giveUpRunPlace(of tab: TabRuntime) async {
        guard let session = window(holdingTab: tab.id)?.locate(tabID: tab.id)?.session, let run = session.run, tab.runSlot != nil,
              let remote = tab.remote, remote.server.pin == run.pin, let terminalID = remote.terminalID else { return }
        removeRunPlace(.of(terminalID), in: run, of: session, on: remote.server, isExiting: false, thenForgets: false)
        await runPlaceTask?.value
    }

    nonisolated private enum PlaceToRemove {
        /// The place that has this terminal.
        case of(String)
        /// This place, as long as it has no terminal: another Mac can have started it.
        case unstarted(String)

        nonisolated func isAt(_ slot: RunSlot) -> Bool {
            switch self {
            case .of(let terminalID): slot.terminal == terminalID
            case .unstarted(let id): slot.slot == id && slot.terminal == nil && slot.state == .empty
            }
        }

        /// The terminal's or the place's.
        var id: String { switch self { case .of(let id), .unstarted(let id): id } }
    }

    /// Best effort. The run is read first: it can be another one by now, and
    /// the place can hold another terminal. The server refuses it for a
    /// terminal that runs. `isExiting`: the user ended it, and the server
    /// answers that before the program is gone, so it is asked again.
    ///
    /// The place of an ended terminal is found by that alone. By its own id it could hold the terminal that
    /// another Mac started there since. So the terminal's record is forgotten only after this
    /// (`thenForgets`): without one the server doesn't say whose the place is. When the server
    /// dropped the record itself, or doesn't answer, the place stays. A server that has no run of
    /// the Project any more has no place either, so the record goes. After a restart of the
    /// server nothing is removed: the user closed what the restart had ended.
    private func removeRunPlace(_ wanted: PlaceToRemove, in run: SessionRun, of session: SessionRuntime, on server: RemoteServerRef, isExiting: Bool, thenForgets: Bool) {
        let (calls, target, projectID, previous, clock) = (remoteCalls, server.target, run.projectID.uuidString.lowercased(), runPlaceTask, remoteForgetClock)
        runPlaceTask = Task { [weak session] in
            await previous?.value
            var looks = 1
            do throws(GatewayCallError) {
                func place() async throws(GatewayCallError) -> RunSlot? {
                    do throws(GatewayCallError) {
                        guard case .run(let status) = try await calls.call(.run(target, projectID: projectID)), status.id == run.runID else { return nil }
                        // Start Project Again brings back every place, and this one's name.
                        if status.state == .lost { throw .other("the server lost the run") }
                        return status.slots.first(where: wanted.isAt)
                    } catch {
                        guard ProjectRunOpenState.meansNotFound(error) || error.meansNoRuns else { throw error }
                        return nil
                    }
                }
                var found = try await place()
                while isExiting, found?.state == .running, looks < Self.remoteForgetAttempts {
                    looks += 1
                    await clock.sleep(for: Self.remoteForgetRetryInterval)
                    found = try await place()
                }
                if let place = found {
                    guard [.exited, .lost, .empty].contains(place.state) else { return }
                    _ = try await calls.call(.runRemoveSlot(target, projectID: projectID, slot: place.slot))
                    session?.runClosed?.remove(wanted.id)
                    logger.notice("removed the place of \(wanted.id, privacy: .public) from its running Project")
                }
                if thenForgets, case .of(let terminalID) = wanted { _ = try await calls.call(.forget(target, id: terminalID)) }
            } catch {
                logger.notice("couldn't remove the place of \(wanted.id, privacy: .public)")
            }
        }
    }
}
