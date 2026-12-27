// AppStateStore+RunRestore.swift

import BelfryProtocol
import Foundation
import GatewayProtocol
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "AppStateStore+RunRestore")

/// Compares the Sessions of running Projects with their servers: after a
/// relaunch, after a server was away or needed a sign-in, after this Mac woke,
/// and when a list names a terminal that another Mac added. It starts, ends and
/// types nothing and takes no control. All of it is
/// behind `FeatureFlags.projectRuns`, and it asks nothing before the server has
/// answered the Remote Terminals list.
extension AppStateStore {
    /// `onRefreshed` of the registry. It has no timer: a check that couldn't be
    /// made waits for the next one of these.
    func checkRuns(afterRefreshOf pins: [String]) {
        guard featureFlags.projectRuns else { return }
        for pin in pins {
            guard remoteTerminalRegistry.snapshots[pin]?.status == .connected else {
                expectRunChecks { $0 == pin }
                continue
            }
            startRunCheck(on: pin) { $0.isRunCheckDue || lostTerminalsUnseen($0, pin: pin) }
        }
    }

    /// `onListed` of the registry, for a list that can come at any time: only a terminal that needs a
    /// Tab is worth a question then. All else waits for the next turn.
    func checkForNewTabs(on pin: String) {
        guard featureFlags.projectRuns, remoteTerminalRegistry.snapshots[pin]?.status == .connected else { return }
        startRunCheck(on: pin) { _ in false }
    }

    private func startRunCheck(on pin: String, where isDue: (SessionRuntime) -> Bool) {
        guard runCheckTasks[pin] == nil else { return }
        let due = windows.flatMap(\.sessions).filter { session in
            let isDue = isDue(session)
            guard heldRemoteLayout?.holds(sessionID: session.id) != true else { return false }
            return hasNewTab(session, pin: pin) || isDue
        }
        let asking = due.filter { session in
            let isAsked = isWorthAsking(session, pin: pin)
            if isAsked || runPin(of: session) == pin { session.isRunCheckDue = false }
            return isAsked
        }.map(\.id)
        guard !asking.isEmpty else { return }
        let question = runningProjects.ask(pin, sinceLastList: true)
        let listed = remoteTerminalRegistry.snapshots[pin]?.terminals
        runCheckTasks[pin] = Task { [weak self] in
            let answer = await question.value
            await self?.checkRuns(of: asking, pin: pin, answer: answer)
            guard let self else { return }
            runCheckTasks[pin] = nil
            // A list that came meanwhile found this check at work.
            if remoteTerminalRegistry.snapshots[pin]?.terminals != listed { checkForNewTabs(on: pin) }
        }
    }

    /// A list can name a terminal just before its run does, so it is asked about again then.
    private static let mostQuestionsAboutANewTab = 3

    /// Whether the last list has a terminal of `session`'s run that needs a Tab here. Once the run
    /// was read with it, it isn't asked about again: one that gets no Tab, for example since no
    /// terminal Pane is left, would be with every list.
    private func hasNewTab(_ session: SessionRuntime, pin: String) -> Bool {
        guard let run = session.run, run.pin == pin, run.projectID == session.projectID, session.endedRunID != run.runID,
              !session.isEndingRun, !isBeingStartedAgain(session), let snapshot = remoteTerminalRegistry.snapshots[pin] else { return false }
        let waiting = restoreCheck(of: session, projectID: run.projectID, runID: run.runID, pin: pin, terminals: snapshot.terminals).newcomers(inRun: run.runID)
        session.newTabsAskedAbout = session.newTabsAskedAbout.filter { waiting.contains($0.key) }
        let asking = waiting.filter { session.newTabsAskedAbout[$0, default: 0] < Self.mostQuestionsAboutANewTab }
        for id in asking { session.newTabsAskedAbout[id, default: 0] += 1 }
        return !asking.isEmpty
    }

    private func restoreCheck(of session: SessionRuntime, projectID: UUID, runID: String?, pin: String, terminals: [TerminalInfo]) -> RunRestoreCheck {
        let everyTab = remoteTabs().filter { $0.remote?.server.pin == pin }
        return RunRestoreCheck(
            projectID: projectID.uuidString.lowercased(), runID: runID, shown: shownRunTerminals(of: session, pin: pin),
            shownAnywhere: Set(everyTab.compactMap(knownTerminalID)),
            pendingSlots: Set(everyTab.filter { knownTerminalID($0) == nil && $0.remoteBridge?.startsPlace == nil }.compactMap(\.runSlot)).union(placesBeingRestarted(pin: pin)),
            closed: session.showsWhatRuns ? session.runClosed : nil, terminals: terminals)
    }

