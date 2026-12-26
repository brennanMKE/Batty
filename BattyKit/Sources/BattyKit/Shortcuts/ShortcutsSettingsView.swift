// ShortcutsSettingsView.swift

import SwiftUI

/// Shortcuts pane: one row per `ShortcutAction`, grouped by `ShortcutSection`,
/// each with a recorder and a per-row reset button. Surfaces collisions and reserved-shortcut conflicts
/// inline beneath the offending row.
public struct ShortcutsSettingsView: View {
    private let store: ShortcutsStore
    private let flags: FeatureFlags
    private let directory: RemoteServerDirectory
    @AppStorage(SettingsPreference.remoteTerminalsEnabledKey) private var remoteOptIn = false

    public init() {
        self.init(store: .shared, flags: AppStateStore.shared.featureFlags, directory: .shared)
    }

    init(store: ShortcutsStore, flags: FeatureFlags, directory: RemoteServerDirectory) {
        self.store = store
        self.flags = flags
        self.directory = directory
    }

    public var body: some View {
        let remoteOpen = RemoteTerminalsMenu.isVisible(
            flags: flags,
            optIn: remoteOptIn,
            servers: directory.servers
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
