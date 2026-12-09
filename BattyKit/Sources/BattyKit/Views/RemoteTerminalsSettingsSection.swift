// RemoteTerminalsSettingsSection.swift

import BattyXPCCore
import SwiftUI

/// Owns the model, so nothing gateway-related is built unless the section is
/// shown (flag on).
struct RemoteTerminalsSettings: View {
    @State private var model: RemoteTerminalsSettingsModel

    init(flags: FeatureFlags) {
        _model = State(initialValue: RemoteTerminalsSettingsModel(agent: GatewayAgentController(), statusModel: .shared, flags: flags))
    }

    var body: some View {
        RemoteTerminalsSettingsSection(model: model)
            .onAppear { model.refresh() }
    }
}

struct RemoteTerminalsSettingsSection: View {
    let model: RemoteTerminalsSettingsModel

    var body: some View {
        Section("Remote Terminals (Preview)") {
            if model.isEmbedded {
                Toggle("Open terminals on other Macs", isOn: Binding(
                    get: { model.isOn },
                    set: { model.setEnabled($0) }
                ))
                .accessibilityIdentifier("settings.remoteTerminals.enabled")
                Text("Lets this Mac open terminals on other Macs you pair with. Turning it on starts a background helper, and macOS may show a background item notification.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if model.isOn {
                    if model.showsApprovalGuidance {
                        HStack {
                            Text("Allow Batty Beta in System Settings › General › Login Items.")
                                .font(.caption)
                            Spacer()
                            Button("Open Login Items") { model.openLoginItems() }
                        }
                    }
                    if let error = model.lastError {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                    if let line = RemoteTerminalsSettingsModel.keyLine(for: model.statusModel.status) {
                        Text(line)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("settings.remoteTerminals.key")
                    }
                }
            } else {
                Text("Not available in this build.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
