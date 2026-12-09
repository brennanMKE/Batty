// RemoteTerminalsSettingsSection.swift

import SwiftUI

struct RemoteTerminalsSettings: View {
    @State private var model = RemoteTerminalsSettingsModel()

    var body: some View {
        Section("Remote Terminals (Preview)") {
            Toggle("Open terminals on other Macs", isOn: Binding(
                get: { model.isOn },
                set: { model.setEnabled($0) }
            ))
            .accessibilityIdentifier("settings.remoteTerminals.enabled")
            Text("Lets this Mac open terminals on other Macs you pair with. Turning it on starts a background helper, and macOS may show a background item notification.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