    /// The Sessions on what runs on a server that `isAway` names have to be
    /// compared again once it answers.
    func expectRunChecks(where isAway: (String) -> Bool = { _ in true }) {
        guard featureFlags.projectRuns else { return }
        for session in windows.flatMap(\.sessions) where session.showsWhatRuns {
            if let pin = runPin(of: session), isAway(pin) { session.isRunCheckDue = true }
        }
    }

    /// The server can restart between two of its answers, and only the Tabs notice. Asked once for each run.
    private func lostTerminalsUnseen(_ session: SessionRuntime, pin: String) -> Bool {
        guard let run = session.run, run.pin == pin, session.goneRunID != run.runID, session.runEnd == nil, !session.isEndingRun,
              isRunOver(session), runTabs(of: session).contains(where: { $0.remote?.connection == .stopped(.gone) }) else { return false }
        session.goneRunID = run.runID
        return true
    }

    private func runPin(of session: SessionRuntime) -> String? {
        session.run?.pin ?? session.runPlace?.pin ?? session.remoteHome?.server.pin
    }

    /// A Session that knows no run is one to ask about only when the list says
    /// that a terminal shown in it is in one.
    private func isWorthAsking(_ session: SessionRuntime, pin: String) -> Bool {
        guard let projectID = session.projectID, runPin(of: session) == pin else { return false }
        if let run = session.run { return run.projectID == projectID }
        let shown = shownRunTerminals(of: session, pin: pin)
        return remoteTerminalRegistry.snapshots[pin]?.terminals.contains { terminal in
            shown.contains(terminal.id) && terminal.labels[ProjectRuns.runLabel] != nil
                && ProjectRuns.isLabelled(terminal.placementLabels, for: projectID.uuidString)
        } == true
    }

    private func knownTerminalID(_ tab: TabRuntime) -> String? { tab.remote?.terminalID ?? tab.remoteBridge?.snapshot.terminalID }

    /// With a run, only the Tabs on its terminals: another one of that server
    /// says nothing about the Project.
    private func shownRunTerminals(of session: SessionRuntime, pin: String) -> Set<String> {
        Set(session.tree.allPanes.flatMap(\.tabs).filter { tab in
            tab.remote?.server.pin == pin && (session.run == nil || tab.runSlot != nil || tab.remoteBridge?.isRunMember == true)
        }.compactMap(knownTerminalID))
    }

    // MARK: - Asking

    private func checkRuns(of sessionIDs: [UUID], pin: String, answer: RunningProjects.Answer) async {
        var runs: [RunSummary]?
        switch answer {
        case .success(.runs(let list)): runs = list.runs
        case .failure(let error) where error.meansNoRuns: break
        case .success, .failure:
            for id in sessionIDs { session(id: id)?.isRunCheckDue = true }
            return
        }
        for id in sessionIDs {
            guard let session = session(id: id), let projectID = session.projectID else { continue }
            guard let runs else {
                // The server went back to a Belfry without running Projects.
                forgetRun(of: session)
                continue
            }
            let run = runs.first { ProjectRuns.normalizedID($0.projectId) == projectID.uuidString.lowercased() }
            await checkRun(of: id, projectID: projectID, pin: pin, found: run.map { .init(id: $0.id, state: $0.state) })
        }
    }

