// BellJumpAction.swift

import AppKit
import Foundation

/// Jump to Latest Unread Bell, shared by the shortcut, the Window menu and the Command Palette.
@MainActor
enum BellJumpAction {
    @discardableResult
    static func run(store: AppStateStore,
                    beep: () -> Void = { NSSound.beep() },
                    center: NotificationCenter = .default) -> BellFeedEntry? {
        guard let entry = store.jumpToLatestUnreadBell() else {
            beep()
            return nil
        }
        center.post(name: .battyCloseBellFeed, object: nil)
        store.windows.first { $0.id.value == entry.windowID }?.noteUserSelection()
        return entry
    }
}
