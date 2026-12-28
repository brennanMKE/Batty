// CloseQuestionSheet.swift

import SwiftUI

/// Asks before a close ends a program. Return doesn't end it: the confirm
/// button isn't the default. Keep Running is, where it is offered.
struct CloseQuestionSheet: View {
    let request: PendingCloseRequest
    let onConfirm: () -> Void
    let onCancel: () -> Void
    var onKeepRunning: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(request.title)
                .font(.headline)
                .lineLimit(2)
            Text(request.message)
                .fixedSize(horizontal: false, vertical: true)
            buttons
        }
        .padding(20)
        .frame(width: request.canKeepRunning ? 440 : 360)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("close-question.sheet")
    }

    var buttons: DialogButtonRow<EmptyView> {
        DialogButtonRow(
            confirm: DialogButton("\(request.confirmTitle)", identifier: "close-question.confirm", role: .destructive, action: onConfirm),
            cancel: .cancel(identifier: "close-question.cancel", action: onCancel),
            alternative: request.canKeepRunning ? DialogButton("Keep Running", identifier: "close-question.keep", action: onKeepRunning) : nil,
            confirmIsDefault: false,
            alternativeIsDefault: true
        )
    }
}

#Preview("Tab, program") {
    if let request = PendingCloseRequest.closing(tabID: UUID(), title: "batty", activity: .running(program: "vim")) {
        CloseQuestionSheet(request: request, onConfirm: {}, onCancel: {})
    }
}

#Preview("Tab, can't tell") {
    if let request = PendingCloseRequest.closing(tabID: UUID(), title: "batty", activity: .unknown) {
        CloseQuestionSheet(request: request, onConfirm: {}, onCancel: {})
    }
}

#Preview("Remote Tab, sign-in") {
    if let request = PendingCloseRequest.closingRemote(tabID: UUID(), title: "batty", server: "gordon", activity: .running(program: "vim"), needsSignIn: true,
                                                       terminalID: "t1", bridge: ObjectIdentifier(NSObject())) {
        CloseQuestionSheet(request: request, onConfirm: {}, onCancel: {})
    }
}

private func several(_ rows: [CloseGroupDecision.Row], session: String? = nil, more: [String] = []) -> CloseQuestionSheet {
    let kind: PendingCloseRequest.Kind = session == nil ? .otherTabs(paneID: UUID(), keepingTabID: UUID()) : .session(sessionID: UUID())
    return CloseQuestionSheet(
        request: .closingSeveral(kind, title: session, tabIDs: rows.map { _ in UUID() }, decision: CloseGroupDecision(rows: rows), more: more),
        onConfirm: {}, onCancel: {})
}

#Preview("Other Tabs, local") { several([.local(.running(program: "vim")), .local(.idle)]) }

#Preview("Other Tabs, remote") {
    several([.alone(.running(program: "make"), server: RemoteServerRef(pin: "aa", name: "gordon"), needsSignIn: false), .local(.idle)])
}

#Preview("Session, mixed") {
    several([.local(.running(program: "vim")), .alone(.unknown, server: RemoteServerRef(pin: "aa", name: "gordon"), needsSignIn: false), .disconnects],
            session: "batty", more: ["Its remote terminal keeps running.", "Its reminder today at 17:00 will be cancelled."])
}

#Preview("Session, sign-in") {
    several([.alone(.running(program: "make"), server: RemoteServerRef(pin: "aa", name: "gordon"), needsSignIn: true)], session: "batty")
}

#Preview("Detach Project") {
    CloseQuestionSheet(
        request: PendingCloseRequest(kind: .detach(sessionID: UUID()), message: "batty has a Tab on this Mac that is still running a process. Detaching will end that process. Its 3 remote terminals keep running."),
        onConfirm: {}, onCancel: {}
    )
}