    /// Everything is read again after each answer: the user can close, open or
    /// add Tabs, or save the Session as another Project, at any time.
    private func checkRun(of sessionID: UUID, projectID: UUID, pin: String, found: RunRestoreCheck.Found?) async {
        let (target, project) = (GatewayServerTarget(pin: pin), projectID.uuidString.lowercased())
        let run = session(id: sessionID)?.run
        var found = found
        var folder: String?
        var arrangement: RunArrangement?
        var fresh: [TerminalInfo]?
        var refused: Set<String> = []
        var asked: Set<String> = []
        while true {
            guard let session = session(id: sessionID), session.projectID == projectID, session.run == run,
                  featureFlags.projectRuns, listedEndStillApplies(pin: pin), let snapshot = remoteTerminalRegistry.snapshots[pin] else { return }
            let terminals = fresh ?? snapshot.terminals
            var check = restoreCheck(of: session, projectID: projectID, runID: run?.runID, pin: pin, terminals: terminals)
            (check.isListFresh, check.found, check.refused) = (fresh != nil, found, refused)
            check.rights = snapshot.access.flatMap { access in access.deviceKeyHash.map { .init(keyHash: $0, permissions: access.permissions) } }
            func later() { session.isRunCheckDue = true }
            // Its Tabs are about to close. An End that ends nothing leaves the check for the next turn.
            if session.isEndingRun { return later() }
            switch check.result {
            case .askRun:
                guard asked.insert("run").inserted, case .success(.run(let status)) = await askAboutRuns(.run(target, projectID: project)),
                      ProjectRuns.normalizedID(status.projectId) == project else { return later() }
                (found, folder) = (.init(id: status.id, state: status.state, slots: status.slots), status.snapshot.folder)
                arrangement = status.arrangement.flatMap(RunArrangement.init(decoding:))
            case .askTerminals:
                guard case .success(.terminals(let list)) = await askAboutRuns(.terminals(target, labels: [:])) else { return later() }
                fresh = list
            case .join(let ids):
                // One at a time: Belfry refuses all when it refuses one. The
                // user can close or unpair between two of them.
                guard let id = ids.first else { return }
                switch await askAboutRuns(.runAddMembers(target, projectID: project, terminals: [id])) {
                case .success(.run(let status)) where status.id == found?.id:
                    found = .init(id: status.id, state: status.state, slots: status.slots)
                    // Also when the server left it out.
                    refused.insert(id)
                    logger.notice("terminal \(id, privacy: .public) joined its running Project")
                // Also one that is being ended: it is left out, and the others join.
                case .failure(.runRefused(let refusal)) where refusal.saysNotRunning(terminal: id)
                    || (refusal.reason != RunRefusal.Reason.notRunning && refusal.code != BelfryErrorCode.notFound):
                    refused.insert(id)
                    logger.notice("terminal \(id, privacy: .public) couldn't join its running Project")
                // The run, or the terminal, isn't what it was, or nobody answered.
                case .success, .failure:
                    return later()
                }
            case .runs(let runID, let slots):
                for id in found?.slots?.compactMap(\.terminal) ?? [] where session.newTabsAskedAbout[id] != nil {
                    session.newTabsAskedAbout[id] = Self.mostQuestionsAboutANewTab
                }
                show(slots, ofRun: runID, places: found?.slots ?? [], arrangement: arrangement, folder: folder, terminals: terminals, in: session, pin: pin)
                return
            case .over(let startedAgain, let isLost):
                // It shows the new terminals itself in a moment.
                if isBeingStartedAgain(session) { return later() }
                logger.notice("project \(project, privacy: .public) of session \(sessionID, privacy: .public) isn't running any more; started again \(startedAgain, privacy: .public), lost \(isLost, privacy: .public)")
                let isSaved = projectStore.project(id: projectID) != nil
                let end = startedAgain ? RemoteProjectEnd(reason: .startedAgain, canOpen: isSaved)
                    : isLost ? RemoteProjectEnd(reason: .lost, canOpen: mayEndProjects(on: pin))
                    : RemoteProjectEnd(reason: .ended, canOpen: isSaved && mayEndProjects(on: pin))
                noteProjectEnd(end, in: session, pin: pin)
                return
            case .noRun:
                forgetRun(of: session)
                return
            case .later:
                return later()
            case .unknown:
                return
            }
        }
    }

    func askAboutRuns(_ call: GatewayCall, limit: Duration = ProjectRunOpener.answerLimit) async -> Result<GatewayReply, GatewayCallError> {
        let calls = remoteCalls
        return await RemoteServerDirectory.answer(within: limit, clock: remoteListWaitClock) { () -> Result<GatewayReply, GatewayCallError>? in
            do throws(GatewayCallError) {
                return .success(try await calls.call(call))
            } catch {
                return .failure(error)
            }
        } ?? .failure(ProjectRunOpenState.noAnswer)
    }

    // MARK: - What follows

