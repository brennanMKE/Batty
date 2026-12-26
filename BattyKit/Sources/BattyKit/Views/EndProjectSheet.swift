// EndProjectSheet.swift

import SwiftUI

/// Asks before all terminals of a running Project end, and names them.
///
/// Neither button is the default, so Return does nothing: the sheet can come up while the user types
/// in a terminal, and no key meant for a terminal may ever answer it. For the same reason it must
/// not take over what was typed while it opened.
///
/// It can also come up under the pointer: in place of the sheet that waits for the server, whose
/// Cancel is where End is here, or again after a click on End. So End takes no click at first.
struct EndProjectSheet: View {
    static let rowsWithoutScrolling = 6
    static let listHeight: CGFloat = 250
    /// Until End can be clicked.
    static let restBeforeEnd: Duration = .seconds(1)

    let request: EndProjectRequest
    let onConfirm: () -> Void
    let onCancel: () -> Void
    /// Ends nothing.
    var onUpdateProject: () -> Void = {}
    var clock: any SchedulingClock = SystemClock()
    /// End is drawn as one that works; tests await it.
    var onCanEnd: () -> Void = {}
    @State private var canEnd = false

    private var summary: ProjectEndSummary { request.summary }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(summary.title)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("end-project.title")
            if let note = summary.note(request.reason) {
                Text(note)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("end-project.note")
            }
            Text(summary.message)
                .fixedSize(horizontal: false, vertical: true)
            if summary.rows.count > Self.rowsWithoutScrolling {
                ScrollView { rows }
                    .frame(height: Self.listHeight)
                    .background(Color(nsColor: .textBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            } else {
                rows
                    .background(Color(nsColor: .textBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            ForEach(summary.remarks, id: \.self) { remark in
                Text(remark)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let unsaved = summary.unsavedRemark {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(unsaved)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("end-project.unsaved")
                    Button("Update Project\u{2026}", action: onUpdateProject)
                        .controlSize(.small)
                        .accessibilityIdentifier("end-project.update")
                }
            }
            DialogButtonRow(
                confirm: confirmButton(canEnd: canEnd),
                cancel: .cancel(identifier: "end-project.cancel", action: onCancel),
                confirmIsDefault: false
            )
        }
        .padding(20)
        .frame(width: 440)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("end-project")
        .task {
            await clock.sleep(for: Self.restBeforeEnd)
            if !Task.isCancelled { canEnd = true }
        }
        .onChange(of: canEnd) { onCanEnd() }
    }

    func confirmButton(canEnd: Bool) -> DialogButton {
        DialogButton("\(summary.confirmTitle)", identifier: "end-project.confirm", role: .destructive, isEnabled: canEnd, action: onConfirm)
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(summary.rows.enumerated()), id: \.element.id) { index, row in
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.name)
                        .fontWeight(.medium)
                    if let detail = row.detail {
                        Text(detail)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("end-project.terminal.\(index + 1)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
    }
}
