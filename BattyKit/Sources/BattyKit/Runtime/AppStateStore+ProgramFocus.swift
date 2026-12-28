// AppStateStore+ProgramFocus.swift

import AppKit
import BattyChannelCore
import Foundation
import GhosttyTerminal
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "AppStateStore+ProgramFocus")

/// What gets the keys in a window.
enum KeyboardHolder: Equatable {
    case terminal(tabID: UUID)
    case text
    /// The window itself, or a control that takes no text.
    case none
}

/// `pane.focus`, `tab.focus`, `session.focus`, `pane.hide` and `pane.show`, and where a program's new
/// Panes and Tabs open.
///
/// **A program never moves the user's typing from one computer to another.** A local `batty` may take
/// the focus from anything, because every program on this Mac is the user's already. A server isn't:
/// the rest of a password typed for another terminal or app would go to it. So the focus of a Window
/// moves only from the program's own server and only to something of that server, also while the user
/// is in another Window or app. Batty never comes forward for it.
extension AppStateStore {
    /// A Pane of the asking Tab's Session, and the Tab in it that something opens beside.
    struct ProgramPlace {
        let pane: PaneRuntime
        let tab: TabRuntime
    }

    /// Where `--pane` puts something: the asking Tab's own Pane, also without an id, or one that its
    /// terminal opened. Nil for any other. This Mac's own record decides. `forTab`: only a Pane that
    /// takes Tabs.
    func programPlace(_ id: String?, forTab: Bool, at location: WindowRuntime.BellLocation) -> ProgramPlace? {
        guard let askingID = location.tab.remote?.terminalID, let pin = location.tab.remote?.server.pin else { return nil }
        let own = ProgramPlace(pane: location.pane, tab: location.tab)
        guard let id, id != askingID else { return own }
        let uuid = UUID(uuidString: id)
        for pane in location.session.tree.allPanes {
            if pane.kind == .terminal {
                let opened = pane.tabs.filter { $0.openedFor == askingID && $0.remote?.server.pin == pin }
                if let tab = opened.first(where: { $0.remote?.terminalID == id }) { return ProgramPlace(pane: pane, tab: tab) }
                guard pane.id == uuid else { continue }
                if pane === location.pane { return own }
                return opened.first.map { ProgramPlace(pane: pane, tab: $0) }
            }
            guard pane.id == uuid else { continue }
            guard !forTab, pane.openedFor == askingID, pane.source.server?.pin == pin, let tab = pane.activeTab else { return nil }
            return ProgramPlace(pane: pane, tab: tab)
        }
        return nil
    }

    /// Whether the focus may go from `pane` to a new terminal of the server with `pin`: only when what
    /// is typed in `pane` goes to that server already, and not from a text field or another computer's
    /// terminal that has the Window's keys, also when the Window isn't key: it gets them back.
    func programMayTakeKeys(from pane: PaneRuntime, pin: String, in window: WindowRuntime) -> Bool {
        guard pane.kind == .terminal, Self.computer(of: pane) == pin else { return false }
        // In a Session that isn't selected, the focus moves no keys.
        guard window.selectedSession?.focusedPaneAnyKind === pane, let nsWindow = nsWindow(for: window.id) else { return true }
        return switch keyboardHolder(nsWindow) {
        case .terminal(let tabID): window.locate(tabID: tabID)?.tab.remote?.server.pin == pin
        case .text: false
        case .none: true
        }
    }

    // MARK: - Focus