    /// The terminals run, and the server has no run for them. New Tabs of the
    /// Session belong to none then.
    private func forgetRun(of session: SessionRuntime) {
        guard let run = session.run else { return }
        let pin = run.pin
        stopFollowingArrangement(of: session)
        dropArrangementChanges(ofRunAt: ProjectRunKey(projectID: run.projectID, pin: pin))
        logger.notice("session \(session.id, privacy: .public): the server has no run for its terminals")
        session.run = nil
        session.runSlots = [:]
        noteProjectEnd(nil, in: session, pin: pin)
    }

    func noteProjectEnd(_ end: RemoteProjectEnd?, in session: SessionRuntime, pin: String) {
        if session.runEnd != end { session.runEnd = end }
        for tab in session.tree.allPanes.flatMap(\.tabs) where tab.remote?.server.pin == pin && (tab.runSlot != nil || tab.remoteBridge?.isRunMember == true) {
            tab.remote?.noteProjectEnd(end)
        }
    }

    /// The Project `projectID` was just opened as run `run`: Sessions that say
    /// that it isn't running lead to that one now.
    func noteStartedAgain(_ run: SessionRun) {
        refreshQuestions(about: ProjectRunKey(projectID: run.projectID, pin: run.pin))
        for session in windows.flatMap(\.sessions) where session.projectID == run.projectID && session.run?.runID != run.runID {
            if session.run?.pin == run.pin, let end = session.runEnd, !end.isRunningAgain {
                session.runEnd = RemoteProjectEnd(reason: .startedAgain, canOpen: projectStore.project(id: run.projectID) != nil)
            }
            for tab in session.tree.allPanes.flatMap(\.tabs) where tab.remote?.server.pin == run.pin {
                guard tab.remote?.projectEnd?.isRunningAgain == false else { continue }
                tab.remote?.noteProjectEnd(RemoteProjectEnd(reason: .startedAgain, canOpen: projectStore.project(id: run.projectID) != nil))
            }
        }
    }

