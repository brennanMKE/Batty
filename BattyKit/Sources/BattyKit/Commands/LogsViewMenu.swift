// LogsViewMenu.swift

import BattyXPCCore
import Foundation

/// The one gate for the Logs Pane's menu and Command Palette entries: the `remoteViews` flag
/// alone, since a local Logs Pane needs no paired server (`docs/feature-flags.md`).
nonisolated enum LogsViewMenu {
    static let systemImage = "text.alignleft"

    static func isVisible(flags: FeatureFlags) -> Bool {
        PaneContentKind.logs.isOffered(flags: flags)
    }

    /// The Command Palette's Logs entries; none with the flag off. No key hint: the Logs split
    /// actions have no shortcut.
    @MainActor
    static func paletteCommands(flags: FeatureFlags, createPane: @escaping @MainActor (SplitDirection) -> Void) -> [PaletteCommand] {
        guard isVisible(flags: flags) else { return [] }
        return [
            PaletteCommand(
                id: "extra:logs:h",
                title: String(localized: "Split Horizontally (Logs)", comment: "Command Palette: open a Logs Pane beside the focused Pane"),
                keyHint: nil,
                action: { createPane(.horizontal) }
            ),
            PaletteCommand(
                id: "extra:logs:v",
                title: String(localized: "Split Vertically (Logs)", comment: "Command Palette: open a Logs Pane below the focused Pane"),
                keyHint: nil,
                action: { createPane(.vertical) }
            ),
        ]
    }
}
