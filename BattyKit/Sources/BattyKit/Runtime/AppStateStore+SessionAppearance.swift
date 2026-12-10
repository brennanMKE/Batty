// AppStateStore+SessionAppearance.swift

import Foundation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "AppStateStore+SessionAppearance")

/// The settle pick (#0924): once a plain Session's anchor folder has a
/// project signal and stays put for `appearanceSettleInterval`, the model
/// picks a color no other open Session uses and a fitting symbol, once.
/// Every observed write happens in the continuation of a task an OSC 7
/// report started, never from a view update.
extension AppStateStore {
    static let appearanceSettleInterval: Duration = .seconds(10)

    /// Any user choice, remembered folder choice, Project, declined AI
    /// symbol or split keeps the whole Session out of the pick.
    func isAppearanceEligible(_ session: SessionRuntime, cwd: String) -> Bool {
        SettingsPreference.resolvedAutoAppearanceWithAI(defaults: preferences)
            && appearanceSuggester != nil
            && !session.appearancePicked
            && session.tree.allPanes.count == 1
            && session.projectID == nil
            && !session.colorOverride
            && !session.symbolOverride
            && session.declinedAISymbolCWD == nil
            && nameCache.isProjectDirectory(cwd)
            && nameCache.rememberedColorIndex(forPath: cwd) == nil
            && nameCache.rememberedSymbolName(forPath: cwd) == nil
    }

    func scheduleAppearanceSettle(for session: SessionRuntime, cwd: String) {
        guard isAppearanceEligible(session, cwd: cwd), let suggester = appearanceSuggester else {
            cancelAppearanceSettle(forSessionID: session.id)
            return
        }
        // OSC 7 repeats on every prompt; a repeat of the same folder must
        // not push the deadline out.
        if let inflight = appearanceSettleTasks[session.id], inflight.path == cwd { return }
        cancelAppearanceSettle(forSessionID: session.id)
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: cwd)) ?? []
        let ruleID = ProjectNameResolver.shared.matchedRuleID(entries: entries)
        guard SessionSymbolConfidence.hasProjectSignal(ruleID: ruleID, entries: entries) else { return }
        let sessionID = session.id
        let clock = appearanceClock
        let task = Task { [weak self] in
            await clock.sleep(for: Self.appearanceSettleInterval)
            guard let self, !Task.isCancelled else { return }
            guard let session = self.appearanceSession(id: sessionID),
                  self.anchorCWD(of: session) == cwd,
                  self.isAppearanceEligible(session, cwd: cwd) else {
                self.appearanceSettleTasks[sessionID] = nil
                return
            }
            let request = self.appearanceRequest(for: session, cwd: cwd)
            let suggestion = await suggester.suggestAppearance(request)
            guard !Task.isCancelled else { return }
            self.appearanceSettleTasks[sessionID] = nil
            self.applyAppearance(suggestion, toSessionID: sessionID, forCWD: cwd, ruleID: ruleID)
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
    /// answer leaves the Session unpicked so a later settle can try again.
    func applyAppearance(_ suggestion: SessionAppearanceSuggestion?, toSessionID sessionID: UUID, forCWD cwd: String, ruleID: String?) {
        guard let session = appearanceSession(id: sessionID),
              anchorCWD(of: session) == cwd,
              isAppearanceEligible(session, cwd: cwd),
              let suggestion else { return }
        // Recomputed now: another Session may have taken the color while
        // the model ran.
        let available = SessionAppearancePicker.availableColors(otherSessionColorIndices: otherSessions(than: sessionID).map(\.colorIndex))
        let color = SessionAppearancePicker.resolveColor(suggestion.color, available: available)
        let symbol = SessionAppearancePicker.acceptSymbol(suggestion.symbol, ruleID: ruleID)
        if let color, session.colorIndex != color.rawValue {
            session.colorIndex = color.rawValue
        }
        if let symbol {
            session.pickedSymbolName = symbol.systemName
            if session.sessionSymbolName != symbol.systemName {
                session.sessionSymbolName = symbol.systemName
            }
        }
        session.appearancePicked = true
        logger.info("settle pick color=\(color.map { String(describing: $0) } ?? "none", privacy: .public) symbol=\(symbol?.rawValue ?? "none", privacy: .public) for cwd=\(cwd, privacy: .public)")
    }

    func appearanceRequest(for session: SessionRuntime, cwd: String) -> SessionAppearanceRequest {
        let others = otherSessions(than: session.id)
        let shown = others.map {
            SessionAppearancePicker.SymbolShown(
                projectSymbol: $0.projectSymbol,
                projectSymbolName: $0.projectSymbolName,
                sessionSymbolName: $0.sessionSymbolName
            )
        }
        return SessionAppearanceRequest(
            path: cwd,
            availableColors: SessionAppearancePicker.availableColors(otherSessionColorIndices: others.map(\.colorIndex)),
            usedSymbols: SessionAppearancePicker.usedSymbols(otherSessions: shown),
            repositoryName: GitRepositoryName.repositoryName(atFolder: cwd)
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
