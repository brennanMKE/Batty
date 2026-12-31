// PasteAdmission.swift

import Foundation
import OSLog
import BattyPaneModel

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "PasteAdmission")

/// The one size check for text that goes to a terminal at once: pasted,
/// confirmed or dropped. Input is never cut, so what can't arrive whole is
/// refused before any of it is sent.
nonisolated enum PasteAdmission {
    static let limit = 16 * 1024 * 1024
    /// A BattyHost from before 1.6.6 cuts input past 1 MiB unread.
    static let olderHelperLimit = 960 * 1024

    static func limit(keepsAllInput: Bool) -> Int {
        keepsAllInput ? limit : olderHelperLimit
    }

    static func refusal(of text: String, tabID: UUID, keepsAllInput: Bool) -> PasteRefusal? {
        let bytes = text.utf8.count
        let limit = limit(keepsAllInput: keepsAllInput)
        return bytes > limit ? PasteRefusal(tabID: tabID, reason: .tooLarge(bytes: bytes, limit: limit)) : nil
    }

    /// False when `text` is too large for `tab`; the user has then been told.
    @MainActor static func admits(_ text: String, to tab: TabRuntime) -> Bool {
        guard let refusal = refusal(of: text, tabID: tab.id, keepsAllInput: tab.hostBridge?.keepsAllInput ?? true) else { return true }
        logger.notice("paste refused tab=\(tab.id, privacy: .public) bytes=\(text.utf8.count, privacy: .public)")
        refusal.post()
        return false
    }
}
