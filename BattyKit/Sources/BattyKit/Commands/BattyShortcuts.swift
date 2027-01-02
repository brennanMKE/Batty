// BattyShortcuts.swift

import AppKit
import Foundation
import OSLog
import SwiftUI

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "BattyShortcuts")

/// App-level keyboard shortcut router. Installed as an NSEvent local monitor
/// from `BattyAppDelegate` so Cmd-key shortcuts fire regardless of which view
/// holds first responder. Bypasses SwiftUI Commands + NSWindow's default
/// `performClose:` etc., which compete unpredictably with the terminal NSView.
///
/// Customizable bindings come from `ShortcutsStore.shared`. Fixed combos
/// (`Cmd-1..9`, `Cmd-Option-1..9`) are handled separately at the bottom.
@MainActor
public enum BattyShortcuts {
    /// Returns true when the event was consumed.
    public static func handle(_ event: NSEvent) -> Bool { handle(event, store: .shared) }

    static func handle(_ event: NSEvent, store appStore: AppStateStore) -> Bool {
        if CloseAllAlternateGuard.isOptionCommandW(event) {
            CloseAllAlternateGuard.applyToMainMenu(store: appStore)
        }
        // If the user is recording a new shortcut in Settings, the keystroke
        // belongs to the recorder, not to our action dispatch. Let it fall
        // through to RecorderView.performKeyEquivalent / keyDown.
        if NSApplication.shared.keyWindow?.firstResponder is RecorderView {
            return false
        }
        if appStore.typeAhead.hold(event) { return true }
        // Before the check for a content window: on macOS 26 that is the key
        // window while one of its popovers has the keyboard.
        if appStore.typeAhead.popover(for: event) != nil { return handleInPopover(event, store: appStore) }
        // The key monitor is global, so without this gate Cmd-W in the
        // Settings panel would fire `closeTab` against the background main
        // window — closing its last tab, cascading to session removal, and
        // terminating the app. Only run content-window shortcuts when a
        // registered content window is key; Settings / Help / panels are
        // excluded by not being in the NSWindow↔WindowID registry.
        guard appStore.keyWindowIsContentWindow() else { return false }

        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let chars = event.charactersIgnoringModifiers ?? ""

        if let action = action(for: event, store: appStore) {
            if !isDropped(action, event) { run(action, appStore: appStore) }
            return true
        }

        // Per-window dispatch for positional bindings targets the key window's runtime.
        guard let windowRuntime = appStore.keyWindowRuntime() else { return false }

        // Positional bindings — intentionally NOT customizable in v1.
        // The preference is read at dispatch time (rather than baked into
        // bindings registered once at launch) so the swap takes effect live.
        let cmdSwitchesSessions = currentCmdNumberTarget() == .sessions

        switch (mods, chars) {
        case ([.command], let digit) where digit.count == 1 && digit.first?.isWholeNumber == true:
            if let index = Int(digit), (1...9).contains(index) {
                if cmdSwitchesSessions {
                    windowRuntime.selectSession(at: index - 1)
                } else {
                    windowRuntime.selectTabInFocusedPane(at: index - 1)
                }
                return true
            }
            return false

        case ([.command, .option], let digit) where digit.count == 1 && digit.first?.isWholeNumber == true:
            if let index = Int(digit), (1...9).contains(index) {
                if cmdSwitchesSessions {
                    windowRuntime.selectTabInFocusedPane(at: index - 1)
                } else {
                    windowRuntime.selectSession(at: index - 1)
                }
                return true
            }
            return false

        default:
            return false
        }
    }