    /// `slots` are the running ones that need a Tab, `places` all that the
    /// server named, if it was asked, and `arrangement` its own.
    private func show(_ slots: [RunSlot], ofRun runID: String, places: [RunSlot], arrangement: RunArrangement?, folder: String?, terminals: [TerminalInfo], in session: SessionRuntime, pin: String) {
        guard let projectID = session.projectID else { return }
        takeArrangement(of: session)
        defer { followArrangement(of: session) }
        if session.run?.runID != runID {
            logger.notice("session \(session.id, privacy: .public) shows run \(runID, privacy: .public) now")
            session.run = SessionRun(pin: pin, projectID: projectID, runID: runID)
            session.runSlots = [:]
        }
        if !session.showsWhatRuns {
            session.showsWhatRuns = true
            // Nobody wrote down what the user closed.
            session.runClosed = nil
        }
        if session.runPlace == nil, let folder = RemoteCreateRule.nonEmpty(folder) { session.runPlace = SessionRunPlace(pin: pin, folder: folder) }
        let bySlot = Dictionary(places.compactMap { place in place.terminal.map { ($0, place.slot) } }, uniquingKeysWith: { first, _ in first })
        for tab in session.tree.allPanes.flatMap(\.tabs) where tab.remote?.server.pin == pin {
            if let slot = knownTerminalID(tab).flatMap({ bySlot[$0] }) { tab.runSlot = slot }
        }
        noteProjectEnd(nil, in: session, pin: pin)
        updateRemoteHomes()
        let infos = Dictionary(terminals.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for slot in slots {
            // It got its terminal elsewhere.
            if let unstarted = session.tree.allPanes.lazy.flatMap(\.tabs).first(where: { $0.remoteBridge?.startsPlace == slot.slot && $0.remote?.server.pin == pin }),
               let server = remoteServerDirectory.servers.first(where: { $0.pin == pin }) {
                replaceRunTab(unstarted, on: server, with: slot, watches: true)
                continue
            }
            addTab(for: slot, info: slot.terminal.flatMap { infos[$0] }, origins: arrangement?.origins ?? [:], places: places, arrangement: arrangement, to: session, pin: pin)
        }
    }

    /// The Pane for a Tab at `slot` that another Mac added: the one with a Tab at that place or with
    /// its nearest neighbor in the server's `arrangement`, else the first. Never one that is hidden
    /// while another is there.
    private func pane(forArrivingAt slot: String, _ arrangement: RunArrangement?, in session: SessionRuntime, pin: String) -> PaneRuntime? {
        let panes = session.tree.allPanes.filter { $0.kind == .terminal }
        let visible = panes.filter { !$0.isHidden }
        let own = arrangement?.root.leaves.lazy.map(\.slots).first { $0.contains(slot) } ?? []
        let place = own.firstIndex(of: slot) ?? 0
        for neighbor in [slot] + own.prefix(place).reversed() + own.dropFirst(place + 1) {
            if let pane = visible.first(where: { $0.tabs.contains { $0.runSlot == neighbor && $0.remote?.server.pin == pin } }) { return pane }
        }
        return visible.first ?? panes.first
    }

    /// One more Tab, last in its Pane: the first terminal Pane that the user can see, or with an
    /// `arrangement` the one that shows a neighbor of it there. It isn't selected and only watches:
    /// control stays the user's to take. With `watches` false it
    /// has the role that an Open gives it. For a place that never got a terminal it says so, and
    /// `notStarted` is why. `origins` are the arrangement's, and `places` all of the run's.
    /// It has the background that is saved for it, and no image is asked for.
    func addTab(for slot: RunSlot, info: TerminalInfo?, origins: [String: RunArrangement.Place] = [:], places: [RunSlot] = [], arrangement: RunArrangement? = nil, to session: SessionRuntime, pin: String, watches: Bool = true, notStarted: GatewayCallError? = nil) {
        guard slot.terminal != nil || slot.state == .empty, let server = remoteServerDirectory.servers.first(where: { $0.pin == pin }) else { return }
        guard let pane = pane(forArrivingAt: slot.slot, arrangement, in: session, pin: pin) else {
            logger.notice("place \(slot.slot, privacy: .public) of a running Project has no Pane to go to")
            return
        }
        takeArrangement(of: session)
        defer { noteArrangementShown(session) }
        let base = session.projectID.flatMap { session.projectBase(for: $0) }
        let isAsInBase = base.map { shows($0.layout, session: session, project: $0) } ?? false
        var spec = remoteTabSpecFactory(server, slot.terminal.map { .runMember(terminalID: $0) } ?? .runSlot(slot.slot, notStarted))
        spec.watchesRunMember = watches
        spec.knownFolder = info?.workingDirectory ?? (slot.terminal == nil ? RemoteCreateRule.nonEmpty(slot.folder) : nil)
        spec.knownDescription = info?.description
        spec = stampingRemoteControl(spec)
        guard let tab = pane.addRemoteTab(spec, select: false) else { return }
        if [.exited, .lost].contains(slot.state) { tab.remoteBridge?.noteFoundOver() }
        // As an attach names it. `RunSlot.title` can be the program's.
        tab.titleOverride = RunText.title(slot.terminal == nil ? slot.title : info?.description)
        tab.runSlot = slot.slot
        tab.isAddedToRun = Self.wasAdded(slot.slot, info: info, command: slot.command, origins: origins)
        tab.startupCommandRecord = .unsure
        if let saved = base ?? session.projectID.flatMap({ projectStore.project(id: $0) }) {
            tab.projectStartupCommand = Self.spelled(slot.command, asIn: saved.layout)
        }
        wireCreateRefusal(tab)
        wireRegistry(tab, spec: spec)
        wireDemotion(tab)
        wireProgramRequests(tab)
        let look = savedLook(of: tab, in: pane, of: session, base: base, origins: origins, places: places, info: info)
        if let look { dress(tab, with: look, in: session) }
        if isAsInBase, let base {
            takeIntoBase(tab, look, in: pane, of: session, base: base)
            // Nor may it leave out a Tab that the saved Project doesn't have without a word.
            if tab.isAddedToRun { session.baseIsRearranged = true }
        }
        logger.notice("added a tab for place \(slot.slot, privacy: .public) of a running Project to session \(session.id, privacy: .public)")
    }

    // MARK: - Its background

    /// The background of `tab`, which came back or appeared: what the Session gave it before, or an
    /// Update would find it removed, and otherwise that of the saved Tab that it was started from.
    private func savedLook(
        of tab: TabRuntime, in pane: PaneRuntime, of session: SessionRuntime, base: Project?,
        origins: [String: RunArrangement.Place], places: [RunSlot], info: TerminalInfo?
    ) -> ProjectBackgroundEntry? {
        guard let id = session.projectID, let stored = projectStore.project(id: id) else { return nil }
        func entry(_ tab: ProjectTab) -> ProjectBackgroundEntry { ProjectBackgroundEntry(background: tab.background, image: tab.image) }
        if let base {
            // With a command that isn't saved any more: it still tells which Tab this was.
            let captured = startupCapture(of: session, for: stored, links: FolderLinks()).keepingUnansweredFolders(of: session, base: base)
            if let slot = captured.paneIDs.first(where: { $0.value == pane.id })?.key, let own = captured.layout.panes[slot].tabs.last {
                func alike(_ layout: ProjectLayout) -> [ProjectTab] { layout.panes.flatMap(\.tabs).filter { $0.isSamePlace(as: own) && ($0.commandText == nil || $0.commandText == own.commandText) } }
                let before = alike(base.layout)
                if let first = before.first {
                    // This one is in the captured layout too.
                    let isSure = before.count >= alike(captured.layout).count && before.allSatisfy { entry($0).isSameLook(as: entry(first)) }
                    return isSure && first.background != nil ? entry(first) : nil
                }
            }
        }
        guard let slot = tab.runSlot, let folder = session.runPlace?.folder else { return nil }
        let shown = places.map { place in
            RunSavedLook.Tab(
                slot: place.slot, pane: 0, command: place.command, folder: place.folder.flatMap { RunSavedLook.relativeFolder($0, in: folder) },
                name: place.slot == slot && place.terminal != nil ? info?.description : place.title)
        }
        return RunSavedLook(shown, origins: origins, saved: stored.layout).source(of: slot).flatMap { $0.background == nil ? nil : entry($0) }
    }

    private func dress(_ tab: TabRuntime, with look: ProjectBackgroundEntry, in session: SessionRuntime) {
        guard var background = look.background else { return }
        // The image can have arrived since `look` was noted.
        if background.imagePath == nil, let image = look.image, let stored = session.projectID.flatMap({ projectStore.project(id: $0) }) {
            background = background.withImagePath(stored.layout.backgroundEntries.first { $0.image == image && $0.background?.imagePath != nil }?.background?.imagePath)
        }
        let settings = projectBackgrounds.checked(background).settings
        tab.restoreBackgroundOverride(settings, pendingImage: settings.imagePath == nil ? look.image : nil)
    }

    // MARK: - Update Project

    /// Whether `session` has the Panes and Tabs of `layout`, at their places.
    /// What was changed in a Tab doesn't matter while it is certainly the same.
    private func shows(_ layout: ProjectLayout, session: SessionRuntime, project base: Project) -> Bool {
        let project = projectStore.project(id: base.id) ?? base
        let shown = droppingStaleStartupCommands(startupCapture(of: session, for: project, links: FolderLinks()), of: session)
            .keepingUnansweredFolders(of: session, base: base).layout
        let (mine, theirs) = (shown.panes, layout.panes)
        if shown.hasCertainlySameTabs(as: layout) { return true }
        return shown.hasSameArrangement(as: layout)
            && zip(mine, theirs).allSatisfy { $0.tabs.count == $1.tabs.count && zip($0.tabs, $1.tabs).allSatisfy { $0.isSamePlace(as: $1) && $0.commandText == $1.commandText } }
    }

    /// The user didn't add `tab`, the last one of `pane`, so an Update must not
    /// find it as a change.
    private func takeIntoBase(_ tab: TabRuntime, _ look: ProjectBackgroundEntry?, in pane: PaneRuntime, of session: SessionRuntime, base: Project) {
        let project = projectStore.project(id: base.id) ?? base
        let captured = startupCapture(of: session, for: project, links: FolderLinks())
        guard let slot = captured.paneIDs.first(where: { $0.value == pane.id })?.key, var own = captured.layout.panes[slot].tabs.last else { return }
        (own.background, own.image) = (tab.backgroundOverride, look?.image)
        var base = base
        base.layout.root = base.layout.root.mappingPanes { index, pane in
            guard index == slot else { return pane }
            var pane = pane
            pane.tabs.append(own)
            return pane
        }
        session.setProjectBase(base)
    }
}
