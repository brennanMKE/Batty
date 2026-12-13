// RemoteTerminalsToolbarButton.swift

import SwiftUI

/// The only toolbar reader of the Remote Terminals registry, so a refresh
/// re-renders this item rather than `SessionDetailView.body`. Reads the
/// registry only with the remote gate open; renders nothing otherwise.
struct RemoteTerminalsToolbarItem: View {
    let store: AppStateStore
    let windowRuntime: WindowRuntime
    /// Owned by `SessionDetailView`, so ⌘U can open the popover while the
    /// item is hidden: the open popover keeps the item shown.
    @Binding var isShown: Bool
    @AppStorage(SettingsPreference.remoteTerminalsEnabledKey) private var optIn = false
    @AppStorage(SettingsPreference.alwaysShowRemoteTerminalsKey) private var alwaysShow = SettingsPreference.defaultAlwaysShowRemoteTerminals

    var body: some View {
        if let summary = Self.visibleSummary(
            flags: store.featureFlags, optIn: optIn, servers: store.remoteServerDirectory.servers,
            alwaysShow: alwaysShow, isShown: isShown, summary: { store.remoteTerminalRegistry.summary() }
        ) {
            Button {
                isShown.toggle()
            } label: {
                Label("Remote Terminals", systemImage: "network")
                    .symbolRenderingMode(.hierarchical)
                    .modifier(AccentWhen(enabled: summary.usesAccent))
            }
            .help(ToolbarHelpText.remoteTerminals(ShortcutsStore.shared))
            .accessibilityIdentifier("toolbar.remote-terminals")
            .accessibilityLabel("Remote Terminals")
            .accessibilityValue(RemoteTerminalGroups.accessibilityValue(active: summary.active, needsYou: summary.needsYou,
                                                                    disconnected: summary.disconnected))
            .popover(isPresented: $isShown, arrowEdge: .top) {
                RemoteTerminalsPopover(store: store, windowRuntime: windowRuntime, onDismiss: { isShown = false })
            }
        }
    }

    /// The item's summary when it shows, nil when it's hidden. `summary` is
    /// only read with the gate open, so a closed gate never touches the
    /// registry.
    static func visibleSummary(flags: FeatureFlags, optIn: Bool, servers: [RemoteServerRef], alwaysShow: Bool, isShown: Bool,
                               summary: () -> RemoteTerminalRegistry.Summary) -> RemoteTerminalRegistry.Summary? {
        guard RemoteTerminalsMenu.isVisible(flags: flags, optIn: optIn, servers: servers) else { return nil }
        let summary = summary()
        let visible = RemoteTerminalsToolbarVisibility.isVisible(
            gateOpen: true, activeCount: summary.active, alwaysShow: alwaysShow, forcedOpen: isShown)
        return visible ? summary : nil
    }
}