    func prepareProgramFocus(_ focus: ChannelFocus, at location: WindowRuntime.BellLocation) -> ProgramChangePreparation {
        guard let server = location.tab.remote?.server,
              let window = windows.first(where: { $0.locate(tabID: location.tab.id) != nil }) else { return .failed("the terminal isn't connected") }
        let session = location.session
        let pane: PaneRuntime
        let tab: TabRuntime?
        switch focus {
        case .session:
            pane = session.focusedPaneAnyKind
            tab = pane.activeTab
        case .pane(let id):
            guard let found = programPane(id, at: location) else { return .invalid("id") }
            pane = found
            tab = pane.activeTab
        case .tab(let id):
            guard let found = programTab(id, at: location) else { return .invalid("id") }
            pane = found.pane
            tab = found.tab
        }
        let isOnServer = pane.kind == .terminal ? tab?.remote?.server.pin == server.pin : pane.source.server?.pin == server.pin
        guard isOnServer else {
            return .failed("what is in front there isn't on \(server.name), and the user's typing would go to it")
        }
        guard programMayMoveFocus(server.pin, in: window) else {
            return .failed("the user isn't typing in a terminal on \(server.name) in this Window, so the focus stays where it is")
        }
        let sessionID = session.id, paneID = pane.id
        let tabID = pane.kind == .terminal ? tab?.id : nil
        func result(changed: Bool) -> ChannelJSON? {
            try? ChannelJSON(encoding: ChannelPaneEdit(sessionID: sessionID, paneID: paneID, tabID: tabID, changed: changed))
        }
        if window.selectedSessionID == sessionID, session.tree.focusedPaneID == paneID, !pane.isHidden, pane.activeTabID == tab?.id {
            return .unchanged(result(changed: false))
        }
        let done = result(changed: true)
        let asking = location.tab.id
        // In the same turn as the preparation, so the keyboard is still where it was.
        return .perform { [weak self] finish in
            guard let self else { return finish(.failed(nil)) }
            let isFocused = switch focus {
            case .session: focusSession(id: sessionID, activates: false) == .focused
            case .pane: focusPane(id: paneID, activates: false) == .focused
            case .tab: tabID.map { self.focusTab(id: $0, activates: false) } == .focused
            }
            logger.notice("program focus: tab=\(asking, privacy: .public) pane=\(paneID, privacy: .public) focused=\(isFocused, privacy: .public)")
            finish(isFocused ? .ok(done, message: nil) : .failed(nil))
        }
    }

    /// Whether a program of the server with `pin` may move the focus of `window` to something else of
    /// that server: while the user types there, and while the user is in another app or Window, if the
    /// keys go there on coming back. Not while a popover or sheet of this Window has the keys. The same
    /// turn as for `keyboardIsOnServer`.
    private func programMayMoveFocus(_ pin: String, in window: WindowRuntime) -> Bool {
        guard let nsWindow = nsWindow(for: window.id), focusIsOnServer(pin, in: window, nsWindow) else { return false }
        guard isBattyActiveProvider(), let key = keyWindowProvider() else { return true }
        return key === nsWindow || Self.topLevelWindow(from: key) !== nsWindow
    }

    /// True only if each key the user presses now goes to a terminal of the server with `pin` in
    /// `window`, or to one of its views, which takes no text. So a program of that server may then move
    /// the focus to something else of the same server without getting a key meant for another computer.
    /// False when another app or window has the keyboard, a sheet or picker is there or on its way, or a
    /// text field is being edited. It holds only for the current turn of the main queue: check and move
    /// in the same turn, and check the target's computer too.
    func keyboardIsOnServer(_ pin: String, in window: WindowRuntime) -> Bool {
        guard isBattyActiveProvider(), let key = keyWindowProvider(), key === nsWindow(for: window.id) else { return false }
        return focusIsOnServer(pin, in: window, key)
    }

    /// Whether the keys that `nsWindow` gets when it is key go to the server with `pin`, or to one of its views.
    private func focusIsOnServer(_ pin: String, in window: WindowRuntime, _ nsWindow: NSWindow) -> Bool {
        guard !typeAhead.isHolding, nsWindow.attachedSheet == nil,
              let pane = window.selectedSession?.focusedPaneAnyKind, Self.computer(of: pane) == pin else { return false }
        return switch keyboardHolder(nsWindow) {
        case .terminal(let tabID): pane.kind == .terminal && pane.activeTabID == tabID
        case .text: false
        case .none: pane.kind != .terminal
        }
    }

