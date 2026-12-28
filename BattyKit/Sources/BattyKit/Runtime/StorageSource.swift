// StorageSource.swift

import Darwin
import Foundation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "StorageSource")

/// Where a Storage Pane's snapshots come from. The contract is that of
/// `SystemMetricsSource`, except that one refresh may deliver several
/// snapshots, each with one more answer in it.
@MainActor
protocol StorageSource: AnyObject {
    func start(interval: Duration, paused: Bool, onSnapshot: @escaping @MainActor (StorageSnapshot) -> Void)
    func setPaused(_ paused: Bool)
    func refresh() async
    func stop()
}

/// Reads this Mac's volumes. Every read runs on a thread of its own with a
/// limit (`FolderReads`), so a share that hangs costs only its own row.
///
/// `generation` guards the gaps while a read is out: pausing, resuming and
/// stopping each bump it, and an answer that comes after that is dropped.
@MainActor
final class LocalStorageSource: StorageSource {
    /// How long a row waits for its volume before it says "Not responding".
    nonisolated static let deadline: Duration = .seconds(2)

    /// One for all Storage Panes, so a second Pane, or showing one again,
    /// never starts a second thread for the same dead share.
    private static let sharedReads = FolderReads()

    /// A device name is used again for another disk, so the mount's own id is
    /// part of what a description is kept under, and so is the mount point,
    /// which changes when the volume gets another name.
    private struct DiskKey: Hashable {
        let device: String
        let path: String
        let fileSystemID: [Int32]
    }

    private let clock: any SchedulingClock
    private let disk: StorageDisk
    private let reads: FolderReads
    private let watcher: any StorageMountWatching
    private var onSnapshot: (@MainActor (StorageSnapshot) -> Void)?
    private var interval: Duration = .seconds(10)
    private var isPaused = true
    private var isStopped = false
    private var generation = 0
    private var ticking: Task<Void, Never>?
    private var refreshing: Task<Void, Never>?
    /// Volumes changed since the current refresh began, so its list may be old.
    private var mustRefreshAgain = false
    /// What is known about the disks may be old. It stays on screen until the
    /// new answer comes.
    private var mustDescribeAgain = false

    private var mounts: [StorageMount] = []
    private var spaces: [String: StorageSpaceReading] = [:]
    private var descriptions: [DiskKey: StorageDiskDescription] = [:]
    private var startupImportantBytes: Int64?
    private var sampledAt: Date?

    init(clock: any SchedulingClock = SystemClock(), disk: StorageDisk = .real, reads: FolderReads? = nil,
         watcher: any StorageMountWatching = DiskArbitrationMountWatcher()) {
        self.clock = clock
        self.disk = disk
        self.reads = reads ?? Self.sharedReads
        self.watcher = watcher
    }

    func start(interval: Duration, paused: Bool, onSnapshot: @escaping @MainActor (StorageSnapshot) -> Void) {
        guard !isStopped else { return }
        self.onSnapshot = onSnapshot
        self.interval = interval
        isPaused = paused
        if !paused { resume() }
    }

    func setPaused(_ paused: Bool) {
        guard !isStopped, paused != isPaused else { return }
        isPaused = paused
        if paused { pause() } else { resume() }
    }

    /// Joins a refresh that is already going on.
    func refresh() async {
        guard !isStopped, !isPaused else { return }
        if refreshing == nil { startRefreshing() }
        await refreshing?.value
    }

    /// Test seam.
    var isRefreshing: Bool { refreshing != nil }

    /// Volumes that change during a refresh lead to one more, in a task of its
    /// own: whoever waits for this one, the regular refresh too, isn't held up.
    private func startRefreshing() {
        let generation = generation
        refreshing = Task {
            await self.readAll(generation)
            guard self.isCurrent(generation) else { return }
            self.refreshing = nil
            if self.mustRefreshAgain { self.startRefreshing() }
        }
    }

    private func volumesChanged(_ generation: Int) {
        guard isCurrent(generation) else { return }
        mustDescribeAgain = true
        if refreshing == nil { startRefreshing() } else { mustRefreshAgain = true }
    }

    func stop() {
        guard !isStopped else { return }
        isStopped = true
        pause()
        onSnapshot = nil
    }

