// HeldFolderDisk.swift

@testable import BattyHostTestSupport
import Foundation
@testable import BattyKit

/// A made-up disk whose folders can be held: a look at a held path doesn't
/// return until the test releases it, like a share that doesn't answer. It
/// records every look and whether it was made on the main thread, where a held
/// path isn't held, so that a mistake fails the test instead of hanging it.
///
/// "The read has started" is an event on `started`. Release every hold in a
/// `defer`; the reads are real threads.
nonisolated final class HeldFolderDisk: @unchecked Sendable {
    enum Operation: Sendable { case list, stamp, read, volume, resolve }

    struct Call: Sendable {
        var operation: Operation
        var path: String
        var onMainThread: Bool
    }

    /// The path of each look that is now held.
    let started = AsyncMailbox<String>()

    /// Long before `TestClock`'s first instant, so nothing looks just changed.
    static let longAgo = Date(timeIntervalSince1970: -1000)

    private let condition = NSCondition()
    private var folders: [String: [String]] = [:]
    private var stamps: [String: FolderStamp] = [:]
    private var contents: [String: Data] = [:]
    private var errors: [String: Int32] = [:]
    private var held: Set<String> = []
    private var recorded: [Call] = []
    private var nextInode: UInt64 = 1
    private var everyFolderExists = false

    // MARK: - What is on it

    func addFolder(_ path: String, _ entries: [String] = [], modified: Date = longAgo) {
        condition.withLock {
            folders[path] = entries
            stamps[path] = FolderStamp(kind: .folder, modified: modified, inode: takeInode())
        }
    }

    /// Adds the file and, when it is new, its name in its folder.
    func addFile(_ path: String, _ text: String = "", kind: FolderStamp.Kind = .file, size: Int64? = nil, modified: Date = longAgo) {
        let data = Data(text.utf8)
        condition.withLock {
            stamps[path] = FolderStamp(kind: kind, size: size ?? Int64(data.count), modified: modified, inode: takeInode())
            contents[path] = data
            let folder = (path as NSString).deletingLastPathComponent
            let name = (path as NSString).lastPathComponent
            if folders[folder] == nil {
                folders[folder] = []
                stamps[folder] = FolderStamp(kind: .folder, modified: Self.longAgo, inode: takeInode())
            }
            if folders[folder]?.contains(name) == false { folders[folder]?.append(name) }
        }
    }

    /// A folder with a `package.json` that names it.
    func addProject(_ path: String, named name: String, modified: Date = longAgo) {
        addFile(path + "/package.json", #"{"name": "\#(name)"}"#, modified: modified)
    }

    /// `path` leads to the folder `target`, as a link does.
    func addLink(_ path: String, to target: String) {
        condition.withLock {
            folders[path] = folders[target]
            stamps[path] = stamps[target]
        }
    }

    func remove(_ path: String) {
        condition.withLock {
            folders[path] = nil
            stamps[path] = nil
            contents[path] = nil
        }
    }

    /// Every look at `path` fails with `code`.
    func fail(_ path: String, with code: Int32) {
        condition.withLock { errors[path] = code }
    }

    func makeEveryFolderExist() {
        condition.withLock { everyFolderExists = true }
    }

    private func takeInode() -> UInt64 {
        nextInode += 1
        return nextInode
    }

    // MARK: - Holding

    /// Holds `path` and everything in it.
    func hold(_ path: String) {
        condition.withLock { _ = held.insert(path) }
    }

    func release(_ path: String) {
        condition.withLock {
            held.remove(path)
            condition.broadcast()
        }
    }

    func releaseAll() {
        condition.withLock {
            held.removeAll()
            condition.broadcast()
        }
    }

    // MARK: - What was asked

    var calls: [Call] { condition.withLock { recorded } }

    func count(_ operation: Operation, _ path: String) -> Int {
        calls.filter { $0.operation == operation && $0.path == path }.count
    }

    var touchedTheMainThread: Bool { calls.contains(where: \.onMainThread) }

    // MARK: - The disk

    var disk: FolderDisk {
        FolderDisk(
            list: { self.look(.list, $0) { self.folders[$0] } },
            stamp: { path in
                self.look(.stamp, path) { path -> Result<FolderStamp, FolderDiskError> in
                    if let code = self.errors[path] { return .failure(FolderDiskError(code: code)) }
                    if let stamp = self.stamps[path] { return .success(stamp) }
                    if self.everyFolderExists { return .success(FolderStamp(kind: .folder, modified: Self.longAgo)) }
                    return .failure(FolderDiskError(code: ENOENT))
                }
            },
            read: { path, limit in self.look(.read, path) { self.contents[$0].map { Data($0.prefix(limit)) } } },
            volume: { self.look(.volume, $0) { _ in FolderDisk.Volume(isLocal: true, id: [1, 1]) } },
            resolved: { self.look(.resolve, $0) { $0 } }
        )
    }

    private func isHeld(_ path: String) -> Bool {
        held.contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    /// `answer` runs under the lock.
    private func look<T>(_ operation: Operation, _ path: String, _ answer: (String) -> T) -> T {
        condition.lock()
        defer { condition.unlock() }
        let onMainThread = Thread.isMainThread
        recorded.append(Call(operation: operation, path: path, onMainThread: onMainThread))
        if !onMainThread, isHeld(path) {
            started.put(path)
            while isHeld(path) { condition.wait() }
        }
        return answer(path)
    }
}

/// `LocalFolders` over a `HeldFolderDisk`, on a clock the test moves.
@MainActor
struct HeldFolders {
    let disk = HeldFolderDisk()
    let clock = TestClock()
    let reads: FolderReads
    let folders: LocalFolders
    /// One element per thread started.
    let threads: ThreadCount
    /// The path of each read that returned, in time or not.
    let returned = AsyncMailbox<String>()

    nonisolated final class ThreadCount: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        func add() { lock.withLock { count += 1 } }
    }

    init() {
        let threads = ThreadCount()
        self.threads = threads
        reads = FolderReads(clock: clock, homeDirectory: "/Users/test") { work in
            threads.add()
            FolderReads.startThread(work)
        }
        folders = LocalFolders(disk: disk.disk, reads: reads)
        reads.onReturn = { [returned] in returned.put($0) }
    }
}

extension LocalFolders {
    /// The real disk without a time limit, so a busy test machine never makes
    /// a folder look as if it didn't answer.
    static func unhurried() -> LocalFolders {
        LocalFolders(disk: .real, reads: FolderReads(clock: TestClock()))
    }

    /// Every folder exists and none has a file.
    static func allPresent() -> LocalFolders {
        let disk = HeldFolderDisk()
        disk.makeEveryFolderExist()
        return LocalFolders(disk: disk.disk, reads: FolderReads(clock: TestClock()))
    }
}