    /// A chord while a toolbar popover has the keyboard. Close Tab closes the
    /// popover, the commands that open a popover or the Command Palette work as
    /// ever, and so does Jump to Latest Unread Bell in the Bell Feed, which it
    /// closes. Any other isn't handled here: the popover can have a use for it,
    /// and behind it the menu bar's items for Sessions, Panes and Tabs do nothing
    /// (`AppStateStore.menuTargetWindow`). macOS's own Close and Close All don't
    /// ask that, so ⌘W and ⌥⌘W never go on to them.
    static func handleInPopover(_ event: NSEvent, store: AppStateStore, shortcuts: ShortcutsStore = .shared) -> Bool {
        guard let popover = store.typeAhead.popover(for: event) else { return false }
        func closePopover() {
            guard !isRepeat(event) else { return }
            popover.close()
            store.typeAhead.noteOpeningKey(event)
        }
        let action = action(for: event, store: store, shortcuts: shortcuts)
        let name: Notification.Name, opens: TypeAheadPopover?
        switch action {
        case .closeTab:
            closePopover()
            return true
        case .disconnectRemoteTab:
            return true
        case .jumpToLatestBell where popover.kind == .bellFeed:
            BellJumpAction.run(store: store)
            return true
        case .toggleBellFeed: (name, opens) = (.battyToggleBellFeed, .bellFeed)
        case .toggleReminders: (name, opens) = (.battyToggleReminders, .reminders)
        case .toggleRemoteTerminals: (name, opens) = (.battyToggleRemoteTerminals, .remoteTerminals)
        case .commandPalette: (name, opens) = (.battyToggleCommandPalette, nil)
        default:
            switch chord(of: event) {
            case commandW:
                closePopover()
                return true
            case optionCommandW: return true
            default: return false
            }
        }
        guard let window = store.windows.first(where: { popover.host != nil && store.nsWindow(for: $0.id) === popover.host }) else { return true }
        logger.info("dispatching action \(action?.rawValue ?? "none", privacy: .public) from a popover")
        if let opens, opens != popover.kind { popover.close() }
        // By name: on macOS 27 no content Window is key now.
        WindowCommandPost.post(name, to: window.id)
        return true
    }

    private static func action(for event: NSEvent, store: AppStateStore, shortcuts: ShortcutsStore = .shared) -> ShortcutAction? {
        chord(of: event).flatMap { action(for: $0, in: shortcuts, isOpen: store.isShortcutGateOpen) }
    }

    private static let commandW = ShortcutBinding(key: "w", modifiers: SwiftUI.EventModifiers.command.rawValue)
    private static let optionCommandW = ShortcutBinding(key: "w", modifiers: SwiftUI.EventModifiers([.command, .option]).rawValue)

    /// Whether `event` closes a popover: the Close Tab shortcut, or ⌘W, which is
    /// macOS's File › Close once the user moved Close Tab to another key.
    static func isCloseChord(_ event: NSEvent, shortcuts: ShortcutsStore = .shared) -> Bool {
        chord(of: event).map { $0 == commandW || $0 == shortcuts.binding(for: .closeTab) } ?? false
    }

    private static func chord(of event: NSEvent) -> ShortcutBinding? {
        makeCandidate(from: event, mods: event.modifierFlags.intersection(.deviceIndependentFlagsMask))
    }

    /// What a chord does: the first action of the catalog that has it, so one
    /// the user bound to a later action's default wins over that action.
    static func action(for chord: ShortcutBinding, in shortcuts: ShortcutsStore, isOpen: (ShortcutGate) -> Bool) -> ShortcutAction? {
        ShortcutAction.allCases.first { shortcuts.binding(for: $0) == chord && ShortcutAction.dispatches($0, isOpen: isOpen) }
    }

    /// A held chord would open and close the picker in turn, and would go on to
    /// close the next Tab.
    static func isDropped(_ action: ShortcutAction, _ event: NSEvent?) -> Bool {
        switch action {
        case .switchSession, .closeTab, .disconnectRemoteTab: isRepeat(event)
        default: false
        }
    }

    /// `isARepeat` raises for an event that isn't a key's.
    static func isRepeat(_ event: NSEvent?) -> Bool {
        guard let event, event.type == .keyDown else { return false }
        return event.isARepeat
    }

    private static func currentCmdNumberTarget() -> CmdNumberTarget {
        let raw = UserDefaults.standard.string(forKey: SettingsPreference.cmdNumberTargetKey)
            ?? SettingsPreference.defaultCmdNumberTarget
        return CmdNumberTarget(rawValue: raw) ?? .sessions
    }

