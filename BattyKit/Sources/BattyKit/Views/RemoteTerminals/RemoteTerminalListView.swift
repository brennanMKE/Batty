// RemoteTerminalListView.swift

import SwiftUI

/// One remote terminal: its name, server, folder and state, one bordered button for
/// the safe action, and a "…" menu of the other allowed actions.
struct RemoteTerminalRow: View {
    let row: RemoteTerminalListModel.Row
    let isSelected: Bool
    let run: (RemoteTerminalListModel.Action) -> Void

    var body: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    if row.needsYou { RemoteTerminalNeedsYouMark() }
                    Text(row.name).fontWeight(.medium).lineLimit(1)
                        .foregroundStyle(row.isEnded ? .secondary : .primary)
                }
                if let detail = row.detailLine {
                    Text(detail).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Text(row.statusLine)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if let primary = row.actions.first {
                Button(row.title(for: primary)) { run(primary) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                    .accessibilityLabel(row.primaryAccessibilityLabel ?? row.title(for: primary))
                    .accessibilityIdentifier("remote-terminals.row.primary")
            }
            if row.actions.count > 1 {
                Menu("…") { moreItems }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel(RemoteTerminalListStrings.moreActionsAccessibilityLabel(name: row.name))
                .accessibilityIdentifier("remote-terminals.row.more")
            }
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 8)
        .background(isSelected ? Color.accentColor.opacity(0.15) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
        .opacity(row.isStale ? 0.6 : 1)
        .help(row.tooltip)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(row.accessibilityLabel)
        .accessibilityValue(row.accessibilityValue)
        .accessibilityIdentifier("remote-terminals.row.\(row.terminalID)")
    }

    /// The items of the "…" menu.
    var moreItems: some View {
        ForEach(row.actions.dropFirst(), id: \.self) { action in
            Button(row.title(for: action)) { run(action) }
        }
    }
}

/// Beside words that say it too.
struct RemoteTerminalNeedsYouMark: View {
    var body: some View {
        Image(systemName: "exclamationmark.circle.fill")
            .foregroundStyle(Color.accentColor)
            .accessibilityHidden(true)
    }
}
