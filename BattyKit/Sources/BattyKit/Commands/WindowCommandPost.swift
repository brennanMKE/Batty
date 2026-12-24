// WindowCommandPost.swift

import Foundation

/// A command sent to every Window as a notification. One that names its
/// Window is taken by that Window only, key or not: a command from the
/// Command Palette comes while the palette's sheet is key, or before the
/// Window is key again. One without a name is for the key Window.
nonisolated enum WindowCommandPost {
    private static let windowIDKey = "windowID"

    static func post(_ name: Notification.Name, to windowID: WindowID) {
        NotificationCenter.default.post(name: name, object: nil, userInfo: [windowIDKey: windowID])
    }

    /// The Window `note` names, nil for one that is for the key Window.
    static func windowID(in note: Notification) -> WindowID? {
        note.userInfo?[windowIDKey] as? WindowID
    }

    @MainActor static func accepts(_ note: Notification, windowID: WindowID, isKey: Bool) -> Bool {
        guard let named = Self.windowID(in: note) else { return isKey }
        return named == windowID
    }
}
