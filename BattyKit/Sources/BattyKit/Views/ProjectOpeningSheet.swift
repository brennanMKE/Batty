// ProjectOpeningSheet.swift

import SwiftUI

/// Shown while a Project's server takes its time to answer.
struct ProjectOpeningSheet: View {
    let request: ProjectOpeningRequest
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityHidden(true)
                Text(request.title)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("project-opening.title")
            }
            DialogButtonRow(confirm: nil, cancel: .cancel(identifier: "project-opening.cancel", action: onCancel))
        }
        .padding(20)
        .frame(width: 360)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("project-opening")
    }
}
