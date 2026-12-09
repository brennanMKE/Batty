// ShortcutsSettingsView.swift

import SwiftUI

/// Shortcuts pane: one row per `ShortcutAction`, grouped by `ShortcutSection`,
/// each with a recorder and a per-row reset button. Surfaces collisions and reserved-shortcut conflicts
/// inline beneath the offending row.
public struct ShortcutsSettingsView: View {
    private let store = ShortcutsStore.shared
    @AppStorage(SettingsPreference.remoteTerminalsEnabledKey) private var remoteOptIn = false

    public init() {}

    public var body: some View {
        let remoteOpen = RemoteTerminalsMenu.isVisible(
            flags: AppStateStore.shared.featureFlags,
            optIn: remoteOptIn,
            servers: RemoteServerDirectory.shared.servers
        )
        let isOpen: (ShortcutGate) -> Bool = { gate in
            switch gate {
            case .remoteTerminals: remoteOpen
            }
        }
        return VStack(alignment: .leading, spacing: 12) {
            Form {
                ForEach(ShortcutSection.allCases) { section in
                    if !section.actions.isEmpty {
                        Section {
                            ForEach(ShortcutAction.visible(section.actions, isOpen: isOpen)) { action in
                                ShortcutRow(action: action, store: store, isOpen: isOpen)
                            }
                        } header: {
                            Text(verbatim: section.displayName)
                                .accessibilityIdentifier("shortcuts.section.\(section.rawValue)")
                        }
                    }
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("Reset All to Defaults") {
                    store.resetAllToDefaults()
                }
                .accessibilityIdentifier("shortcuts.resetAll")
            }
            .padding(.horizontal)
            .padding(.bottom)
        }
    }
}