    static func keyboardHolder(in window: NSWindow) -> KeyboardHolder {
        var view = window.firstResponder as? NSView
        if view is NSText { return .text }
        while let current = view {
            if let terminal = current as? AppTerminalView {
                return TerminalHostStore.shared.tabID(for: terminal).map { .terminal(tabID: $0) } ?? .text
            }
            view = current.superview
        }
        return .none
    }

    // MARK: - Hide and show

    func prepareProgramPaneVisibility(_ change: ChannelPaneVisibility, at location: WindowRuntime.BellLocation) -> ProgramChangePreparation {
        guard let pane = programPane(change.pane, at: location) else { return .invalid(change.isHidden ? "pane" : "id") }
        let (sessionID, paneID, tree) = (location.session.id, pane.id, location.session.tree)
        func result(changed: Bool) -> ChannelJSON? {
            try? ChannelJSON(encoding: ChannelPaneEdit(sessionID: sessionID, paneID: paneID, tabID: nil, changed: changed))
        }
        guard pane.isHidden != change.isHidden else { return .unchanged(result(changed: false)) }
        if change.isHidden {
            guard tree.visiblePanes.count > 1 else { return .failed("it is the Session's only visible Pane") }
            if tree.focusedPaneID == paneID, let next = tree.focusSuccessor(hiding: paneID).flatMap(tree.root.findPane(id:)),
               next.kind == .terminal, Self.computer(of: next) != typedFor(pane, at: location) {
                return .failed("the user's typing would go to another computer")
            }
        }
        let done = result(changed: true)
        return .perform { [weak self] finish in
            guard let self else { return finish(.failed(nil)) }
            let isDone = change.isHidden ? hidePaneForXPC(id: paneID) == .hidden : showPaneForXPC(id: paneID) == .shown
            finish(isDone ? .ok(done, message: nil) : .failed(nil))
        }
    }

    /// The computer that gets what the user types while `pane` has the focus. A text field is on this
    /// Mac, also one in a server's view or the Sidebar.
    private func typedFor(_ pane: PaneRuntime, at location: WindowRuntime.BellLocation) -> String? {
        if let window = windows.first(where: { $0.selectedSessionID == location.session.id }),
           let nsWindow = nsWindow(for: window.id), keyboardHolder(nsWindow) == .text { return nil }
        return Self.computer(of: pane)
    }

    // MARK: - What a request names

    /// A Pane of the asking Tab's Session: by its own id, which `list` gives, or by a terminal of the
    /// server that it holds. Nil for any other, whether it exists or not.
    private func programPane(_ id: String?, at location: WindowRuntime.BellLocation) -> PaneRuntime? {
        guard let id else { return location.pane }
        if let found = programTab(id, at: location, byTabID: false) { return found.pane }
        let uuid = UUID(uuidString: id)
        return location.session.tree.allPanes.first { $0.id == uuid }
    }

    /// A Tab on the asking Tab's server in its Session.
    private func programTab(_ id: String?, at location: WindowRuntime.BellLocation, byTabID: Bool = true) -> ProgramPlace? {
        guard let id else { return ProgramPlace(pane: location.pane, tab: location.tab) }
        guard let pin = location.tab.remote?.server.pin else { return nil }
        let places = location.session.tree.allPanes.flatMap { pane in
            Self.visibleTabs(in: pane, pin: pin).map { ProgramPlace(pane: pane, tab: $0) }
        }
        let uuid = byTabID ? UUID(uuidString: id) : nil
        return places.first { $0.tab.remote?.terminalID == id } ?? places.first { $0.tab.id == uuid }
    }

    /// The pin of the server whose terminal or view is in front in the Pane; nil for this Mac.
    private static func computer(of pane: PaneRuntime) -> String? {
        pane.kind == .terminal ? pane.activeTab?.remote?.server.pin : pane.source.server?.pin
    }
}
