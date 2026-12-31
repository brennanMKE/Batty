// StorageMountEventTests.swift

@testable import BattyHostTestSupport
import Darwin
import Foundation
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

@MainActor
struct StorageMountEventTests {
    private static let usb = "/Volumes/USB"
    private static let share = "/Volumes/Share"

    /// A startup disk and a share. The clock moves only when a test says so.
    @MainActor
    private struct Rig {
        let disk = HeldStorageDisk()
        let clock = TestClock()
        let watcher = FakeMountWatcher()
        let source: LocalStorageSource
        let snapshots = AsyncMailbox<StorageSnapshot>()
        let returned = AsyncMailbox<String>()

        init() {
            let reads = FolderReads(clock: clock, homeDirectory: "/Users/test")
            source = LocalStorageSource(clock: clock, disk: disk.disk, reads: reads, watcher: watcher)
            reads.onReturn = { [returned] in returned.put($0) }
            disk.add(HeldStorageDisk.mount("/", from: "/dev/disk3s1s1", flags: MNT_LOCAL | MNT_RDONLY, id: 1),
                     description: StorageDiskDescription(volumeName: "Macintosh HD", isInternal: true))
            disk.add(HeldStorageDisk.mount(share, from: "//me@nas/Share", type: "smbfs", flags: 0, id: 4))
        }

        func start(paused: Bool = false) {
            source.start(interval: .seconds(10), paused: paused) { [snapshots] in snapshots.put($0) }
        }

        /// Asks right away, before a refresh that is going on can end, so it
        /// joins that one. Asking inside `awaitBounded` comes a few turns later
        /// and may start another.
        func finishRefresh() async {
            let asked = Task { [source] in await source.refresh() }
            let finished = await awaitBounded { await asked.value }
            #expect(finished)
        }

        /// The first refresh is over and the next regular one waits for the clock.
        func startAndSettle() async {
            start()
            await finishRefresh()
            #expect(await clock.waitForSleepers(1))
        }

        /// Waits for the refresh that an event started; it must be going on.
        func finishEventRefresh() async {
            #expect(source.isRefreshing)
            await finishRefresh()
        }

        func mountUSB() {
            disk.add(HeldStorageDisk.mount(usb, from: "/dev/disk4s1", id: 3), description: StorageDiskDescription(volumeName: "Stick", isInternal: false, bus: "USB"))
        }

        var lists: Int { disk.count(HeldStorageDisk.mounts) }
        func names() throws -> [String] { try #require(snapshots.buffered.last).volumes.map(\.name) }

        func tearDown() {
            source.stop()
            disk.releaseAll()
        }
    }

    @Test func aMountIsShownWithoutTheClock() async throws {
        let rig = Rig()
        defer { rig.tearDown() }
        await rig.startAndSettle()
        rig.mountUSB()
        rig.watcher.fire()
        await rig.finishEventRefresh()
        #expect(try rig.names() == ["Macintosh HD", "Share", "Stick"])
        rig.disk.remove(Self.usb)
        rig.watcher.fire()
        await rig.finishEventRefresh()
        #expect(try rig.names() == ["Macintosh HD", "Share"])
        #expect(rig.clock.now == Date(timeIntervalSince1970: 0))
    }

    @Test func aBurstOfEventsCausesOneRefresh() async {
        let rig = Rig()
        defer { rig.tearDown() }
        await rig.startAndSettle()
        rig.watcher.fire(times: 20)
        await rig.finishEventRefresh()
        #expect(rig.lists == 2)
        #expect(!rig.source.isRefreshing)
    }

    @Test func manyEventsDuringARefreshCauseOneMore() async throws {
        let rig = Rig()
        defer { rig.tearDown() }
        rig.disk.hold(Self.share)
        rig.start()
        let first = Task { await rig.source.refresh() }
        #expect(await rig.disk.started.next() == Self.share)
        rig.mountUSB()
        rig.watcher.fire(times: 20)
        #expect(rig.lists == 1)
        // Held at its list, the next refresh can't end before the test joins it.
        rig.disk.hold(HeldStorageDisk.mounts)
        rig.disk.release(Self.share)
        let finished = await awaitBounded { await first.value }
        #expect(finished)
        #expect(await rig.disk.started.next() == HeldStorageDisk.mounts)
        rig.disk.release(HeldStorageDisk.mounts)
        await rig.finishEventRefresh()
        #expect(rig.lists == 2)
        #expect(!rig.source.isRefreshing)
        #expect(try rig.names() == ["Macintosh HD", "Share", "Stick"])
    }

    @Test func pausedStopsWatching() async {
        let rig = Rig()
        defer { rig.tearDown() }
        rig.start(paused: true)
        #expect(rig.watcher.starts == 0)
        rig.source.setPaused(false)
        #expect(rig.watcher.isWatching)
        await rig.finishRefresh()
        rig.source.setPaused(true)
        #expect(!rig.watcher.isWatching)
        rig.watcher.fire()
        #expect(!rig.source.isRefreshing)
        rig.source.setPaused(false)
        #expect(rig.watcher.isWatching)
        #expect(rig.watcher.starts == 2)
    }

