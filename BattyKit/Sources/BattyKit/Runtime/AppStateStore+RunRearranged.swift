// AppStateStore+RunRearranged.swift

import BelfryProtocol
import Foundation

/// Whether what runs of a Project still looks like the saved one (#1134). Behind
/// `FeatureFlags.projectRuns`, since only a Session of a running Project is asked about.
extension AppStateStore {
    /// Whether the Panes or Tabs of `session` were changed since its Project started, here or before it
    /// was attached, and aren't those of the saved Project. One that was only edited since says no.
    func isRearranged(_ session: SessionRuntime) -> Bool {
        guard let id = session.projectID, let stored = projectStore.project(id: id) else { return false }
        let now = droppingStaleStartupCommands(startupCapture(of: session, for: stored, links: FolderLinks()), of: session).layout
        guard !now.isArranged(as: ProjectDraft.normalized(stored).layout) else { return false }
        return session.baseIsRearranged || session.projectBase(for: id).map { !now.isArranged(as: ProjectDraft.normalized($0).layout) } ?? false
    }
}

extension RunStatus {
    /// Whether somebody changed the Panes or Tabs since the start. `arrangement` is its own, decoded.
    /// The start writes the first revision, and a start after the server lost the run keeps the count.
    /// For a run that took in an older Batty's terminals, the first is a change already.
    func wasRearranged(_ arrangement: RunArrangement?) -> Bool {
        arrangementRevision > 1 || (arrangementRevision == 1 && arrangement?.saved?.isEmpty == true)
    }
}

extension ProjectLayout {
    /// The same Splits, Panes and views as in `other`, with the same Tabs in them, by name. A name, a
    /// folder or a command that isn't known here is no difference, nor are the sizes, the looks, the
    /// focus, the Tab in front and hidden Panes. Both must be normalized.
    func isArranged(as other: ProjectLayout) -> Bool {
        guard hasSameArrangement(as: other) else { return false }
        func level(_ pane: ProjectPane) -> String? { pane.logLevel == "default" ? nil : pane.logLevel }
        return zip(panes, other.panes).allSatisfy { mine, theirs in
            mine.repositoryPath == theirs.repositoryPath && mine.logPredicate == theirs.logPredicate && level(mine) == level(theirs)
                && zip(mine.tabs, theirs.tabs).allSatisfy { tab, other in RunText.title(tab.title).map { $0 == RunText.title(other.title) } ?? true }
        } && !hasTabsMoved(from: other)
    }

    /// Whether Tabs that only their folder or their command tells apart are at each other's place. One
    /// in another folder isn't moved: its shell went there.
    func hasTabsMoved(from other: ProjectLayout) -> Bool {
        let (all, allTheirs) = (panes.flatMap(\.tabs), other.panes.flatMap(\.tabs))
        guard all.count == allTheirs.count else { return false }
        let unnamed = zip(all, allTheirs).filter { RunText.title($0.title) == nil || RunText.title($0.title) != RunText.title($1.title) }
        let (mine, theirs) = (unnamed.map(\.0), unnamed.map(\.1))
        return StartupCommandText.anyMoved(from: theirs.map(\.workingDirectory), to: mine.map(\.workingDirectory))
            || StartupCommandText.anyMoved(from: theirs.map(\.commandText), to: mine.map(\.commandText))
    }
}
