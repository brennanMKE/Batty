// AppStateStore+ProjectRemoteApply.swift

import AppKit
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "AppStateStore+ProjectRemoteApply")

extension AppStateStore {
    /// Applies Shared Project changes synced from another Mac to the open
    /// Sessions of those Projects, by the same rules as a local Save, but a
    /// Session's own title stays. Not a
    /// user action, so it never reaches the shared image folder.
    func applyRemoteProjectChanges(_ changes: [ProjectRemoteChange]) {
        applyRemoteProjectChanges(changes, isDark: NSApp?.effectiveAppearance.isDark ?? true)
    }

    func applyRemoteProjectChanges(_ changes: [ProjectRemoteChange], isDark: Bool) {
        // Each Mac retags only its own terminals, so a synced rename is fixed
        // here too, whether or not the Project is open.
        for change in changes where change.previous.name != change.merged.name {
            retagRemoteProjectTerminals(projectID: change.merged.id, from: change.previous.name, to: change.merged.name)
        }
        let open = openProjectIDs
        for change in changes where open.contains(change.merged.id) {
            logger.info("applying synced change to open Sessions of project id=\(change.merged.id, privacy: .public)")
            applyProjectSave(previous: change.previous, saved: change.merged, isDark: isDark, userInitiated: false)
        }
    }
}
