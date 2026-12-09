// RemoteTerminalListView.swift

import SwiftUI

/// Each paired server's terminals, one row each, with a primary button and
/// a "…" menu of the other allowed actions.
struct RemoteTerminalListView: View {
    let model: RemoteTerminalListModel
    let dismiss: () -> Void

    @State private var pendingClose: (row: RemoteTerminalListModel.Row, server: RemoteServerRef)?

    var body: some View {
        List {
            ForEach(model.sections) { section in
                Section(section.server.name) {
                    if let error = section.actionError {
                        Text(error).foregroundStyle(.red).font(.callout)
                    }
                    switch section.state {
                    case .loading:
                        ProgressView().controlSize(.small)
                    case .failed(let message):
                        Text(message).foregroundStyle(.secondary)
                    case .loaded(let rows) where rows.isEmpty:
                        Text("No terminals on \(section.server.name).").foregroundStyle(.secondary)
                    case .loaded(let rows):
                        ForEach(rows) { row in
                            rowView(row, server: section.server)
                        }
                    }
                }
            }
        }
        .accessibilityIdentifier("remote-terminals.list")
        .confirmationDialog(
            pendingClose.map { "End \($0.row.name) on \($0.server.name)? Its program stops." } ?? "",
            isPresented: Binding(get: { pendingClose != nil }, set: { if !$0 { pendingClose = nil } })
        ) {
            Button("Close Remote Session", role: .destructive) {
                guard let pending = pendingClose else { return }
                pendingClose = nil
                Task { await model.perform(.closeRemoteSession, row: pending.row, server: pending.server) }
            }
            Button("Cancel", role: .cancel) { pendingClose = nil }
        }
    }

    private func rowView(_ row: RemoteTerminalListModel.Row, server: RemoteServerRef) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.name).fontWeight(.medium)
                if let detail = row.detail {
                    Text(detail).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Text([row.status, row.creator].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if let primary = row.actions.first {
                Button(row.title(for: primary)) { run(primary, row: row, server: server) }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("remote-terminals.row.primary")
            }
            if row.actions.count > 1 {
                Menu("…") {
                    ForEach(row.actions.dropFirst(), id: \.self) { action in
                        Button(row.title(for: action)) { run(action, row: row, server: server) }
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityIdentifier("remote-terminals.row.more")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("remote-terminals.row.\(row.terminalID)")
    }

    private func run(_ action: RemoteTerminalListModel.Action, row: RemoteTerminalListModel.Row, server: RemoteServerRef) {
        if action == .closeRemoteSession {
            pendingClose = (row, server)
            return
        }
        Task {
            if await model.perform(action, row: row, server: server) { dismiss() }
        }
    }
}

/// Show Remote Terminals…: the list in a sheet with Refresh and Done.
struct RemoteTerminalListSheet: View {
    @State var model: RemoteTerminalListModel
    let dismiss: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Text("Remote Terminals")
                .font(.headline)
                .padding(.top, 14)
            RemoteTerminalListView(model: model, dismiss: dismiss)
                .frame(minHeight: 260)
            HStack {
                Button("Refresh") { Task { await model.refresh() } }
                    .accessibilityIdentifier("remote-terminals.refresh")
                Spacer()
                Button("Done", action: dismiss)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(14)
        }
        .frame(width: 480)
        .task { await model.load() }
    }
}