    private func resume() {
        generation += 1
        // A disk may have got another name while nobody watched.
        mustDescribeAgain = true
        let generation = generation
        watcher.start { [weak self] in self?.volumesChanged(generation) }
        let clock = clock
        let interval = interval
        ticking = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                await clock.sleep(for: interval)
            }
        }
    }

    private func pause() {
        generation += 1
        watcher.stop()
        mustRefreshAgain = false
        ticking?.cancel()
        ticking = nil
        refreshing?.cancel()
        refreshing = nil
    }

    private func isCurrent(_ generation: Int) -> Bool { generation == self.generation }

    // MARK: - One refresh

    private func readAll(_ generation: Int) async {
        guard isCurrent(generation) else { return }
        // The list isn't read yet, so what changed until now will be in it.
        mustRefreshAgain = false
        let disk = disk
        let startedAt = clock.now
        // The path only names the read. Nil: no answer, so the rows stay as they are.
        guard let answer = await reads.read("storage-mounts", .mounts, atMost: Self.deadline, { disk.mounts() }),
              let mounts = answer, isCurrent(generation) else {
            if isCurrent(generation) { logger.error("the list of mounts can't be read") }
            return
        }
        sampledAt = startedAt
        adopt(mounts)
        publish()

        let shown = StorageVolumeMapping.shown(mounts)
        let network = shown.filter(StorageVolumeMapping.isNetwork)
        let local = shown.filter { !StorageVolumeMapping.isNetwork($0) }
        let undescribed = local.filter { key(of: $0).map { mustDescribeAgain || descriptions[$0] == nil } ?? false }
        mustDescribeAgain = false
        // `FolderReads` runs a few reads at a time in the order they were asked
        // for, so the shares, which may hang, come last.
        var parts = local.map { mount in Task { await self.readSpace(of: mount, generation) } }
        if !undescribed.isEmpty {
            parts.append(Task { await self.readDescriptions(of: undescribed, generation) })
        }
        if shown.contains(where: { $0.path == StorageVolumeMapping.startupPath }) {
            parts.append(Task { await self.readStartupImportantBytes(generation) })
        }
        parts += network.map { mount in Task { await self.readSpace(of: mount, generation) } }
        await withTaskCancellationHandler { [parts] in
            for part in parts { await part.value }
        } onCancel: { [parts] in
            parts.forEach { $0.cancel() }
        }
    }

    /// Forgets what belonged to a volume that is gone, also when another one
    /// took its mount point.
    private func adopt(_ mounts: [StorageMount]) {
        let known = Dictionary(self.mounts.map { ($0.path, $0.fileSystemID) }, uniquingKeysWith: { $1 })
        let current = Dictionary(mounts.map { ($0.path, $0.fileSystemID) }, uniquingKeysWith: { $1 })
        spaces = spaces.filter { current[$0.key] != nil && current[$0.key] == known[$0.key] }
        let keys = Set(mounts.compactMap(key))
        descriptions = descriptions.filter { keys.contains($0.key) }
        self.mounts = mounts
    }

    private func readSpace(of mount: StorageMount, _ generation: Int) async {
        let disk = disk
        let path = mount.path
        let answer = await reads.read(path, .volumeSpace, atMost: Self.deadline) { disk.space(path) }
        guard isCurrent(generation) else { return }
        switch answer {
        case .success(let space) where space.mountPath == path:
            spaces[path] = StorageSpaceReading(space: space)
        case .success:
            // Unmounted meanwhile: these are the numbers of the disk below it.
            drop(path)
        case .failure(let error) where [ENOENT, ENOTDIR].contains(error.code):
            drop(path)
        case .failure, nil:
            spaces[path] = StorageSpaceReading(space: spaces[path]?.space, isResponding: false)
        }
        publish()
    }

    private func drop(_ path: String) {
        mounts.removeAll { $0.path == path }
        spaces[path] = nil
    }

    private func readDescriptions(of undescribed: [StorageMount], _ generation: Int) async {
        let disk = disk
        let devices = undescribed.compactMap(\.device)
        let answer = await reads.read("storage-descriptions", .diskDescriptions, atMost: Self.deadline) { disk.descriptions(devices) }
        // Without an answer the rows go by the mount alone, and the next refresh asks again.
        guard isCurrent(generation) else { return }
        guard let answer else {
            mustDescribeAgain = true
            return
        }
        for mount in undescribed {
            guard let key = key(of: mount), let description = answer[key.device] else { continue }
            descriptions[key] = description
        }
        publish()
    }

    private func readStartupImportantBytes(_ generation: Int) async {
        let disk = disk
        let answer = await reads.read(StorageVolumeMapping.startupDataPath, .importantSpace, atMost: Self.deadline) { disk.startupImportantBytes() }
        guard isCurrent(generation) else { return }
        startupImportantBytes = answer ?? nil
        publish()
    }

    private func key(of mount: StorageMount) -> DiskKey? {
        mount.device.map { DiskKey(device: $0, path: mount.path, fileSystemID: mount.fileSystemID) }
    }

    private func publish() {
        var byDevice: [String: StorageDiskDescription] = [:]
        for (key, description) in descriptions { byDevice[key.device] = description }
        onSnapshot?(StorageSnapshot(
            volumes: StorageVolumeMapping.volumes(
                mounts: mounts, descriptions: byDevice, spaces: spaces, startupImportantBytes: startupImportantBytes),
            sampledAt: sampledAt
        ))
    }
}
