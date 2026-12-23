// ClipboardReader.swift

import AppKit
import Foundation
import Synchronization

/// What a paste needs from the clipboard. The text can be a promise that
/// another app, or another Mac, hasn't kept yet, so only `readText()` may
/// wait for it, and never on the caller's thread.
nonisolated protocol ClipboardReading: AnyObject, Sendable {
    var changeCount: Int { get }
    /// Answered without asking for the text. Can be true for a clipboard
    /// without text while an earlier read still waits.
    var hasText: Bool { get }
    /// Nil when the text never came, empty when the clipboard has none.
    func readText() async -> String?
}

/// The one place in BattyKit that names the general pasteboard.
nonisolated final class SystemClipboard: ClipboardReading {
    static let general = SystemClipboard()

    /// A waiting read holds its thread until macOS answers and can't be
    /// cancelled, so their number is bounded.
    static let maximumWaitingReads = 4

    private enum Admission { case start, join, refuse }

    private let name: NSPasteboard.Name?
    private let readString: @Sendable (NSPasteboard.Name) -> String?
    private let didJoin: @Sendable () -> Void
    /// The callers waiting for each read, by the `changeCount` it is for.
    private let waiting = Mutex<[Int: [CheckedContinuation<String?, Never>]]>([:])
    /// Not Swift's cooperative pool: a blocked read would hold one of its few threads.
    private let queue = DispatchQueue(label: "co.sstools.Batty.clipboard-read", qos: .userInitiated, attributes: .concurrent)

    /// `name` is nil for the general pasteboard. `readString` and
    /// `didJoin`, called when a caller shares a waiting read, are test seams.
    init(
        name: NSPasteboard.Name? = nil,
        readString: @escaping @Sendable (NSPasteboard.Name) -> String? = { NSPasteboard(name: $0).string(forType: .string) },
        didJoin: @escaping @Sendable () -> Void = {}
    ) {
        self.name = name
        self.readString = readString
        self.didJoin = didJoin
    }

    /// Goes through `NSPasteboard.general`, not `NSPasteboard(name: .general)`:
    /// the unit tests replace the first one only.
    private var resolvedName: NSPasteboard.Name { name ?? NSPasteboard.general.name }
    private var pasteboard: NSPasteboard { NSPasteboard(name: resolvedName) }

    var changeCount: Int { pasteboard.changeCount }

    /// `NSPasteboard(name:)` returns one object per name, and its type cache
    /// isn't safe on two threads, so types are never asked for during a read.
    /// Asking under the lock keeps a read from starting meanwhile.
    var hasText: Bool {
        waiting.withLock { !$0.isEmpty || pasteboard.availableType(from: [.string]) != nil }
    }

    /// Calls for the same `changeCount` share one read.
    func readText() async -> String? {
        let name = resolvedName
        let count = NSPasteboard(name: name).changeCount
        return await withCheckedContinuation { continuation in
            let admission = waiting.withLock { waiting -> Admission in
                if waiting[count] != nil {
                    waiting[count]?.append(continuation)
                    return .join
                }
                guard waiting.count < Self.maximumWaitingReads else { return .refuse }
                waiting[count] = [continuation]
                return .start
            }
            switch admission {
            case .join: didJoin()
            case .refuse: continuation.resume(returning: nil)
            case .start:
                queue.async { [self] in
                    var text = readString(name)
                    // Nothing was promised, so nothing is late. After a change it could be a
                    // broken promise: keys typed behind that paste must not run without it.
                    let pasteboard = NSPasteboard(name: name)
                    if text == nil, pasteboard.availableType(from: [.string]) == nil, pasteboard.changeCount == count { text = "" }
                    let callers = waiting.withLock { $0.removeValue(forKey: count) } ?? []
                    for caller in callers { caller.resume(returning: text) }
                }
            }
        }
    }

    func write(_ text: String) {
        let pasteboard = pasteboard
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
}
