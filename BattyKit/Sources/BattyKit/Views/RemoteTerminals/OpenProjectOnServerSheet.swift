// OpenProjectOnServerSheet.swift

import SwiftUI

/// Open on Remote's selector: one of several paired servers, preselected.
struct OpenProjectOnServerSheet: View {
    let projectName: String
    let servers: [RemoteServerRef]
    let defaultPin: String?
    let open: (RemoteServerRef) -> Void
    let dismiss: () -> Void
    @State private var selectedPin: String
    /// Return can come again while the sheet closes.
    @State private var isClosed = false

    init(projectName: String, servers: [RemoteServerRef], preselectedPin: String, defaultPin: String?,
         open: @escaping (RemoteServerRef) -> Void, dismiss: @escaping () -> Void) {
        self.projectName = projectName
        self.servers = servers
        self.defaultPin = defaultPin
        self.open = open
        self.dismiss = dismiss
        _selectedPin = State(initialValue: preselectedPin)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Open \u{201C}\(projectName)\u{201D} on a Remote")
                .font(.headline)
            Picker("Server", selection: $selectedPin) {
                ForEach(servers, id: \.pin) { server in
                    Text(server.pin == defaultPin ? "\(server.name) \u{2014} Default" : server.name).tag(server.pin)
                }
            }
            .accessibilityIdentifier("open-project-on-server.server")
            Text("This open only; the Project isn\u{2019}t changed.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: close)
                    .keyboardShortcut(.cancelAction)
                Button("Open", action: openAndClose)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("open-project-on-server.open")
            }
        }
        .padding(20)
        .frame(width: 380)
        .takesTypeAhead(inField: false)
        .accessibilityIdentifier("open-project-on-server")
    }

    private func close() {
        isClosed = true
        dismiss()
    }

    private func openAndClose() {
        guard !isClosed else { return }
        let server = servers.first { $0.pin == selectedPin }
        close()
        if let server { open(server) }
    }
}
