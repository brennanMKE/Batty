// UpdatesSettingsSection.swift

import SwiftUI

/// Settings › General › Updates (#1030).
struct UpdatesSettingsSection: View {
    let model: UpdateSettingsModel

    var body: some View {
        Section("Updates") {
            Toggle("Check for updates automatically", isOn: Binding(
                get: { model.checksAutomatically },
                set: { model.setChecksAutomatically($0) }
            ))
            .accessibilityIdentifier("settings.updates.checkAutomatically")
            Toggle("Download and install updates automatically", isOn: Binding(
                get: { model.installsAutomatically },
                set: { model.setInstallsAutomatically($0) }
            ))
            .disabled(!model.allowsAutomaticInstall)
            .accessibilityIdentifier("settings.updates.installAutomatically")
            Text("Batty checks about once a day. Check for Updates… in the Batty menu works either way.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
