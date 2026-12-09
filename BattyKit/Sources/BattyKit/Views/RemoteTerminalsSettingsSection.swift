// RemoteTerminalsSettingsSection.swift

import BattyXPCCore
import SwiftUI

/// Owns the model, so nothing gateway-related is built unless the section is
/// shown (flag on).
struct RemoteTerminalsSettings: View {
    @State private var model: RemoteTerminalsSettingsModel
    @State private var servers: RemoteServersModel

    init(flags: FeatureFlags) {
        _model = State(initialValue: RemoteTerminalsSettingsModel(agent: GatewayAgentController(), statusModel: .shared, flags: flags))
        _servers = State(initialValue: RemoteServersModel())
    }

    var body: some View {
        RemoteTerminalsSettingsSection(model: model, servers: servers)
            .onAppear { model.refresh() }
    }
}

struct RemoteTerminalsSettingsSection: View {
    let model: RemoteTerminalsSettingsModel
    let servers: RemoteServersModel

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
                            Text(model.approvalGuidance)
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
                    RemoteServersList(servers: servers)
                        // Loads when the gateway's status flips to connected (an event), never from body.
                        .task(id: model.isGatewayConnected) {
                            if model.isGatewayConnected { await servers.reload() }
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

private enum RemoteServerSheet: Identifiable {
    case add
    case rename(RemoteServersModel.Row)

    var id: String {
        switch self {
        case .add: "add"
        case .rename(let row): "rename-\(row.pin)"
        }
    }
}

struct RemoteServersList: View {
    let servers: RemoteServersModel
    @State private var sheet: RemoteServerSheet?
    @State private var removing: RemoteServersModel.Row?

    var body: some View {
        Text("Paired Servers")
            .font(.headline)
        if servers.servers.isEmpty {
            Text("No paired servers. Add one with its address; it must have pairing open.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        ForEach(servers.servers) { row in
            RemoteServerRow(
                row: row,
                check: servers.checkResults[row.pin],
                onRename: { sheet = .rename(row) },
                onCheck: { Task { await servers.check(pin: row.pin) } },
                onRemove: { removing = row }
            )
        }
        if let error = servers.loadError {
            Text(error)
                .font(.caption)
                .foregroundStyle(.red)
        }
        Button("Add Server…") { sheet = .add }
            .accessibilityIdentifier("settings.remoteTerminals.addServer")
            .sheet(item: $sheet) { sheet in
                switch sheet {
                case .add: RemoteServerAddSheet(servers: servers)
                case .rename(let row): RemoteServerRenameSheet(servers: servers, row: row)
                }
            }
            .confirmationDialog(
                "Remove \(removing?.shortName ?? "server")?",
                isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                presenting: removing
            ) { row in
                Button("Remove", role: .destructive) { Task { await servers.remove(pin: row.pin) } }
                Button("Cancel", role: .cancel) {}
            } message: { row in
                Text("This Mac will no longer be able to open terminals on \(row.shortName). Terminals there keep running.")
            }
    }
}

private struct RemoteServerRow: View {
    let row: RemoteServersModel.Row
    let check: RemoteServersModel.CheckResult?
    let onRename: () -> Void
    let onCheck: () -> Void
    let onRemove: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.shortName)
                    .font(.headline)
                Group {
                    if let hostLine = row.hostLine { Text(hostLine) }
                    if let date = row.lastConnectedAt {
                        Text("Last connected \(date, format: .relative(presentation: .named))")
                    } else {
                        Text("Never connected")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                switch check {
                case .ok(let line):
                    Text(line).font(.caption)
                case .failed(let line):
                    Text(line).font(.caption).foregroundStyle(.red)
                case nil:
                    EmptyView()
                }
            }
            Spacer()
            Menu("Actions") {
                Button("Rename…", action: onRename)
                Button("Check", action: onCheck)
                Button("Remove…", role: .destructive, action: onRemove)
            }
            .fixedSize()
        }
        .accessibilityIdentifier("settings.remoteTerminals.server.\(row.pin.prefix(8))")
    }
}

private struct RemoteServerAddSheet: View {
    let servers: RemoteServersModel
    @Environment(\.dismiss) private var dismiss
    @State private var draft: RemoteServerDraft
    @State private var error: String?
    @State private var isWorking = false

    init(servers: RemoteServersModel) {
        self.servers = servers
        _draft = State(initialValue: RemoteServerDraft(port: String(servers.defaultPort)))
    }

    var body: some View {
        Form {
            TextField("Name", text: Binding(
                get: { draft.shortName },
                set: { text in
                    draft.shortName = text.lowercased()
                    draft.shortNameEdited = true
                }
            ))
            .accessibilityIdentifier("settings.remoteTerminals.add.name")
            TextField("Address", text: Binding(
                get: { draft.host },
                set: { text in
                    draft.host = text
                    refreshName()
                }
            ), prompt: Text("gordon.tail1234.ts.net or localhost"))
            .accessibilityIdentifier("settings.remoteTerminals.add.host")
            TextField("Port", text: Binding(
                get: { draft.port },
                set: { text in
                    draft.port = text
                    refreshName()
                }
            ))
            .accessibilityIdentifier("settings.remoteTerminals.add.port")
            if let error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Add") { add() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(isWorking || !canAdd)
                    .accessibilityIdentifier("settings.remoteTerminals.add.confirm")
            }
        }
        .padding()
        .frame(minWidth: 380)
    }

    private var canAdd: Bool {
        if case .success = draft.parsedAddress() { return true }
        return false
    }

    /// From a field's setter: the user typed.
    private func refreshName() {
        draft.refreshSuggestedName(localHostName: servers.localHostName, betaPort: RemoteServerDefaults.betaAPIPort, taken: servers.takenNames)
    }

    private func add() {
        isWorking = true
        Task {
            let message = await servers.addServer(draft)
            isWorking = false
            if let message {
                error = message
            } else {
                dismiss()
            }
        }
    }
}

private struct RemoteServerRenameSheet: View {
    let servers: RemoteServersModel
    let row: RemoteServersModel.Row
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var error: String?
    @State private var isWorking = false

    init(servers: RemoteServersModel, row: RemoteServersModel.Row) {
        self.servers = servers
        self.row = row
        _name = State(initialValue: row.shortName)
    }

    var body: some View {
        Form {
            TextField("Name", text: Binding(get: { name }, set: { name = $0.lowercased() }))
                .accessibilityIdentifier("settings.remoteTerminals.rename.name")
            if let error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Rename") { rename() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(isWorking || name.isEmpty)
            }
        }
        .padding()
        .frame(minWidth: 320)
    }

    private func rename() {
        isWorking = true
        Task {
            let message = await servers.rename(pin: row.pin, to: name)
            isWorking = false
            if let message {
                error = message
            } else {
                dismiss()
            }
        }
    }
}
