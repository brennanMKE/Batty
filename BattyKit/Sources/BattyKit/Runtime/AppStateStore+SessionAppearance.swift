// AppStateStore+SessionAppearance.swift

import Foundation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "AppStateStore+SessionAppearance")

/// Why the settle pick did nothing for a Session, logged at `notice` with
/// the Session id and never a folder path or repository name (#0928).
enum AppearanceSkip: String {
    case toggleOff = "toggle-off"
    case noSuggester = "no-suggester"
    case picked
    case multiPane = "multi-pane"
    case project = "project-session"
    case pinned
    case declined
    case notProject = "not-project"
    case remembered
    case tried
    case moved
    case modelUnavailable = "model-unavailable"
    case noChange = "no-change"
}

/// The settle pick (#0924): once a plain Session's anchor folder counts as
/// a project (`ProjectFolderSignal`: a project file, a git root, or a
/// folder inside a git work tree) and stays put for
/// `appearanceSettleInterval`, the model picks a color no other open
/// Session uses and a fitting symbol, once. Each folder and project root
/// costs at most one model call per Session, and a pick that changes
/// nothing visible doesn't use up the Session's pick (#0928). Every
/// observed write happens in the continuation of a task an OSC 7 report
/// started, never from a view update.
extension AppStateStore {
    static let appearanceSettleInterval: Duration = .seconds(10)

    /// Any user choice, remembered folder choice, Project, AI symbol
    /// declined in this folder, or split keeps the Session out of the pick.
    /// No filesystem access.
    func appearanceSkipReason(_ session: SessionRuntime, cwd: String) -> AppearanceSkip? {
        if !SettingsPreference.resolvedAutoAppearanceWithAI(defaults: preferences) { return .toggleOff }
        if appearanceSuggester == nil { return .noSuggester }
        if session.appearancePicked { return .picked }
        if session.tree.allPanes.count != 1 { return .multiPane }
        if session.projectID != nil { return .project }
        if session.colorOverride || session.symbolOverride { return .pinned }
        if session.declinedAISymbolCWD == cwd { return .declined }
        if !nameCache.isProjectDirectory(cwd) { return .notProject }
        if nameCache.rememberedColorIndex(forPath: cwd) != nil
            || nameCache.rememberedSymbolName(forPath: cwd) != nil { return .remembered }
        return nil
    }

    func isAppearanceEligible(_ session: SessionRuntime, cwd: String) -> Bool {
        appearanceSkipReason(session, cwd: cwd) == nil
    }

    func scheduleAppearanceSettle(for session: SessionRuntime, cwd: String) {
        if let reason = appearanceSkipReason(session, cwd: cwd) {
            cancelAppearanceSettle(forSessionID: session.id)
            logAppearanceDecision(reason.rawValue, sessionID: session.id, cwd: cwd)
            return
        }
        guard let suggester = appearanceSuggester else { return }
        // OSC 7 repeats on every prompt; a repeat of the same folder must
        // not push the deadline out.
        if let inflight = appearanceSettleTasks[session.id], inflight.path == cwd { return }
        cancelAppearanceSettle(forSessionID: session.id)
        if session.appearanceTriedFolders.contains(cwd) {
            logAppearanceDecision(AppearanceSkip.tried.rawValue, sessionID: session.id, cwd: cwd)
            return
        }
        guard let resolution = ProjectFolderSignal.resolve(cwd: cwd, home: nameCache.homeDirectory) else {
            logAppearanceDecision(AppearanceSkip.notProject.rawValue, sessionID: session.id, cwd: cwd)
            return
        }
        if session.appearanceTriedFolders.contains(resolution.root) {
            logAppearanceDecision(AppearanceSkip.tried.rawValue, sessionID: session.id, cwd: cwd)
            return
        }
        let sessionID = session.id
        let clock = appearanceClock
        let task = Task { [weak self] in
            await clock.sleep(for: Self.appearanceSettleInterval)
            guard let self, !Task.isCancelled else { return }
            guard let session = self.appearanceSession(id: sessionID) else {
                self.appearanceSettleTasks[sessionID] = nil
                return
            }
            guard self.anchorCWD(of: session) == cwd else {
                self.appearanceSettleTasks[sessionID] = nil
                self.logAppearanceDecision(AppearanceSkip.moved.rawValue, sessionID: sessionID, cwd: cwd)
                return
            }
            if let reason = self.appearanceSkipReason(session, cwd: cwd) {
                self.appearanceSettleTasks[sessionID] = nil
                self.logAppearanceDecision(reason.rawValue, sessionID: sessionID, cwd: cwd)
                return
            }
            // Recorded before the call, whatever the answer, so an
            // unavailable model or a no-change pick isn't asked again for
            // this folder on every prompt.
            session.appearanceTriedFolders.insert(cwd)
            session.appearanceTriedFolders.insert(resolution.root)
            let request = self.appearanceRequest(for: session, resolution: resolution)
            let suggestion = await suggester.suggestAppearance(request)
            guard !Task.isCancelled else { return }
            self.appearanceSettleTasks[sessionID] = nil
            self.applyAppearance(suggestion, toSessionID: sessionID, forCWD: cwd, ruleID: resolution.ruleID)
        }
        appearanceSettleTasks[sessionID] = (path: cwd, task: task)
    }

