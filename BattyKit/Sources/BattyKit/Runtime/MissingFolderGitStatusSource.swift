// MissingFolderGitStatusSource.swift

import Foundation

/// A local Git Status Pane whose folder isn't on this Mac: a remote
/// Project opened where its folder is missing, or that names none. Reports the folder as missing
/// and nothing else.
@MainActor
final class MissingFolderGitStatusSource: GitStatusSource {
    private let missingPath: String
    private var onState: (@MainActor (GitStatusPaneState) -> Void)?
    private var isPaused = true
    private var isStopped = false

    /// A Pane for `path`, which is `Project.noLocalFolderPath` when the Project
    /// names no folder on this Mac. Not an empty path: a Pane with one takes
    /// the first folder a Tab reports.
    static func content(path: String) -> GitStatusPaneContent {
        GitStatusPaneContent(directoryPath: path, source: MissingFolderGitStatusSource(path: (path as NSString).abbreviatingWithTildeInPath))
    }

    init(path: String) {
        missingPath = path
    }

    func start(path: String, paused: Bool, onState: @escaping @MainActor (GitStatusPaneState) -> Void, onRefreshing: @escaping @MainActor (Bool) -> Void) {
        self.onState = onState
        isPaused = paused
        deliver()
    }

    func setPaused(_ paused: Bool) {
        guard isPaused != paused else { return }
        isPaused = paused
        deliver()
    }

    func refresh() async {
        deliver()
    }

    func retarget(path: String) {}

    func stop() {
        isStopped = true
        onState = nil
    }

    func diff(atPath path: String, entry: GitStatusFileEntry, staged: Bool) async -> GitDiffPeek {
        .unavailable(nil)
    }

    private func deliver() {
        guard !isPaused, !isStopped else { return }
        onState?(.folderMissing(path: missingPath))
    }
}
