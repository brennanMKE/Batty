// CloseAllAlternateGuard.swift

import AppKit

/// While Remote Terminals is on, ⌥⌘W is End Remote Terminal, so AppKit's
/// File › Close All alternate (also ⌥⌘W) is hidden: the menu never has two
/// items on one key, and the chord never closes every Window. With the gate
/// closed it is shown again, so nothing changes.
@MainActor
public enum CloseAllAlternateGuard {
    /// Matched by key rather than selector: the selector SwiftUI's File menu
    /// uses for Close All isn't documented. Only alternates are touched, so
    /// Batty's own End Remote Terminal item is never hidden.
    static func apply(to menu: NSMenu, gateOpen: Bool) {
        for item in menu.items {
            if item.isAlternate, item.keyEquivalent == "w",
               item.keyEquivalentModifierMask.intersection(.deviceIndependentFlagsMask) == [.command, .option],
               item.isHidden != gateOpen {
                item.isHidden = gateOpen
            }
            if let submenu = item.submenu { apply(to: submenu, gateOpen: gateOpen) }
        }
    }

    static func applyToMainMenu(store: AppStateStore) {
        guard let menu = NSApp.mainMenu else { return }
        apply(to: menu, gateOpen: store.isShortcutGateOpen(.remoteTerminals))
    }

    private static var observer: NSObjectProtocol?

    /// Re-applies whenever a menu opens; the key monitor re-applies before
    /// each ⌥⌘W, so a chord typed with the menu never opened is covered too.
    public static func install(store: AppStateStore) {
        guard observer == nil else { return }
        applyToMainMenu(store: store)
        observer = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak store] _ in
            MainActor.assumeIsolated {
                guard let store else { return }
                applyToMainMenu(store: store)
            }
        }
    }

    static func isOptionCommandW(_ event: NSEvent) -> Bool {
        event.type == .keyDown
            && event.modifierFlags.intersection(.deviceIndependentFlagsMask) == [.command, .option]
            && event.charactersIgnoringModifiers?.lowercased() == "w"
    }
}
