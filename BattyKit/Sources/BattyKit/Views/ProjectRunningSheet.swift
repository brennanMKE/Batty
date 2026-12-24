// ProjectRunningSheet.swift

import SwiftUI

/// Opening a Project that already runs in this Mac's own Belfry. A sheet and
/// not a `confirmationDialog`: there, a Cancel that answers Return no longer
/// answers Esc.
struct ProjectRunningSheet: View {
    let request: ProjectRunningRequest
    let onSeparateCopy: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(ProjectRunningRequest.title(projectName: request.projectName))
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
            Text("Batty can\u{2019}t attach to it here yet. Attach to it from another Mac, or open a separate copy, which starts its Tabs a second time.")
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                Spacer(minLength: 0)
                // Return must not start everything a second time.
                Button("Cancel", role: .cancel, action: onCancel)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("project-running.cancel")
                Button("Open a Separate Copy", action: onSeparateCopy)
                    .accessibilityIdentifier("project-running.separate-copy")
            }
        }
        .padding(20)
        .frame(width: 400)
        // A button has one shortcut, and `onExitCommand` needs the focus.
        .background {
            Button("Cancel", role: .cancel, action: onCancel)
                .keyboardShortcut(.cancelAction)
                .opacity(0)
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("project-running")
    }
}