    func cancelAppearanceSettle(forSessionID sessionID: UUID) {
        guard let inflight = appearanceSettleTasks[sessionID] else { return }
        inflight.task.cancel()
        appearanceSettleTasks[sessionID] = nil
    }

    /// Re-checks everything, since the Session may have closed, split,
    /// moved or been given a user choice while the model ran. A `nil`
    /// answer, or one that changes neither the color nor the symbol,
    /// leaves the Session unpicked so a settle in another project can try.
    func applyAppearance(_ suggestion: SessionAppearanceSuggestion?, toSessionID sessionID: UUID, forCWD cwd: String, ruleID: String?) {
        guard let session = appearanceSession(id: sessionID) else { return }
        guard anchorCWD(of: session) == cwd else {
            logAppearanceDecision(AppearanceSkip.moved.rawValue, sessionID: sessionID, cwd: cwd)
            return
        }
        if let reason = appearanceSkipReason(session, cwd: cwd) {
            logAppearanceDecision(reason.rawValue, sessionID: sessionID, cwd: cwd)
            return
        }
        guard let suggestion else {
            // The suggester can't say whether the model was unavailable,
            // failed or was cancelled.
            logAppearanceDecision(AppearanceSkip.modelUnavailable.rawValue, sessionID: sessionID, cwd: cwd)
            return
        }
        // Recomputed now: another Session may have taken the color while
        // the model ran.
        let available = SessionAppearancePicker.availableColors(otherSessionColorIndices: otherSessions(than: sessionID).map(\.colorIndex))
        let color = SessionAppearancePicker.resolveColor(suggestion.color, available: available)
        let symbol = SessionAppearancePicker.acceptSymbol(suggestion.symbol, ruleID: ruleID)
        let newColor = color.flatMap { session.colorIndex != $0.rawValue ? $0 : nil }
        let newSymbol = symbol.flatMap { session.sessionSymbolName != $0.systemName ? $0 : nil }
        guard newColor != nil || newSymbol != nil else {
            let detail = "\(AppearanceSkip.noChange.rawValue) color=\(suggestion.color.map { String(describing: $0) } ?? "none") symbol=\(suggestion.symbol.map { "\($0.symbol.rawValue)/\($0.confidence.rawValue)" } ?? "none") rule=\(ruleID ?? "none")"
            logAppearanceDecision(detail, sessionID: sessionID, cwd: cwd)
            return
        }
        if let newColor {
            session.colorIndex = newColor.rawValue
        }
        if let symbol {
            session.pickedSymbolName = symbol.systemName
            if let newSymbol {
                session.sessionSymbolName = newSymbol.systemName
            }
        }
        session.appearancePicked = true
        let detail = "applied color=\(color.map { String(describing: $0) } ?? "none") symbol=\(symbol?.rawValue ?? "none")"
        logAppearanceDecision(detail, sessionID: sessionID, cwd: cwd)
    }

    /// Logs one `notice` line per decision, only when the Session's
    /// (folder, decision) pair changed. The folder is never logged.
    func logAppearanceDecision(_ reason: String, sessionID: UUID, cwd: String) {
        if let last = appearanceLastLog[sessionID], last.cwd == cwd, last.reason == reason { return }
        appearanceLastLog[sessionID] = (cwd: cwd, reason: reason)
        logger.notice("settle pick \(reason, privacy: .public) session=\(sessionID.uuidString, privacy: .public)")
    }

    func appearanceRequest(for session: SessionRuntime, resolution: ProjectFolderSignal.Resolution) -> SessionAppearanceRequest {
        let others = otherSessions(than: session.id)
        let shown = others.map {
            SessionAppearancePicker.SymbolShown(
                projectSymbol: $0.projectSymbol,
                projectSymbolName: $0.projectSymbolName,
                sessionSymbolName: $0.sessionSymbolName
            )
        }
        return SessionAppearanceRequest(
            path: resolution.root,
            availableColors: SessionAppearancePicker.availableColors(otherSessionColorIndices: others.map(\.colorIndex)),
            usedSymbols: SessionAppearancePicker.usedSymbols(otherSessions: shown),
            repositoryName: GitRepositoryName.repositoryName(atFolder: resolution.gitRoot ?? resolution.root)
        )
    }

    private func otherSessions(than sessionID: UUID) -> [SessionRuntime] {
        windows.flatMap(\.sessions).filter { $0.id != sessionID }
    }

    private func appearanceSession(id: UUID) -> SessionRuntime? {
        for window in windows {
            if let session = window.sessions.first(where: { $0.id == id }) { return session }
        }
        return nil
    }

    private func anchorCWD(of session: SessionRuntime) -> String? {
        let anchorTab = session.tree.root.firstLeafPane.tabs[0]
        return anchorTab.terminal.workingDirectory ?? anchorTab.terminal.configuration.workingDirectory
    }
}
