// RemoteViewUnavailableView.swift

import SwiftUI

struct RemoteViewUnavailableView: View {
    let content: RemoteViewUnavailablePaneContent

    var body: some View {
        VStack(spacing: 8) {
            Spacer(minLength: 0)
            Image(systemName: "network.slash")
                .font(.system(size: 32))
                .foregroundStyle(.secondary)
            title
                .font(.title3.weight(.semibold))
                .multilineTextAlignment(.center)
            message
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("remote-view-unavailable.\(content.kind.rawValue)")
    }

    private var title: Text {
        if content.kind == .processStatus {
            Text("Process Status Can’t Read \(content.server.name) Yet")
        } else {
            Text("Git Status Can’t Read \(content.server.name) Yet")
        }
    }

    private var message: Text {
        if content.kind == .processStatus {
            Text("This view follows only this Mac’s processes for now. Split it from a local Tab to follow a process.")
        } else {
            Text("This view reads only this Mac for now. Split it from a local Tab to see a repository.")
        }
    }
}
