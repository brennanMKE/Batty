// HeldStorageDisk.swift

import Darwin
import Foundation
@testable import BattyKit

/// A made-up set of volumes whose reads can be held, like a share that doesn't
/// answer. Works as `HeldFolderDisk` does: "the read has started" is an event
/// on `started`, a read on the main thread is recorded and never held, and
/// every hold must be released in a `defer`, since the reads are real threads.
nonisolated final class HeldStorageDisk: @unchecked Sendable {
    static let important = "important"
    static let descriptions = "descriptions"
    static let mounts = "mounts"

    /// What is now held: a mount point, or one of the names above.
    let started = AsyncMailbox<String>()

    private let condition = NSCondition()
    private var listed: [StorageMount] = []
    private var described: [String: StorageDiskDescription] = [:]
    private var spaces: [String: Result<StorageSpace, FolderDiskError>] = [:]
    private var importantBytes: Int64?
    private var held: Set<String> = []
    private var recorded: [(what: String, onMainThread: Bool)] = []

    static func mount(_ path: String, from source: String, type: String = "apfs", flags: Int32 = MNT_LOCAL, id: Int32 = 1) -> StorageMount {
        StorageMount(source: source, path: path, type: type, flags: UInt32(bitPattern: flags), fileSystemID: [id, 0])
    }

    func add(_ mount: StorageMount, total: Int64 = 1_000_000_000_000, free: Int64 = 500_000_000_000, description: StorageDiskDescription? = nil) {
        condition.withLock {
            listed.append(mount)
            spaces[mount.path] = .success(StorageSpace(mountPath: mount.path, totalBytes: total, freeBytes: free))
            if let device = mount.device { described[device] = description }
        }
    }

    func remove(_ path: String) {
        condition.withLock { listed.removeAll { $0.path == path } }
    }

    func describe(_ device: String, _ description: StorageDiskDescription) {
        condition.withLock { described[device] = description }
    }

    func setSpace(_ path: String, _ answer: Result<StorageSpace, FolderDiskError>) {
        condition.withLock { spaces[path] = answer }
    }

    func setFree(_ path: String, total: Int64 = 1_000_000_000_000, _ free: Int64) {
        setSpace(path, .success(StorageSpace(mountPath: path, totalBytes: total, freeBytes: free)))
    }

    func setImportant(_ bytes: Int64?) {
        condition.withLock { importantBytes = bytes }
    }

    func hold(_ what: String) {
        condition.withLock { _ = held.insert(what) }
    }

    func release(_ what: String) {
        condition.withLock {
            held.remove(what)
            condition.broadcast()
        }
    }

    func releaseAll() {
        condition.withLock {
            held.removeAll()
            condition.broadcast()
        }
    }

    var asked: [String] { condition.withLock { recorded.map(\.what) } }
    func count(_ what: String) -> Int { asked.filter { $0 == what }.count }
    var touchedTheMainThread: Bool { condition.withLock { recorded.contains(where: \.onMainThread) } }

    var disk: StorageDisk {
        StorageDisk(
            mounts: { self.look(Self.mounts) { self.listed } },
            space: { path in self.look(path) { self.spaces[path] ?? .failure(FolderDiskError(code: ENOENT)) } },
            startupImportantBytes: { self.look(Self.important) { self.importantBytes } },
            descriptions: { devices in self.look(Self.descriptions) { self.described.filter { devices.contains($0.key) } } }
        )
    }

    private func look<T>(_ what: String, _ answer: () -> T) -> T {
        condition.lock()
        defer { condition.unlock() }
        let onMainThread = Thread.isMainThread
        recorded.append((what, onMainThread))
        if !onMainThread, held.contains(what) {
            started.put(what)
            while held.contains(what) { condition.wait() }
        }
        return answer()
    }
}

/// Fires when the test says so. `fire()` reaches the last `onChange` also after
/// `stop()`, like a callback that was already on its way.
@MainActor
final class FakeMountWatcher: StorageMountWatching {
    private(set) var isWatching = false
    private(set) var starts = 0
    private var onChange: (@MainActor () -> Void)?

    func start(onChange: @escaping @MainActor () -> Void) {
        isWatching = true
        starts += 1
        self.onChange = onChange
    }

    func stop() { isWatching = false }

    func fire(times: Int = 1) {
        for _ in 0..<times { onChange?() }
    }
}
