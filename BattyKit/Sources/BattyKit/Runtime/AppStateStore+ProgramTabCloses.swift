// AppStateStore+ProgramTabCloses.swift

import BattyChannelCore
import Foundation

/// `tab.close` and `session.close`: a program closes Tabs of its own server in its own Session. Closing
/// only disconnects, whoever opened the Tab; the terminal goes on running on its server. What a
/// program opened itself it can also end there, and closes with `pane.close`.
///
/// A close moves the focus as a local one does, but **never to another computer's terminal, and never
/// from a text field to a terminal**: the user's next key would go there. That holds also while the user
/// is in another app, because the key comes when they return. A text field of this Mac that has the keys
/// counts although the model says that the closing Tab has the focus.
extension AppStateStore {
    static let programTypingMoves = "the user's typing would go to another computer"
    static let programSessionIsMixed = "this Session also has other Tabs; ask the user to close it"
    /// The answer goes out on the stream that the close ends, and a close drops what still waits there.
    static let programCloseUnconfirmed = "Batty can't close this Tab from here now, because its background helper is from another version; ask the user to close it"

    func prepareProgramTabClose(_ close: ChannelTabClose, at location: WindowRuntime.BellLocation) -> ProgramChangePreparation {
        guard let pin = location.tab.remote?.server.pin, let window = window(holdingTab: location.tab.id) else { return .failed("the terminal isn't connected") }
        guard let place = programTab(close.tab, at: location) else { return .invalid("tab") }
        let (tab, pane, session) = (place.tab, place.pane, location.session)
        if !close.force, tab.needsConfirmClose { return .failed(CloseRefusal.message(scope: "tab", commands: [])) }
        guard windows.flatMap(\.sessions).flatMap(\.tree.allPanes).flatMap(\.tabs).count > 1 else { return .failed("refusing to close the app's last tab") }
        guard !typingLeaves(pin, closing: tab, in: pane, of: session, in: window) else { return .failed(Self.programTypingMoves) }

        let paneCloses = pane.tabs.count == 1
        let result = try? ChannelJSON(encoding: ChannelTabClosed(
            tabID: tab.id, paneClosed: paneCloses, sessionClosed: paneCloses && session.tree.allPanes.count == 1))
        let (tabID, force) = (tab.id, close.force)
        let closeTab: @MainActor () -> Bool = { [weak self] in
            if case .closed = self?.closeTabForXPC(id: tabID, force: force) { true } else { false }
        }
        if tab === location.tab { return .answerFirst(result, then: closeTab) }
        return .perform { finish in finish(closeTab() ? .ok(result, message: nil) : .failed(nil)) }
    }

    func prepareProgramSessionClose(_ close: ChannelSessionClose, at location: WindowRuntime.BellLocation) -> ProgramChangePreparation {
        guard let pin = location.tab.remote?.server.pin, let window = window(holdingTab: location.tab.id) else { return .failed("the terminal isn't connected") }
        let session = location.session
        let panes = session.tree.allPanes
        guard panes.allSatisfy({ pane in
            pane.kind == .terminal ? Self.visibleTabs(in: pane, pin: pin).count == pane.tabs.count : pane.source.server?.pin == pin
        }) else { return .failed(Self.programSessionIsMixed) }
        if !close.force, panes.flatMap(\.tabs).contains(where: \.needsConfirmClose) {
            return .failed(CloseRefusal.message(scope: "session", commands: []))
        }
        guard windows.flatMap(\.sessions).count > 1 else { return .failed("refusing to close the app's last session") }
        guard !typingLeaves(pin, closing: session, in: window) else { return .failed(Self.programTypingMoves) }

        let result = try? ChannelJSON(encoding: ChannelSessionClosed(
            sessionID: session.id, closedPaneIDs: panes.map(\.id),
            closedTabIDs: panes.filter { $0.kind == .terminal }.flatMap { $0.tabs.map(\.id) }))
        let (sessionID, force) = (session.id, close.force)
        return .answerFirst(result) { [weak self] in self?.closeSessionForXPC(id: sessionID, force: force) == .closed }
    }

    // MARK: - Where the focus goes

    /// Whether closing `tab` would give the focus it has in the Session in front to another computer than
    /// the server with `pin`. Behind another Session it moves no keys. Follows `PaneRuntime.removeTab`, `SplitTree.removePane` and `removeSession`.
    private func typingLeaves(_ pin: String, closing tab: TabRuntime, in pane: PaneRuntime, of session: SessionRuntime, in window: WindowRuntime) -> Bool {
        let tree = session.tree
        guard window.selectedSessionID == session.id, tree.focusedPaneID == pane.id, pane.activeTabID == tab.id, let index = pane.tabs.firstIndex(where: { $0 === tab }) else { return false }
        if pane.tabs.count > 1 {
            let left = pane.tabs.filter { $0 !== tab }
            return left[max(0, index - 1)].remote?.server.pin != pin
                || !keysAreOnServer(pin, whileFocusedIs: pane, in: window)
        }
        guard tree.allPanes.count > 1 else { return typingLeaves(pin, closing: session, in: window) }
        let next = tree.focusSuccessor(hiding: pane.id).flatMap(tree.root.findPane(id:)) ?? tree.allPanes.first { $0 !== pane }
        return next.map { takesTyping($0, from: pane, pin: pin, in: window) } ?? true
    }

    private func typingLeaves(_ pin: String, closing session: SessionRuntime, in window: WindowRuntime) -> Bool {
        guard window.selectedSessionID == session.id, let index = window.sessions.firstIndex(where: { $0 === session }) else { return false }
        let left = window.sessions.filter { $0 !== session }
        // Without a Session its window closes too, and macOS chooses which one comes next.
        let next = left.isEmpty ? windows.filter { $0 !== window }.compactMap(\.selectedSession) : [left[max(0, index - 1)]]
        return next.contains { takesTyping($0.focusedPaneAnyKind, from: session.focusedPaneAnyKind, pin: pin, in: window) }
    }

    private func takesTyping(_ next: PaneRuntime, from pane: PaneRuntime, pin: String, in window: WindowRuntime) -> Bool {
        next.kind == .terminal && (Self.computer(of: next) != pin || !keysAreOnServer(pin, whileFocusedIs: pane, in: window))
    }
}
