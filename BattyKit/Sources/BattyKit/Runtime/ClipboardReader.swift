// ClipboardReader.swift

import AppKit
import Foundation
import Synchronization

nonisolated enum ClipboardContent: Sendable, Equatable {
    case text(String)
    /// Copied files. `name` is the text beside them: Finder puts the names there.
    case files([URL], name: String?)
}

/// What a paste needs from the clipboard. The content can be a promise that
/// another app, or another Mac, hasn't kept yet, so only `read()` may
/// wait for it, and never on the caller's thread.
nonisolated protocol ClipboardReading: AnyObject, Sendable {
    var changeCount: Int { get }
    /// Whether there are files or text, answered without asking for them. Can
    /// be true for a clipboard with neither while an earlier read still waits.
    var hasContent: Bool { get }
    /// Nil when the content never came, empty text when the clipboard has none.
    func read() async -> ClipboardContent?
}

/// The one place in BattyKit that names the general pasteboard.
nonisolated final class SystemClipboard: ClipboardReading {
    static let general = SystemClipboard()

    /// A waiting read holds its thread until macOS answers and can't be
    /// cancelled, so their number is bounded.
    static let maximumWaitingReads = 4

    private enum Admission { case start, join, refuse }

    private let name: NSPasteboard.Name?
    private let readContent: @Sendable (NSPasteboard.Name) -> ClipboardContent?
    private let didJoin: @Sendable () -> Void
    /// The callers waiting for each read, by the `changeCount` it is for.
    private let waiting = Mutex<[Int: [CheckedContinuation<ClipboardContent?, Never>]]>([:])
    /// Not Swift's cooperative pool: a blocked read would hold one of its few threads.
    private let queue = DispatchQueue(label: "co.sstools.Batty.clipboard-read", qos: .userInitiated, attributes: .concurrent)

    /// `name` is nil for the general pasteboard. `readContent` and
    /// `didJoin`, called when a caller shares a waiting read, are test seams.
    init(
        name: NSPasteboard.Name? = nil,
        readContent: @escaping @Sendable (NSPasteboard.Name) -> ClipboardContent? = { SystemClipboard.content(of: NSPasteboard(name: $0)) },
        didJoin: @escaping @Sendable () -> Void = {}
    ) {
        self.name = name
        self.readContent = readContent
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
    var hasContent: Bool {
        waiting.withLock { !$0.isEmpty || pasteboard.availableType(from: Self.types) != nil }
    }

    /// Only files, not every URL: a copied link is pasted as its text.
    private static let types: [NSPasteboard.PasteboardType] = [.fileURL, .string]

    /// Files come before the text, which is only their names. Can wait for a promise.
    private static func content(of pasteboard: NSPasteboard) -> ClipboardContent? {
        var files: [URL] = []
        for item in pasteboard.pasteboardItems ?? [] where item.types.contains(.fileURL) {
            guard let address = item.string(forType: .fileURL) else { return nil }
            // Finder can give a reference by file id, which only the file system turns into a path.
            if let url = URL(string: address), url.isFileURL, let path = (url as NSURL).filePathURL { files.append(path) }
        }
        let text = pasteboard.string(forType: .string)
        return files.isEmpty ? text.map(ClipboardContent.text) : .files(files, name: text)
    }

    /// Calls for the same `changeCount` share one read.
    func read() async -> ClipboardContent? {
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
                    var content = readContent(name)
                    // Nothing was promised, so nothing is late. After a change it could be a
                    // broken promise: keys typed behind that paste must not run without it.
                    let pasteboard = NSPasteboard(name: name)
                    if content == nil, pasteboard.availableType(from: Self.types) == nil, pasteboard.changeCount == count { content = .text("") }
                    let callers = waiting.withLock { $0.removeValue(forKey: count) } ?? []
                    for caller in callers { caller.resume(returning: content) }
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
