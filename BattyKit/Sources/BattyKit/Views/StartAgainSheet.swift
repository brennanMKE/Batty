// StartAgainSheet.swift

import SwiftUI

/// Asks before the startup commands of a Project that its server lost run again, and shows them.
///
/// No button is the default, and Start Again takes no click at first, for the reasons that
/// `RestartTabSheet` has. It doesn't take what was typed before it either.
struct StartAgainSheet: View {
    static let restBeforeStart: Duration = .seconds(1)

    let request: StartAgainRequest
    /// Whether to run the commands.
    let onStart: (Bool) -> Void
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
                .accessibilityIdentifier("start-again.title")
            ForEach(request.notes, id: \.self) { note in
                Text(note)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !request.rows.isEmpty { StartupCommandList(rows: request.rows, identifier: "start-again.command") }
            DialogButtonRow(
                confirm: confirmButton(canStart: canStart),
                cancel: .cancel(identifier: "start-again.cancel", action: onCancel),
                alternative: request.obstacle == nil ? withoutButton(canStart: canStart) : nil,
                confirmIsDefault: false
            )
        }
        .padding(20)
        .frame(width: 460)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("start-again")
        .task {
            await clock.sleep(for: Self.restBeforeStart)
            if !Task.isCancelled { canStart = true }
        }
        .onChange(of: canStart) { onCanStart() }
    }

    func confirmButton(canStart: Bool) -> DialogButton {
        guard request.obstacle == nil else { return withoutButton(canStart: canStart) }
        return DialogButton("Start Again", identifier: "start-again.start", isEnabled: canStart) { onStart(true) }
    }

    func withoutButton(canStart: Bool) -> DialogButton {
        DialogButton("Start Without Running", identifier: "start-again.without-running", isEnabled: canStart) { onStart(false) }
    }
}

extension StartAgainRequest {
    var title: String {
        switch (obstacle == nil, commandCount) {
        case (true, 1): String(localized: "Start \u{201C}\(projectName)\u{201D} again on \(serverName) and run its startup command?", comment: "The arguments are a Project's and a server's name")
        case (true, _): String(localized: "Start \u{201C}\(projectName)\u{201D} again on \(serverName) and run \(commandCount) startup commands?", comment: "The arguments are a Project's and a server's name and a number")
        case (false, 1): String(localized: "Start \u{201C}\(projectName)\u{201D} again on \(serverName) without its startup command?", comment: "The arguments are a Project's and a server's name")
        case (false, _): String(localized: "Start \u{201C}\(projectName)\u{201D} again on \(serverName) without its startup commands?", comment: "The arguments are a Project's and a server's name")
        }
    }

    var notes: [String] {
        let back = switch (tabCount, unshownCount) {
        case (1, 0): String(localized: "Its Tab comes back in its place. What ran in it and its output are gone.", comment: "Before a Project starts again on a server that restarted")
        case (1, _): String(localized: "Its Tab comes back. What ran in it and its output are gone.", comment: "Before a Project starts again on a server that restarted")
        case (_, 0): String(localized: "All \(tabCount) Tabs come back in their places. What ran in them and their output are gone.", comment: "Before a Project starts again on a server that restarted; the argument is a number")
        default: String(localized: "All \(tabCount) Tabs come back. What ran in them and their output are gone.", comment: "Before a Project starts again on a server that restarted; the argument is a number")
        }
        var notes = [back]
        if tabCount > 1, unshownCount > 0 {
            notes.append(unshownCount == 1
                ? String(localized: "1 of them isn't open here now, and comes back at the end of the first terminal Pane.", comment: "Before a Project starts again on a server: about its Tabs")
                : String(localized: "\(unshownCount) of them aren't open here now, and come back at the end of the first terminal Pane.", comment: "Before a Project starts again on a server: about its Tabs; the argument is a number"))
        }
        switch (obstacle, commandCount) {
        case (nil, _): break
        case (.unseen, 1): notes.append(String(localized: "The command has characters that can't be seen, so Batty doesn't run it.", comment: "Restart of a Tab: about its startup command"))
        case (.unseen, _): notes.append(String(localized: "A command has characters that can't be seen, so Batty runs none of them.", comment: "Before a Project starts again on a server: about its startup commands"))
        case (.tabCharacter, 1): notes.append(String(localized: "The command has a tab character, which can't be typed on \(serverName).", comment: "Restart of a Tab: about its startup command; the argument is a server's name"))
        case (.tabCharacter, _): notes.append(String(localized: "A command has a tab character, which can't be typed on \(serverName), so Batty runs none of them.", comment: "Before a Project starts again on a server: about its startup commands; the argument is a server's name"))
        case (.tooLong, 1): notes.append(String(localized: "The command is too long to run on \(serverName).", comment: "Restart of a Tab: about its startup command; the argument is a server's name"))
        case (.tooLong, _): notes.append(String(localized: "A command is too long to run on \(serverName), so Batty runs none of them.", comment: "Before a Project starts again on a server: about its startup commands; the argument is a server's name"))
        }
        if mayHaveRun {
            notes.append(commandCount == 1
                ? String(localized: "The last start got no clear answer, so the command may have run already.", comment: "Before a Project starts again on a server")
                : String(localized: "The last start got no clear answer, so the commands may have run already.", comment: "Before a Project starts again on a server"))
        }
        return notes
    }
}
