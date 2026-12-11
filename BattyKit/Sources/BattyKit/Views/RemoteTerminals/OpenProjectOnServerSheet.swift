// OpenProjectOnServerSheet.swift

import SwiftUI

/// Open on Server's selector: one of several paired servers, preselected.
struct OpenProjectOnServerSheet: View {
    let projectName: String
    let servers: [RemoteServerRef]
    let defaultPin: String?
    let open: (RemoteServerRef) -> Void
    let dismiss: () -> Void
    @State private var selectedPin: String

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
            Text("Open \u{201C}\(projectName)\u{201D} on a Server")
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
                Button("Cancel", role: .cancel, action: dismiss)
                    .keyboardShortcut(.cancelAction)
                Button("Open", action: openAndClose)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("open-project-on-server.open")
            }
        }
        .padding(20)
        .frame(width: 380)
        .accessibilityIdentifier("open-project-on-server")
    }

    private func openAndClose() {
        let server = servers.first { $0.pin == selectedPin }
        dismiss()
        if let server { open(server) }
    }
}
