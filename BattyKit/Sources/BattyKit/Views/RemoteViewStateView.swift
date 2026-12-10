// RemoteViewStateView.swift

import SwiftUI

/// A view Pane's centered message when it can't show a server's data: the
/// remote views gate is closed, or the subscription stopped.
struct RemoteViewStateView: View {
    @Environment(\.openSettings) private var openSettings

    let message: String
    let offersSettings: Bool
    let identifier: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "network.slash")
                .font(.system(size: 32))
                .foregroundStyle(.secondary)
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            if offersSettings {
                Button("Open Settings\u{2026}") { openSettings() }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 220)
        .padding()
        .accessibilityIdentifier(identifier)
    }
}
