// ServersListView.swift

import SwiftUI

/// The Servers popover: one row per running server, with Copy URL.
struct ServersListView: View {
    let store: AppStateStore
    /// The Window that shows the popover.
    let windowID: WindowID
    var onDismiss: () -> Void = {}

    var body: some View {
        // A popover sizes to its ideal height under an unspecified proposal, so the cap must be
        // a maxHeight on a size-hugging ScrollView; ViewThatFits would always pick the unbounded rows.
        ScrollView { rows }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: 480)
            .frame(width: 460)
            .takesTypeAhead(popover: .servers, in: { store.nsWindow(for: windowID) }, close: { onDismiss() })
    }

    private var rows: some View {
        let entries = store.servers.activeEntries
        return VStack(alignment: .leading, spacing: 0) {
            if entries.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("No servers running")
                    Text("Start one with batty server start or batty server serve.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(12)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("servers.empty")
            } else {
                ForEach(entries, id: \.id) { entry in
                    ServerRow(store: store, entry: entry)
                    if entry.id != entries.last?.id { Divider() }
                }
            }
        }
    }
}

private struct ServerRow: View {
    let store: AppStateStore
    let entry: ServerEntry

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(ServerEntryDisplay.name(for: entry))
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 6) {
                    Text(ServerEntryDisplay.address(port: entry.port))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("servers.port")
                    if let engine = ServerEntryDisplay.engineText(entry.served?.engine) {
                        Text(engine)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("servers.engine")
                    }
                    Text(ServerEntryDisplay.stateText(entry.state, isResponding: entry.isResponding, kind: entry.backend.kind))
                        .font(.caption)
                        .foregroundStyle(color(ServerEntryDisplay.tone(entry.state, isResponding: entry.isResponding)))
                        .accessibilityIdentifier("servers.state")
                }
                if let address = ServerEntryDisplay.tailnetAddress(entry.tailnetURL) {
                    HStack(spacing: 4) {
                        Text(address)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                            .help(entry.isTailnetAdopted ? String(localized: "\(address) — this mapping wasn't created by Batty") : address)
                            .accessibilityIdentifier("servers.tailnet-url")
                        Button {
                            store.copyServerTailnetURL(entry)
                        } label: {
                            Label("Copy Tailnet URL", systemImage: "doc.on.doc")
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                        .help(entry.isTailnetAdopted ? String(localized: "Copy Tailnet URL (this mapping wasn't created by Batty)") : String(localized: "Copy Tailnet URL"))
                        .accessibilityIdentifier("servers.copy-tailnet-url")
                    }
                }
                if let error = entry.tailnetError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                        .accessibilityIdentifier("servers.tailnet-error")
                }
            }
            Spacer(minLength: 8)
            Button {
                store.copyServerURL(entry)
            } label: {
                Label("Copy URL", systemImage: "doc.on.doc")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help("Copy URL")
            .accessibilityIdentifier("servers.copy-url")
            rowMenu
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("servers.row.\(entry.id.uuidString)")
    }

    private var rowMenu: some View {
        Menu {
            ServerRowMenuItems(store: store, entry: entry)
        } label: {
            Label("More", systemImage: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .labelStyle(.iconOnly)
        .fixedSize()
        .help("More")
        .accessibilityIdentifier("servers.row-menu")
    }

    private func color(_ tone: ServerEntryDisplay.Tone) -> Color {
        switch tone {
        case .neutral: .secondary
        case .good: .green
        case .warning: .orange
        case .bad: .red
        }
    }
}

/// The items of a row's menu.
struct ServerRowMenuItems: View {
    let store: AppStateStore
    let entry: ServerEntry

    var body: some View {
        Button("Open in Browser") { store.openServerInBrowser(entry) }
            .accessibilityIdentifier("servers.row.open-in-browser")
        if ServerEntryDisplay.tailnetAddress(entry.tailnetURL) != nil {
            Button("Copy Tailnet URL") { store.copyServerTailnetURL(entry) }
                .accessibilityIdentifier("servers.row.copy-tailnet-url")
            Button("Open Tailnet URL in Browser") { store.openServerTailnetURLInBrowser(entry) }
                .accessibilityIdentifier("servers.row.open-tailnet-url")
        }
        if store.serverTerminalTabID(entry) != nil {
            Button("Show Terminal") { store.showServerTerminal(entry) }
                .accessibilityIdentifier("servers.row.show-terminal")
        }
        switch ServerEntryDisplay.tailnetMenuAction(hasURL: entry.tailnetURL != nil, adopted: entry.isTailnetAdopted, offersSharing: store.tailnet.offersSharing) {
        case .share:
            Button("Share on Tailnet") { store.shareServerOnTailnet(entry) }
                .disabled(entry.isTailnetBusy)
                .accessibilityIdentifier("servers.row.tailnet-share")
        case .stop:
            Button("Stop Sharing on Tailnet") { store.stopSharingServerOnTailnet(entry) }
                .disabled(entry.isTailnetBusy)
                .accessibilityIdentifier("servers.row.tailnet-unshare")
        case .adoptedNote:
            Button("Shared on Tailnet outside Batty") {}
                .disabled(true)
                .accessibilityIdentifier("servers.row.tailnet-adopted")
        case nil:
            EmptyView()
        }
        if ServerEntryDisplay.offersStopAndRestart(kind: entry.backend.kind) {
            Divider()
            Button("Restart") { entry.restart() }
                .disabled(!entry.canRestart)
                .accessibilityIdentifier("servers.row.restart")
                .help(entry.stopRefusal ?? "")
            Button("Stop") { entry.stop() }
                .disabled(!entry.canStop)
                .accessibilityIdentifier("servers.row.stop")
                .help(entry.stopRefusal ?? "")
        } else {
            Divider()
            Button("Remove from List") { store.unshareServer(entry) }
                .accessibilityIdentifier("servers.row.unshare")
        }
    }
}
