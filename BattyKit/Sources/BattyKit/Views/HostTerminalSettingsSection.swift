// HostTerminalSettingsSection.swift

import HostProtocol
import SwiftUI

/// Owns the model, so nothing host-related is built unless the section is
/// shown (flag on).
struct HostTerminalSettings: View {
    @State private var model = HostSettingsModel(agent: HostAgentController(), statusModel: .shared)

    var body: some View {
        HostTerminalSettingsSection(model: model)
            .onAppear { model.refresh() }
    }
}

/// Settings › Advanced › Terminals (#0696, behind `FeatureFlags.ptyHost`).
struct HostTerminalSettingsSection: View {
    let model: HostSettingsModel
    @State private var confirmingKill = false
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Section("Terminals") {
            if model.isEmbedded {
                Toggle("Keep terminals running when Batty quits", isOn: Binding(
                    get: { model.isOn },
                    set: { model.setEnabled($0) }
                ))
                HStack(alignment: .top) {
                    Text("New tabs run in a background helper, so quitting, crashing or updating Batty doesn't end them. This is on by default. It adds a background item: macOS shows a notification the first time and may ask for your approval in System Settings › General › Login Items.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Learn More") {
                        HelpRequest.shared.open(HelpCatalog.keepTerminalsRunningSectionID)
                        openWindow(id: "help")
                    }
                    .accessibilityIdentifier("settings.keepTerminals.help")
                }
                Text("Turning this off makes new tabs run inside Batty again. Terminals already in the helper keep running until you close them. To end them all at once, use Kill Helper… in Helper details before you turn this off.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if model.showsApprovalGuidance {
                    HStack {
                        Text("Allow \(model.appName) in System Settings › General › Login Items.")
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
                if model.isOn {
                    DisclosureGroup("Helper details") {
                        details
                    }
                }
            } else {
                Text("Not available in this build.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .confirmationDialog("Kill the terminal helper?", isPresented: $confirmingKill) {
            Button("Kill Helper", role: .destructive) { model.killHelper() }
        } message: {
            Text("Every terminal running in the helper will close.")
        }
    }

    @ViewBuilder
    private var details: some View {
        LabeledContent("Registration", value: String(describing: model.agentState))
        LabeledContent("Connection", value: Self.describe(model.statusModel.status))
        LabeledContent("App protocol", value: "\(HostProtocolVersion.current)")
        if model.statusModel.sessions.isEmpty {
            Text("No terminals in the helper.")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            ForEach(model.statusModel.sessions, id: \.id) { info in
                Text(Self.describe(info))
                    .font(.caption.monospaced())
            }
        }
        HStack {
            Button("Refresh") { model.refresh() }
            Button("Re-register Helper") { model.reRegister() }
            Button("Kill Helper…") { confirmingKill = true }
        }
        if model.showsProtocolTestingAid {
            Toggle("Pretend protocol v\(HostProtocolVersion.current + 1) (next launch)", isOn: Binding(
                get: { model.pretendNextProtocol },
                set: { model.setPretendNextProtocol($0) }
            ))
        }
    }

    static func describe(_ status: HostClient.Status) -> String {
        switch status {
        case .disabled: "Not connected"
        case .connecting: "Connecting…"
        case .connected(let pid, let version, let proto): "Helper pid \(pid), version \(version), protocol \(proto)"
        case .versionMismatch: "The terminal helper is from a different version of Batty. Running terminals keep running. Restart the helper to use the new version: this closes them."
        case .unavailable(let reason): "Unavailable: \(reason)"
        }
    }

    static func describe(_ info: HostSessionInfo) -> String {
        let state: String = switch info.state {
        case .running: "running"
        case .closing: "closing"
        case .exited(let status): "exited \(status)"
        }
        return "\(info.id.uuidString.prefix(8)) pid \(info.pid) \(info.cols)x\(info.rows) \(state) \(info.bufferedBytes)B\(info.attached ? " attached" : "")"
    }
}
