// PasteAdmission.swift

import Foundation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "PasteAdmission")

public extension Notification.Name {
    /// A paste was refused as a whole; `userInfo["refusal"]` is a
    /// `PasteRefusal`. The Window that holds its Tab says so.
    nonisolated static let battyPasteRefused = Notification.Name("co.sstools.Batty.pasteRefused")
}

/// Input that didn't reach its terminal: a refused paste, or what was lost
/// with the connection to the helper.
public nonisolated struct PasteRefusal: Identifiable, Equatable, Sendable {
    public enum Reason: Equatable, Sendable {
        case tooLarge(bytes: Int, limit: Int)
        /// Too much input already waits for the program.
        case notReading
        /// The connection to the terminal helper was lost with input on its
        /// way, and is back (#1175).
        case connectionLost
    }

    public let id = UUID()
    public let tabID: UUID
    public let reason: Reason

    public init(tabID: UUID, reason: Reason) {
        self.tabID = tabID
        self.reason = reason
    }

    var title: String {
        switch reason {
        case .tooLarge: "This text is too large to paste"
        case .notReading: "This text couldn’t be pasted"
        case .connectionLost: "Some of your input may be missing"
        }
    }

    var message: String {
        switch reason {
        case .tooLarge(let bytes, let limit):
            "It is \(Self.size(bytes)). Batty can paste up to \(Self.size(limit)) at once. Nothing was pasted."
        case .notReading:
            "The program in this terminal isn’t reading its input. Nothing was pasted."
        case .connectionLost:
            "Batty lost its connection to the terminal helper for a moment. Some of what you typed or pasted may not have reached this terminal. Check it before you go on. If Return did nothing, press it again."
        }
    }

    /// Rounded up, so a refused size never reads as the limit itself.
    static func size(_ bytes: Int) -> String {
        let megabyte = 1024 * 1024
        return bytes > 999 * 1024 ? "\((bytes + megabyte - 1) / megabyte) MB" : "\((bytes + 1023) / 1024) KB"
    }

    func post() {
        NotificationCenter.default.post(name: .battyPasteRefused, object: nil, userInfo: ["refusal": self])
    }
}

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