    private static func makeCandidate(from event: NSEvent, mods: NSEvent.ModifierFlags) -> ShortcutBinding? {
        var swiftUIMods: SwiftUI.EventModifiers = []
        if mods.contains(.command)  { swiftUIMods.insert(.command) }
        if mods.contains(.option)   { swiftUIMods.insert(.option) }
        if mods.contains(.shift)    { swiftUIMods.insert(.shift) }
        if mods.contains(.control)  { swiftUIMods.insert(.control) }

        if let special = RecorderView.specialKey(forKeyCode: Int(event.keyCode)) {
            return ShortcutBinding(key: special.rawValue, modifiers: swiftUIMods.rawValue)
        }
        guard let first = event.charactersIgnoringModifiers?.first else {
            return nil
        }
        let key = String(first).lowercased()
        return ShortcutBinding(key: key, modifiers: swiftUIMods.rawValue)
    }

    private static func run(_ action: ShortcutAction, appStore: AppStateStore) {
        logger.info("dispatching action \(action.rawValue, privacy: .public)")
        // New Window is app-level; all other actions target the key window's runtime.
        if action == .newWindow {
            appStore.openWindowAction?()
            return
        }
        guard let window = appStore.keyWindowRuntime() else { return }
        perform(action, in: window, appStore: appStore)
    }

