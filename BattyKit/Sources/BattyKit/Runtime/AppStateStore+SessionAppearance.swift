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
    case noAnswer = "no-answer"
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
    func appearanceSkipReason(_ session: SessionRuntime, folder: LocalFolder) -> AppearanceSkip? {
        if !SettingsPreference.resolvedAutoAppearanceWithAI(defaults: preferences) { return .toggleOff }
        if appearanceSuggester == nil { return .noSuggester }
        if session.appearancePicked { return .picked }
        if session.tree.allPanes.count != 1 { return .multiPane }
        if session.projectID != nil { return .project }
        if session.colorOverride || session.symbolOverride { return .pinned }
        if session.declinedAISymbolCWD == folder.path { return .declined }
        if !nameCache.isProjectDirectory(folder.path) { return .notProject }
        if nameCache.rememberedColorIndex(forPath: folder.path) != nil
            || nameCache.rememberedSymbolName(forPath: folder.path) != nil { return .remembered }
        return nil
    }

    func isAppearanceEligible(_ session: SessionRuntime, folder: LocalFolder) -> Bool {
        appearanceSkipReason(session, folder: folder) == nil
    }

    func scheduleAppearanceSettle(for session: SessionRuntime, folder: LocalFolder) {
        if let reason = appearanceSkipReason(session, folder: folder) {
            cancelAppearanceSettle(forSessionID: session.id)
            logAppearanceDecision(reason.rawValue, sessionID: session.id, cwd: folder.path)
            return
        }
        guard let suggester = appearanceSuggester else { return }
        let cwd = folder.path
        // OSC 7 repeats on every prompt; a repeat of the same folder must
        // not push the deadline out.
        if let inflight = appearanceSettleTasks[session.id], inflight.path == cwd { return }
        cancelAppearanceSettle(forSessionID: session.id)
        if session.appearanceTriedFolders.contains(cwd) {
            logAppearanceDecision(AppearanceSkip.tried.rawValue, sessionID: session.id, cwd: cwd)
            return
        }
        let sessionID = session.id
        let clock = appearanceClock
        let folders = localFolders
        let home = nameCache.homeDirectory
        let task = Task { [weak self] in
            let signal = await folders.projectSignal(cwd: cwd, home: home)
            guard !Task.isCancelled,
                  let resolution = self?.resolutionToSettle(signal, sessionID: sessionID, cwd: cwd) else { return }
            await clock.sleep(for: Self.appearanceSettleInterval)
            guard !Task.isCancelled else { return }
            let repositoryName = await folders.repositoryName(atFolder: resolution.gitRoot ?? resolution.root)
            guard let self, !Task.isCancelled else { return }
            guard let session = self.appearanceSession(id: sessionID) else {
                self.appearanceSettleTasks[sessionID] = nil
                return
            }
            guard session.anchorLocalFolder == folder else {
                self.appearanceSettleTasks[sessionID] = nil
                self.logAppearanceDecision(AppearanceSkip.moved.rawValue, sessionID: sessionID, cwd: cwd)
                return
            }
            if let reason = self.appearanceSkipReason(session, folder: folder) {
                self.appearanceSettleTasks[sessionID] = nil
                self.logAppearanceDecision(reason.rawValue, sessionID: sessionID, cwd: cwd)
                return
            }
            // Recorded before the call, whatever the answer, so an
            // unavailable model or a no-change pick isn't asked again for
            // this folder on every prompt.
            session.appearanceTriedFolders.insert(cwd)
            session.appearanceTriedFolders.insert(resolution.root)
            let request = self.appearanceRequest(for: session, resolution: resolution, repositoryName: repositoryName)
            let suggestion = await suggester.suggestAppearance(request)
            guard !Task.isCancelled else { return }
            self.appearanceSettleTasks[sessionID] = nil
            self.applyAppearance(suggestion, toSessionID: sessionID, for: folder, ruleID: resolution.ruleID)
        }
        appearanceSettleTasks[sessionID] = (path: cwd, task: task)
    }

    /// What the settle waits for, or nil when it ends here. A folder that
    /// didn't answer isn't recorded as tried, so a later prompt asks again.
    private func resolutionToSettle(_ signal: LocalFolders.ProjectSignal, sessionID: UUID, cwd: String) -> ProjectFolderSignal.Resolution? {
        let skip: AppearanceSkip
        switch signal {
        case .project(let resolution):
            if let session = appearanceSession(id: sessionID), !session.appearanceTriedFolders.contains(resolution.root) { return resolution }
            skip = .tried
        case .notProject: skip = .notProject
        case .noAnswer: skip = .noAnswer
        }
        appearanceSettleTasks[sessionID] = nil
        logAppearanceDecision(skip.rawValue, sessionID: sessionID, cwd: cwd)
        return nil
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
    func applyAppearance(_ suggestion: SessionAppearanceSuggestion?, toSessionID sessionID: UUID, for folder: LocalFolder, ruleID: String?) {
        guard let session = appearanceSession(id: sessionID) else { return }
        guard session.anchorLocalFolder == folder else {
            logAppearanceDecision(AppearanceSkip.moved.rawValue, sessionID: sessionID, cwd: folder.path)
            return
        }
        if let reason = appearanceSkipReason(session, folder: folder) {
            logAppearanceDecision(reason.rawValue, sessionID: sessionID, cwd: folder.path)
            return
        }
        guard let suggestion else {
            // The suggester can't say whether the model was unavailable,
            // failed or was cancelled.
            logAppearanceDecision(AppearanceSkip.modelUnavailable.rawValue, sessionID: sessionID, cwd: folder.path)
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
            logAppearanceDecision(detail, sessionID: sessionID, cwd: folder.path)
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
        logAppearanceDecision(detail, sessionID: sessionID, cwd: folder.path)
    }

    /// Logs one `notice` line per decision, only when the Session's
    /// (folder, decision) pair changed. The folder is never logged.
    func logAppearanceDecision(_ reason: String, sessionID: UUID, cwd: String) {
        if let last = appearanceLastLog[sessionID], last.cwd == cwd, last.reason == reason { return }
        appearanceLastLog[sessionID] = (cwd: cwd, reason: reason)
        logger.notice("settle pick \(reason, privacy: .public) session=\(sessionID.uuidString, privacy: .public)")
    }

    func appearanceRequest(for session: SessionRuntime, resolution: ProjectFolderSignal.Resolution, repositoryName: String?) -> SessionAppearanceRequest {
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
            repositoryName: repositoryName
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
}
