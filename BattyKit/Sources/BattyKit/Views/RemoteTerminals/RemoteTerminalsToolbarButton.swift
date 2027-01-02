// RemoteTerminalsToolbarButton.swift

import SwiftUI

struct RemoteTerminalsToolbarLabel: View {
    let tint: RemoteTerminalsTint

    var body: some View {
        let label = Label("Remote Terminals", systemImage: "network").symbolRenderingMode(.hierarchical)
        switch tint {
        case .plain: label
        case .accent: label.foregroundStyle(Color.accentColor)
        case .warning: label.foregroundStyle(Color.orange)
        }
    }
}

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

    private var reportedIsShown: Binding<Bool> { store.popoverIsShown(.remoteTerminals, $isShown, on: windowRuntime.id) }

    var body: some View {
        if let summary = Self.visibleSummary(
            flags: store.featureFlags, optIn: optIn, servers: store.remoteServerDirectory.servers,
            alwaysShow: alwaysShow, isShown: isShown, summary: { store.remoteTerminalRegistry.summary() }
        ) {
            Button {
                isShown = store.togglePopover(.remoteTerminals, isShown: isShown, on: windowRuntime.id)
            } label: {
                RemoteTerminalsToolbarLabel(tint: summary.tint)
            }
            .help(ToolbarHelpText.remoteTerminals(ShortcutsStore.shared))
            .accessibilityIdentifier("toolbar.remote-terminals")
            .accessibilityLabel("Remote Terminals")
            .accessibilityValue(RemoteTerminalGroups.accessibilityValue(active: summary.active, needsYou: summary.needsYou,
                                                                    disconnected: summary.disconnected))
            .popover(isPresented: reportedIsShown, arrowEdge: .top) {
                RemoteTerminalsPopover(store: store, windowRuntime: windowRuntime, onDismiss: { reportedIsShown.wrappedValue = false })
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