    /// The per-window half of `run`, split out because `keyWindowRuntime()`
    /// reads `NSApp.keyWindow`, which unit tests can't set.
    static func perform(_ action: ShortcutAction, in window: WindowRuntime, appStore: AppStateStore) {
        switch action {
        case .newSession:
            window.addSession()
            window.noteUserSelection()
        case .closeTab:
            // The confirm-routed close, the same one the Tab menu item and
            // the Command Palette use: a Tab in which a program runs, or
            // may run, raises `pendingCloseRequest` instead of closing. It also
            // branches on `SessionRuntime.focusedTerminalPane`, closing a
            // non-terminal focused Pane directly (#0334).
            window.requestCloseFocusedTab()
        case .newTab:
            // Kind-gated via `focusedTerminalPane`, not `focusedPane`: a
            // non-terminal pane's one TabRuntime is a structural
            // placeholder PaneView never renders — Cmd-T on a focused
            // non-terminal pane must not silently add a second invisible
            // tab nobody can see or reach.
            // A Session whose Project opens on a server creates there.
            appStore.newTabFollowingHome(in: window)
        case .newRemoteTerminal:
            switch appStore.presentNewRemoteTerminal(paneID: nil, in: window) {
            case .gateClosed:
                perform(.newTab, in: window, appStore: appStore)
            case .unavailable:
                NSSound.beep()
            case .presented:
                break
            }
        case .createRemoteTerminal:
            if appStore.createRemoteTerminal(in: window) == .unavailable {
                NSSound.beep()
            }
        case .newLocalTab:
            appStore.newLocalTab(in: window)
        case .takeControl:
            if !appStore.performRemoteControl(.takeControl, in: window) { NSSound.beep() }
        case .observeOnly:
            if !appStore.performRemoteControl(.observeOnly, in: window) { NSSound.beep() }
        case .retryRemoteTab:
            if !appStore.retryRemoteTab(in: window) { NSSound.beep() }
        case .forgetRemoteTerminal:
            if appStore.forgetRemoteTab(in: window) == nil { NSSound.beep() }
        case .endRemoteTerminal:
            if appStore.requestEndRemoteTerminal(in: window) == nil { NSSound.beep() }
        case .disconnectRemoteTab:
            // Consumed on a local Tab too, so ⌥⌘W never reaches File ›
            // Close All while Remote Terminals is on.
            if !appStore.disconnectRemoteTab(in: window) { NSSound.beep() }
        case .reconnectLastRemoteTerminal:
            if appStore.reconnectLastRemoteTerminal(in: window) == nil { NSSound.beep() }
        case .splitHorizontal:
            appStore.splitFollowingHome(in: window, direction: .horizontal)
        case .splitVertical:
            appStore.splitFollowingHome(in: window, direction: .vertical)
        case .splitFullHeightColumn:
            if let tree = window.selectedSession?.tree {
                tree.splitFullDimension(direction: .horizontal, inheritingFrom: tree.focusedPane)
            }
        case .splitFullWidthRow:
            if let tree = window.selectedSession?.tree {
                tree.splitFullDimension(direction: .vertical, inheritingFrom: tree.focusedPane)
            }
        // #0331: creates a typed Pane split off the focused Pane. No
        // terminal-vs-non-terminal gate needed here (unlike the Tab-scoped
        // cases below) — splitting works the same regardless of what kind
        // the focused Pane already is, exactly like the existing
        // `splitHorizontal`/`splitVertical` cases above.
        case .splitHorizontalGitStatus:
            window.createPane(kind: .gitStatus, direction: .horizontal)
        case .splitVerticalGitStatus:
            window.createPane(kind: .gitStatus, direction: .vertical)
        case .splitHorizontalProcessStatus:
            window.createPane(kind: .processStatus, direction: .horizontal)
        case .splitVerticalProcessStatus:
            window.createPane(kind: .processStatus, direction: .vertical)
        case .splitHorizontalLMStudioDashboard:
            window.createPane(kind: .lmStudioDashboard, direction: .horizontal)
        case .splitVerticalLMStudioDashboard:
            window.createPane(kind: .lmStudioDashboard, direction: .vertical)
        case .splitHorizontalSystemMetrics:
            window.createPane(kind: .systemMetrics, direction: .horizontal)
        case .splitVerticalSystemMetrics:
            window.createPane(kind: .systemMetrics, direction: .vertical)
        case .focusPaneLeft:
            window.focusPane(adjacent: .left)
        case .focusPaneRight:
            window.focusPane(adjacent: .right)
        case .focusPaneUp:
            window.focusPane(adjacent: .up)
        case .focusPaneDown:
            window.focusPane(adjacent: .down)
        case .previousTab:
            window.selectPreviousTabInFocusedPane()
        case .nextTab:
            window.selectNextTabInFocusedPane()
        case .toggleSidebar:
            NotificationCenter.default.post(name: .battyToggleSidebar, object: nil)
        case .toggleBellFeed:
            NotificationCenter.default.post(name: .battyToggleBellFeed, object: nil)
        case .commandPalette:
            NotificationCenter.default.post(name: .battyToggleCommandPalette, object: nil)
        case .openQuickly:
            NotificationCenter.default.post(name: .battyToggleOpenQuickly, object: nil)
        case .switchSession:
            NotificationCenter.default.post(name: .battyToggleSessionPicker, object: nil)
        case .layoutPicker:
            NotificationCenter.default.post(name: .battyToggleLayoutPicker, object: nil)
        case .themeSelector:
            NotificationCenter.default.post(name: .battyToggleThemeSelector, object: nil)
        case .exitShell:
            ExitDispatcher.sendExit(store: appStore)
        case .resizeSplitLeft:
            window.selectedSession?.tree.resizeFocusedSplit(.left)
        case .resizeSplitRight:
            window.selectedSession?.tree.resizeFocusedSplit(.right)
        case .resizeSplitUp:
            window.selectedSession?.tree.resizeFocusedSplit(.up)
        case .resizeSplitDown:
            window.selectedSession?.tree.resizeFocusedSplit(.down)
        case .remindMe:
            if let session = window.selectedSession {
                ReminderActions.openBar(
                    for: session, in: window, store: appStore,
                    windowHasAttachedSheet: appStore.windowHasAttachedSheet(window.id))
            }
        case .toggleReminders:
            NotificationCenter.default.post(name: .battyToggleReminders, object: nil)
        case .toggleRemoteTerminals:
            NotificationCenter.default.post(name: .battyToggleRemoteTerminals, object: nil)
        case .toggleSidebarStyle:
            NotificationCenter.default.post(name: .battyToggleSidebarStyle, object: nil)
        case .jumpToLatestBell:
            BellJumpAction.run(store: appStore)
        case .newWindow:
            // Already handled above; unreachable.
            break
        }
    }
}
