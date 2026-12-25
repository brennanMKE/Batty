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

    /// An ordinary read takes about a millisecond. One that takes longer than
    /// this waits for a promise, and the next one no longer waits for it.
    static let turnLimit: DispatchTimeInterval = .milliseconds(250)

    private typealias Caller = CheckedContinuation<ClipboardContent?, Never>

    private struct Read {
        let id: UUID
        var callers: [Caller]
        var isLate = false
    }

    /// `NSPasteboard(name:)` returns one object per name, and two reads of it
    /// at once crash AppKit. A program that writes and reads in turn would
    /// cause that, so reads take turns, except behind one that is late.
    private struct Reads {
        /// By the `changeCount` each is for.
        var running: [Int: Read] = [:]
        /// Share the next read, of whatever the clipboard holds by then.
        var next: [Caller] = []
        var mayStart: Bool { running.values.allSatisfy(\.isLate) }
    }

    private let name: NSPasteboard.Name?
    private let readContent: @Sendable (NSPasteboard.Name) -> ClipboardContent?
    private let didJoin: @Sendable () -> Void
    private let afterTurnLimit: @Sendable (@escaping @Sendable () -> Void) -> Void
    private let reads = Mutex(Reads())
    /// Not Swift's cooperative pool: a blocked read would hold one of its few threads.
    private let queue = DispatchQueue(label: "co.sstools.Batty.clipboard-read", qos: .userInitiated, attributes: .concurrent)

    /// `name` is nil for the general pasteboard. The others are test seams;
    /// `didJoin` is called when a caller shares a read or waits for its turn.
    init(
        name: NSPasteboard.Name? = nil,
        readContent: @escaping @Sendable (NSPasteboard.Name) -> ClipboardContent? = { SystemClipboard.content(of: NSPasteboard(name: $0)) },
        didJoin: @escaping @Sendable () -> Void = {},
        afterTurnLimit: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void = {
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + SystemClipboard.turnLimit, execute: $0)
        }
    ) {
        self.name = name
        self.readContent = readContent
        self.didJoin = didJoin
        self.afterTurnLimit = afterTurnLimit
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
        reads.withLock { !$0.running.isEmpty || pasteboard.availableType(from: Self.types) != nil }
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
        let count = NSPasteboard(name: resolvedName).changeCount
        return await withCheckedContinuation { caller in
            let joined = reads.withLock { reads in
                if reads.running[count] != nil {
                    reads.running[count]?.callers.append(caller)
                    return true
                }
                reads.next.append(caller)
                return !reads.mayStart
            }
            if joined { didJoin() } else { startNext() }
        }
    }

    private func startNext() {
        let name = resolvedName
        let (started, refused) = reads.withLock { reads -> ((count: Int, id: UUID)?, [Caller]) in
            guard !reads.next.isEmpty, reads.mayStart else { return (nil, []) }
            let callers = reads.next
            reads.next = []
            let count = NSPasteboard(name: name).changeCount
            if reads.running[count] != nil {
                reads.running[count]?.callers += callers
                return (nil, [])
            }
            guard reads.running.count < Self.maximumWaitingReads else { return (nil, callers) }
            let id = UUID()
            reads.running[count] = Read(id: id, callers: callers)
            return ((count, id), [])
        }
        for caller in refused { caller.resume(returning: nil) }
        guard let (count, id) = started else { return }
        queue.async { [self] in
            var content = readContent(name)
            // Nothing was promised, so nothing is late. After a change it could be a
            // broken promise: keys typed behind that paste must not run without it.
            let pasteboard = NSPasteboard(name: name)
            if content == nil, pasteboard.availableType(from: Self.types) == nil, pasteboard.changeCount == count { content = .text("") }
            let callers = reads.withLock { $0.running.removeValue(forKey: count)?.callers } ?? []
            for caller in callers { caller.resume(returning: content) }
            startNext()
        }
        afterTurnLimit { [self] in
            reads.withLock { reads in
                if reads.running[count]?.id == id { reads.running[count]?.isLate = true }
            }
            startNext()
        }
    }

    func write(_ text: String) {
        let pasteboard = pasteboard
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
}
