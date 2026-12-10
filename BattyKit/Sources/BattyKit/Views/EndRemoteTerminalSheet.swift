// EndRemoteTerminalSheet.swift

import SwiftUI

/// Asks before ending a remote terminal other clients may be viewing.
/// Return doesn't end it: the confirm button isn't the default.
struct EndRemoteTerminalSheet: View {
    let request: PendingRemoteEnd
    let onConfirm: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(request.title).font(.headline)
            Text(request.message)
                .fixedSize(horizontal: false, vertical: true)
            DialogButtonRow(
                confirm: DialogButton("End Remote Terminal", identifier: "end-remote-terminal.confirm", role: .destructive, action: onConfirm),
                cancel: .cancel(identifier: "end-remote-terminal.cancel", action: onCancel),
                confirmIsDefault: false
            )
        }
        .padding(20)
        .frame(width: 360)
        .accessibilityIdentifier("end-remote-terminal.sheet")
    }
}
