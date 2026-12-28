// CloseAllAlternateGuard.swift

import AppKit

/// While Remote Terminals is on, ⌥⌘W is Disconnect, so AppKit's File › Close
/// All alternate (also ⌥⌘W) is hidden: the menu never has two items on one key,
/// and the chord never closes every Window. With the gate closed it is shown
/// again, so nothing changes.
@MainActor
public enum CloseAllAlternateGuard {
    /// Matched by key rather than selector: the selector SwiftUI's File menu
    /// uses for Close All isn't documented. Batty's own Disconnect can be an
    /// alternate on the same key, and is told apart by its title.
    static func apply(to menu: NSMenu, gateOpen: Bool) {
        for item in menu.items {
            if item.isAlternate, item.keyEquivalent == "w", item.title != ShortcutAction.disconnectRemoteTab.displayName,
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

    private static var isInstalled = false

    /// Applies now, before the menu bar's first menu opens and after its last
    /// one closes, never while the user moves between menus. The key monitor
    /// applies before each ⌥⌘W, so a chord typed with the menu never opened is
    /// covered too.
    public static func install(store: AppStateStore) {
        guard !isInstalled else { return }
        isInstalled = true
        install(store: store, tracking: .shared, mainMenu: { NSApp.mainMenu }) { work in
            DispatchQueue.main.async { MainActor.assumeIsolated { work() } }
        }
    }

    static func install(
        store: AppStateStore,
        tracking: MenuTracking,
        mainMenu: @escaping @MainActor () -> NSMenu?,
        schedule: @escaping @MainActor (@escaping @MainActor () -> Void) -> Void
    ) {
        let applyNow: @MainActor () -> Void = { [weak store] in
            guard let store, let menu = mainMenu() else { return }
            apply(to: menu, gateOpen: store.isShortcutGateOpen(.remoteTerminals))
        }
        applyNow()
        tracking.observe(onBegin: applyNow, onEnd: {
            schedule {
                // A menu opened again since, which applied it.
                guard !tracking.isTracking else { return }
                applyNow()
            }
        })
    }

    static func isOptionCommandW(_ event: NSEvent) -> Bool {
        event.type == .keyDown
            && event.modifierFlags.intersection(.deviceIndependentFlagsMask) == [.command, .option]
            && event.charactersIgnoringModifiers?.lowercased() == "w"
    }
}
