// StorageViewMenu.swift

import BattyXPCCore
import Foundation

/// The one gate for the Storage Pane's menu and Command Palette entries
/// (`docs/feature-flags.md`).
nonisolated enum StorageViewMenu {
    static let systemImage = "internaldrive"

    static func isVisible(flags: FeatureFlags) -> Bool {
        PaneContentKind.storage.isOffered(flags: flags)
    }

    /// The Command Palette's Storage entries; none with the flag off. No key hint: the Storage
    /// split actions have no shortcut.
    @MainActor
    static func paletteCommands(flags: FeatureFlags, createPane: @escaping @MainActor (SplitDirection) -> Void) -> [PaletteCommand] {
        guard isVisible(flags: flags) else { return [] }
        return [
            PaletteCommand(
                id: "extra:storage:h",
                title: String(localized: "Split Horizontally (Storage)", comment: "Command Palette: open a Storage Pane beside the focused Pane"),
                keyHint: nil,
                action: { createPane(.horizontal) }
            ),
            PaletteCommand(
                id: "extra:storage:v",
                title: String(localized: "Split Vertically (Storage)", comment: "Command Palette: open a Storage Pane below the focused Pane"),
                keyHint: nil,
                action: { createPane(.vertical) }
            ),
        ]
    }
}
