// RemoteViewRestoringView.swift

import SwiftUI

/// A restored view Pane that reads a server, before it can: connecting while
/// the paired servers load, why they can't be loaded, or not paired once they don't list it.
struct RemoteViewRestoringView: View {
    let content: RemoteViewRestoringPaneContent
    let serverName: String

    var body: some View {
        switch content.state {
        case .waiting:
            VStack(spacing: 8) {
                ProgressView()
                Text(RemoteViewStatusText.connecting(server: serverName))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 220)
            .padding()
            .accessibilityIdentifier("remote-view-restoring.\(content.kind.rawValue)")
        case .cantLoad(let message):
            RemoteViewStateView(message: message, offersSettings: true,
                                identifier: "remote-view-restoring.\(content.kind.rawValue)")
        case .notPaired:
            RemoteViewStateView(message: RemoteViewStatusText.restoredNotPaired(), offersSettings: true,
                                identifier: "remote-view-restoring.\(content.kind.rawValue)")
        }
    }
}
