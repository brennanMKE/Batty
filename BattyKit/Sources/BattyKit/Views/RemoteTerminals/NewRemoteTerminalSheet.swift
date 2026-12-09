// NewRemoteTerminalSheet.swift

import SwiftUI

/// File › New Remote Terminal…: pick a paired server and, optionally, a folder.
struct NewRemoteTerminalSheet: View {
    @State var model: NewRemoteTerminalModel
    let paneID: UUID?
    let opener: (RemoteServerRef, RemoteTerminalRequest, UUID?) -> TabRuntime?
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New Remote Terminal")
                .font(.headline)
            if model.servers.count > 1 {
                Picker("Server", selection: $model.selectedPin) {
                    ForEach(model.servers, id: \.pin) { server in
                        Text(server.name).tag(Optional(server.pin))
                    }
                }
                .accessibilityIdentifier("remote-terminal-sheet.server")
            } else if let server = model.servers.first {
                Text("on \(server.name)")
                    .foregroundStyle(.secondary)
            }
            TextField("Folder", text: $model.folder, prompt: Text("Home folder"))
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("remote-terminal-sheet.folder")
                .onSubmit(openAndClose)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: dismiss)
                    .keyboardShortcut(.cancelAction)
                Button("Open", action: openAndClose)
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.selectedServer == nil)
                    .accessibilityIdentifier("remote-terminal-sheet.open")
            }
        }
        .padding(20)
        .frame(width: 380)
        .accessibilityIdentifier("remote-terminal-sheet")
    }

    private func openAndClose() {
        _ = model.open(using: opener, paneID: paneID)
        dismiss()
    }
}
