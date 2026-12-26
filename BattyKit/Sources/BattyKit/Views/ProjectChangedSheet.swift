// ProjectChangedSheet.swift

import SwiftUI

/// Asks an Open whether the Project that its server lost comes back as it ran, or starts as it is
/// saved now. Either one shows its commands afterwards, unless they are approved.
///
/// No button is the default, and neither start takes a click at first, as in `StartAgainSheet`.
struct ProjectChangedSheet: View {
    let request: ProjectChangedRequest
    /// Whether it starts as it is saved.
    let onChoose: (Bool) -> Void
    let onCancel: () -> Void
    var clock: any SchedulingClock = SystemClock()
    /// The buttons are drawn as ones that work; tests await it.
    var onCanStart: () -> Void = {}
    @State private var canStart = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(request.title)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("project-changed.title")
            Text(request.text)
                .fixedSize(horizontal: false, vertical: true)
            DialogButtonRow(
                confirm: againButton(canStart: canStart),
                cancel: .cancel(identifier: "project-changed.cancel", action: onCancel),
                alternative: savedButton(canStart: canStart),
                confirmIsDefault: false
            )
        }
        .padding(20)
        .frame(width: 460)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("project-changed")
        .task {
            await clock.sleep(for: StartAgainSheet.restBeforeStart)
            if !Task.isCancelled { canStart = true }
        }
        .onChange(of: canStart) { onCanStart() }
    }

    func againButton(canStart: Bool) -> DialogButton {
        DialogButton("Start Again", identifier: "project-changed.start-again", isEnabled: canStart) { onChoose(false) }
    }

    func savedButton(canStart: Bool) -> DialogButton {
        DialogButton("Start as Saved", identifier: "project-changed.start-as-saved", isEnabled: canStart) { onChoose(true) }
    }
}

extension ProjectChangedRequest {
    var title: String { Self.title(project: projectName, server: serverName, ranWithoutCommands: ranWithoutCommands) }

    /// Nobody can say whether the commands were added since, or left out at the start.
    nonisolated static func title(project: String, server: String, ranWithoutCommands: Bool) -> String {
        ranWithoutCommands
            ? String(localized: "\u{201C}\(project)\u{201D} ran on \(server) without the startup commands that it has now.", comment: "Opening a Project whose server restarted; the arguments are the Project's and the server's name")
            : String(localized: "\u{201C}\(project)\u{201D} was changed since it started on \(server).", comment: "Opening a Project whose server restarted; the arguments are the Project's and the server's name")
    }

    var text: String {
        let isOne = tabCount == 1
        let again = if hadCommands {
            isOne
                ? String(localized: "Start Again brings back its Tab with the command that it had.", comment: "Opening a Project that was changed since its server restarted; Start Again is a button")
                : String(localized: "Start Again brings back its \(tabCount) Tabs with the commands that they had.", comment: "Opening a Project that was changed since its server restarted; Start Again is a button; the argument is a number")
        } else if ranWithoutCommands {
            isOne
                ? String(localized: "Start Again brings back its Tab without a command.", comment: "Opening a Project that was changed since its server restarted; Start Again is a button")
                : String(localized: "Start Again brings back its \(tabCount) Tabs without commands.", comment: "Opening a Project that was changed since its server restarted; Start Again is a button; the argument is a number")
        } else {
            isOne
                ? String(localized: "Start Again brings back its Tab in the folder that it had.", comment: "Opening a Project that was changed since its server restarted; Start Again is a button")
                : String(localized: "Start Again brings back its \(tabCount) Tabs in the folder that they had.", comment: "Opening a Project that was changed since its server restarted; Start Again is a button; the argument is a number")
        }
        return "\(again) \(String(localized: "Start as Saved starts the Project as it is now, without Tabs, names and backgrounds that you didn\u{2019}t save to it.", comment: "Opening a Project that was changed since its server restarted; Start as Saved is a button"))"
    }
}
