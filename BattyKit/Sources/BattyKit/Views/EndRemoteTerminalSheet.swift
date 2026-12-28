// EndRemoteTerminalSheet.swift

import SwiftUI

/// Asks before ending a remote terminal in which a program runs, or that others use.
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
            buttons
        }
        .padding(20)
        .frame(width: 360)
        .accessibilityIdentifier("end-remote-terminal.sheet")
    }

    var buttons: DialogButtonRow<EmptyView> {
        DialogButtonRow(
            confirm: DialogButton("End Remote Terminal", identifier: "end-remote-terminal.confirm", role: .destructive, action: onConfirm),
            cancel: .cancel(identifier: "end-remote-terminal.cancel", action: onCancel),
            confirmIsDefault: false
        )
    }
}

private func sheet(_ activity: ForegroundActivity, others: Int?, agent: String? = nil) -> EndRemoteTerminalSheet {
    EndRemoteTerminalSheet(
        request: PendingRemoteEnd(tabID: UUID(), terminalTitle: "batty", server: "gordon", others: others, activity: activity, agent: agent),
        onConfirm: {}, onCancel: {})
}

#Preview("Program") { sheet(.running(program: "vim"), others: 0) }

#Preview("Can't tell") { sheet(.unknown, others: nil) }

#Preview("Every reason") { sheet(.running(program: "claude"), others: 2, agent: "claude") }
