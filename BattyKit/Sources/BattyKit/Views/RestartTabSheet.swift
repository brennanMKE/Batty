// RestartTabSheet.swift

import SwiftUI

/// Asks before a Tab's startup command runs again on its server, and shows it.
///
/// No button is the default, as in `EndProjectSheet`, and for the same reasons Restart takes no
/// click at first: the sheet can come up while the user types in a terminal, or under the pointer.
struct RestartTabSheet: View {
    static let restBeforeRestart: Duration = .seconds(1)

    let request: RestartTabRequest
    /// Whether to run the command.
    let onRestart: (Bool) -> Void
    let onCancel: () -> Void
    var clock: any SchedulingClock = SystemClock()
    /// The buttons are drawn as ones that work; tests await it.
    var onCanRestart: () -> Void = {}
    @State private var canRestart = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(request.title)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("restart-tab.title")
            ForEach(request.notes, id: \.self) { note in
                Text(note)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !request.rows.isEmpty { StartupCommandList(rows: request.rows, identifier: "restart-tab.command") }
            DialogButtonRow(
                confirm: confirmButton(canRestart: canRestart),
                cancel: .cancel(identifier: "restart-tab.cancel", action: onCancel),
                alternative: request.obstacle == nil ? withoutButton(canRestart: canRestart) : nil,
                confirmIsDefault: false
            )
        }
        .padding(20)
        .frame(width: 460)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("restart-tab")
        .task {
            await clock.sleep(for: Self.restBeforeRestart)
            if !Task.isCancelled { canRestart = true }
        }
        .onChange(of: canRestart) { onCanRestart() }
    }

    func confirmButton(canRestart: Bool) -> DialogButton {
        guard request.obstacle == nil else { return withoutButton(canRestart: canRestart) }
        return DialogButton(request.isFirst ? "Start" : "Restart", identifier: "restart-tab.restart", isEnabled: canRestart) { onRestart(true) }
    }

    func withoutButton(canRestart: Bool) -> DialogButton {
        DialogButton(request.isFirst ? "Start Without Running" : "Restart Without Running", identifier: "restart-tab.without-running", isEnabled: canRestart) { onRestart(false) }
    }
}

extension RestartTabRequest {
    var title: String {
        if isFirst {
            return obstacle == nil
                ? String(localized: "Start \u{201C}\(tabName)\u{201D} on \(serverName) and run its startup command?", comment: "The arguments are a Tab's and a server's name")
                : String(localized: "Start \u{201C}\(tabName)\u{201D} on \(serverName) without its startup command?", comment: "The arguments are a Tab's and a server's name")
        }
        return obstacle == nil
            ? String(localized: "Restart \u{201C}\(tabName)\u{201D} on \(serverName) and run its startup command?", comment: "The arguments are a Tab's and a server's name")
            : String(localized: "Restart \u{201C}\(tabName)\u{201D} on \(serverName) without its startup command?", comment: "The arguments are a Tab's and a server's name")
    }

    var notes: [String] {
        var notes: [String] = []
        switch obstacle {
        case nil: break
        case .unseen: notes.append(String(localized: "The command has characters that can't be seen, so Batty doesn't run it.", comment: "Restart of a Tab: about its startup command"))
        case .tabCharacter: notes.append(String(localized: "The command has a tab character, which can't be typed on \(serverName).", comment: "Restart of a Tab: about its startup command; the argument is a server's name"))
        case .tooLong: notes.append(String(localized: "The command is too long to run on \(serverName).", comment: "Restart of a Tab: about its startup command; the argument is a server's name"))
        }
        if mayHaveRun {
            notes.append(isFirst
                ? String(localized: "The last start got no clear answer, so the command may have run already.", comment: "Before a Project starts again on a server")
                : String(localized: "The last Restart got no clear answer, so the command may have run already.", comment: "Restart of a Tab: before its startup command runs"))
        }
        return notes
    }
}

/// Startup commands with where they run, for the user to read before they do.
struct StartupCommandList: View {
    let rows: [ProjectStartupCommandRow]
    let identifier: String

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(row.label)
                            .foregroundStyle(.secondary)
                        Text(row.folder)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("$ \(row.command)")
                            .textSelection(.enabled)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("\(identifier).\(index + 1)")
                }
            }
            .font(.system(.callout, design: .monospaced))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
        }
        .frame(maxHeight: 240)
        .background(Color(nsColor: .textBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }
}