    @Test func anEventAfterStopDoesNothing() async {
        let rig = Rig()
        defer { rig.tearDown() }
        await rig.startAndSettle()
        let lists = rig.lists
        rig.source.stop()
        #expect(!rig.watcher.isWatching)
        rig.watcher.fire()
        #expect(!rig.source.isRefreshing)
        #expect(rig.lists == lists)
    }

    @Test func aReleasedSourceIsNotKeptByItsWatcher() async {
        let watcher = FakeMountWatcher()
        weak var released: LocalStorageSource?
        do {
            let source = LocalStorageSource(clock: TestClock(), disk: HeldStorageDisk().disk, reads: FolderReads(clock: TestClock()), watcher: watcher)
            released = source
            source.start(interval: .seconds(10), paused: false) { _ in }
            source.stop()
        }
        #expect(released == nil)
        watcher.fire()
    }

    @Test func eventsDoNotDelayTheNextRegularRefresh() async {
        let rig = Rig()
        defer { rig.tearDown() }
        await rig.startAndSettle()
        #expect(await rig.clock.advance(by: .seconds(9)) == 0)
        rig.watcher.fire()
        await rig.finishEventRefresh()
        #expect(rig.lists == 2)
        rig.disk.hold(HeldStorageDisk.mounts)
        #expect(await rig.clock.advance(by: .seconds(1)) == 1)
        #expect(await rig.disk.started.next() == HeldStorageDisk.mounts)
        #expect(rig.lists == 3)
    }

    /// Its mount point stays `/`, so only the event says that the name changed.
    @Test func aRenamedStartupDiskShowsItsNewName() async throws {
        let rig = Rig()
        defer { rig.tearDown() }
        await rig.startAndSettle()
        let before = rig.snapshots.buffered.count
        rig.disk.describe("disk3s1s1", StorageDiskDescription(volumeName: "Work", isInternal: true))
        rig.watcher.fire()
        await rig.finishEventRefresh()
        #expect(try rig.names() == ["Work", "Share"])
        let shown = rig.snapshots.buffered.dropFirst(before).compactMap { $0.volumes.first { $0.mountPath == "/" }?.name }
        #expect(Set(shown).isSubset(of: ["Macintosh HD", "Work"]), "the old name stays until the new one is known")
    }

    @Test func aNameThatCouldNotBeReadIsAskedForAgain() async throws {
        let rig = Rig()
        defer { rig.tearDown() }
        await rig.startAndSettle()
        rig.disk.describe("disk3s1s1", StorageDiskDescription(volumeName: "Work", isInternal: true))
        rig.disk.hold(HeldStorageDisk.descriptions)
        rig.watcher.fire()
        #expect(await rig.disk.started.next() == HeldStorageDisk.descriptions)
        // All five reads of the first refresh, and four of this one.
        for _ in 0..<9 { #expect(await rig.returned.next() != nil) }
        // The regular refresh, the caller's limit and the read's own.
        #expect(await rig.clock.waitForSleepers(3))
        let event = Task { await rig.source.refresh() }
        await rig.clock.advance(by: .seconds(2))
        let finished = await awaitBounded { await event.value }
        #expect(finished)
        #expect(try rig.names() == ["Macintosh HD", "Share"])
        rig.disk.release(HeldStorageDisk.descriptions)
        #expect(await rig.returned.next() == "storage-descriptions")
        await rig.finishRefresh()
        #expect(try rig.names() == ["Work", "Share"])
    }

    @Test func aRenamedVolumeMovesToItsNewMountPoint() async throws {
        let rig = Rig()
        defer { rig.tearDown() }
        rig.mountUSB()
        await rig.startAndSettle()
        rig.disk.remove(Self.usb)
        rig.disk.add(HeldStorageDisk.mount("/Volumes/Backup", from: "/dev/disk4s1", id: 3), description: StorageDiskDescription(volumeName: "Backup", isInternal: false))
        rig.watcher.fire()
        await rig.finishEventRefresh()
        #expect(try rig.names() == ["Macintosh HD", "Backup", "Share"])
    }

    @Test func aRenameWhileHiddenIsSeenWhenShown() async throws {
        let rig = Rig()
        defer { rig.tearDown() }
        await rig.startAndSettle()
        rig.source.setPaused(true)
        rig.disk.describe("disk3s1s1", StorageDiskDescription(volumeName: "Work", isInternal: true))
        rig.source.setPaused(false)
        await rig.finishRefresh()
        #expect(try rig.names().contains("Work"))
    }

    @Test func eventsStartNoSecondReadOfAHeldShare() async throws {
        let rig = Rig()
        defer { rig.tearDown() }
        rig.disk.hold(Self.share)
        rig.start()
        let first = Task { await rig.source.refresh() }
        #expect(await rig.disk.started.next() == Self.share)
        // The mounts, the startup disk, its description and its important space.
        for _ in 0..<4 { #expect(await rig.returned.next() != nil) }
        // The caller's limit and the read's own.
        #expect(await rig.clock.waitForSleepers(2))
        await rig.clock.advance(by: .seconds(2))
        let finished = await awaitBounded { await first.value }
        #expect(finished)
        rig.mountUSB()
        for _ in 0..<3 {
            rig.watcher.fire()
            await rig.finishEventRefresh()
        }
        #expect(rig.disk.count(Self.share) == 1)
        #expect(try rig.names() == ["Macintosh HD", "Share", "Stick"])
    }
}
