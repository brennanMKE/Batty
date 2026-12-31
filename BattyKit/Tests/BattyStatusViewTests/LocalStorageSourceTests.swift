// LocalStorageSourceTests.swift

@testable import BattyHostTestSupport
import Darwin
import Foundation
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

@MainActor
struct LocalStorageSourceTests {
    private static let usb = "/Volumes/USB"
    private static let share = "/Volumes/Share"

    /// A startup disk, a USB disk and a share, read on a clock the test moves.
    @MainActor
    private struct Rig {
        let disk = HeldStorageDisk()
        let clock = TestClock()
        let reads: FolderReads
        let source: LocalStorageSource
        let snapshots = AsyncMailbox<StorageSnapshot>()
        let returned = AsyncMailbox<String>()

        init() {
            reads = FolderReads(clock: clock, homeDirectory: "/Users/test")
            source = LocalStorageSource(clock: clock, disk: disk.disk, reads: reads, watcher: FakeMountWatcher())
            reads.onReturn = { [returned] in returned.put($0) }
            disk.add(HeldStorageDisk.mount("/", from: "/dev/disk3s1s1", flags: MNT_LOCAL | MNT_RDONLY, id: 1),
                     description: StorageDiskDescription(volumeName: "Macintosh HD", isInternal: true))
            disk.add(HeldStorageDisk.mount("/System/Volumes/Data", from: "/dev/disk3s5", flags: MNT_LOCAL | MNT_DONTBROWSE, id: 2))
            disk.add(HeldStorageDisk.mount(usb, from: "/dev/disk4s1", id: 3), description: StorageDiskDescription(volumeName: "Stick", isInternal: false, bus: "USB"))
            disk.add(HeldStorageDisk.mount(share, from: "//me@nas/Share", type: "smbfs", flags: 0, id: 4))
            disk.setImportant(700_000_000_000)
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

        func latest() throws -> StorageSnapshot { try #require(snapshots.buffered.last) }

        func volume(_ path: String) throws -> StorageVolume {
            try #require(try latest().volumes.first { $0.mountPath == path })
        }

        /// Starts with `what` held, and lets its deadline pass once nothing else is being read.
        func startAndPassTheDeadline(holding what: String) async {
            disk.hold(what)
            start()
            let refresh = Task { await source.refresh() }
            #expect(await disk.started.next() == what)
            await waitForTheOtherReads(holding: what)
            // The caller's limit and the read's own.
            #expect(await clock.waitForSleepers(2))
            await clock.advance(by: .seconds(2))
            let finished = await awaitBounded { await refresh.value }
            #expect(finished)
        }

        /// Everything but `what` has returned: the mounts, three volumes, the descriptions and the important space.
        func waitForTheOtherReads(holding what: String) async {
            for _ in 0..<5 { #expect(await returned.next() != nil) }
        }

        func tearDown() {
            source.stop()
            disk.releaseAll()
        }
    }

    @Test func deliversEveryVolumeOnStart() async throws {
        let rig = Rig()
        defer { rig.tearDown() }
        rig.start()
        await rig.finishRefresh()
        let volumes = try rig.latest().volumes
        #expect(volumes.map(\.name) == ["Macintosh HD", "Share", "Stick"])
        #expect(volumes.allSatisfy { $0.state == .ok && $0.freeBytes == 500_000_000_000 })
        #expect(volumes.map(\.importantBytes) == [700_000_000_000, nil, nil])
        #expect(try rig.latest().sampledAt == rig.clock.now)
    }

    @Test func readsAgainAfterTenSeconds() async throws {
        let rig = Rig()
        defer { rig.tearDown() }
        rig.start()
        await rig.finishRefresh()
        #expect(await rig.clock.waitForSleepers(1))
        rig.disk.setFree(Self.usb, 42)
        #expect(await rig.clock.advance(by: .seconds(9)) == 0)
        #expect(rig.disk.count(Self.usb) == 1)
        #expect(await rig.clock.advance(by: .seconds(1)) == 1)
        let updated = await rig.snapshots.next { $0.volumes.contains { $0.freeBytes == 42 } }
        #expect(updated != nil)
        #expect(rig.disk.count(Self.usb) == 2)
    }

    @Test func aHeldVolumeDoesNotDelayTheOthers() async throws {
        let rig = Rig()
        defer { rig.tearDown() }
        rig.disk.hold(Self.share)
        rig.start()
        let others = await rig.snapshots.next {
            $0.volumes.filter { $0.mountPath != "/Volumes/Share" }.map(\.state) == [.ok, .ok]
        }
        #expect(others?.volumes.first { $0.mountPath == Self.share }?.state == .checking)
        #expect(rig.clock.now == Date(timeIntervalSince1970: 0))
    }

    @Test func aHeldVolumeSaysNotRespondingAfterTwoSeconds() async throws {
        let rig = Rig()
        defer { rig.tearDown() }
        await rig.startAndPassTheDeadline(holding: Self.share)
        #expect(try rig.volume(Self.share).state == .notResponding)
        #expect(try rig.volume(Self.usb).state == .ok)
    }

    @Test func aVolumeStillHeldStartsNoSecondRead() async throws {
        let rig = Rig()
        defer { rig.tearDown() }
        await rig.startAndPassTheDeadline(holding: Self.share)
        // Ends without the clock: the volume is known not to answer.
        await rig.finishRefresh()
        await rig.finishRefresh()
        #expect(rig.disk.count(Self.share) == 1)
        #expect(rig.disk.count(Self.usb) >= 3)
        #expect(try rig.volume(Self.share).state == .notResponding)
    }

    @Test func twoSourcesShareOneReadOfAHeldVolume() async throws {
        let rig = Rig()
        let second = LocalStorageSource(clock: rig.clock, disk: rig.disk.disk, reads: rig.reads, watcher: FakeMountWatcher())
        let secondSnapshots = AsyncMailbox<StorageSnapshot>()
        defer {
            second.stop()
            rig.tearDown()
        }
        rig.disk.hold(Self.share)
        rig.start()
        let first = Task { await rig.source.refresh() }
        #expect(await rig.disk.started.next() == Self.share)
        await rig.waitForTheOtherReads(holding: Self.share)
        second.start(interval: .seconds(10), paused: false) { secondSnapshots.put($0) }
        let other = Task { await second.refresh() }
        await rig.waitForTheOtherReads(holding: Self.share)
        #expect(await rig.clock.waitForSleepers(3))
        await rig.clock.advance(by: .seconds(2))
        let finished = await awaitBounded {
            await first.value
            await other.value
        }
        #expect(finished)
        #expect(rig.disk.count(Self.share) == 1)
        for snapshot in [try rig.latest(), try #require(secondSnapshots.buffered.last)] {
            #expect(snapshot.volumes.first { $0.mountPath == Self.share }?.state == .notResponding)
        }
    }

    @Test func aReleasedVolumeShowsNumbersAtTheNextRefresh() async throws {
        let rig = Rig()
        defer { rig.tearDown() }
        await rig.startAndPassTheDeadline(holding: Self.share)
        rig.disk.release(Self.share)
        #expect(await rig.returned.next { $0 == "/Volumes/Share" } != nil)
        await rig.finishRefresh()
        #expect(try rig.volume(Self.share).state == .ok)
        #expect(try rig.volume(Self.share).freeBytes == 500_000_000_000)
    }

    @Test func aVolumeThatStopsRespondingKeepsItsLastSizes() async throws {
        let rig = Rig()
        defer { rig.tearDown() }
        rig.start()
        await rig.finishRefresh()
        rig.disk.setSpace(Self.share, .failure(FolderDiskError(code: ETIMEDOUT)))
        await rig.finishRefresh()
        #expect(try rig.volume(Self.share).state == .notResponding)
        #expect(try rig.volume(Self.share).totalBytes == 1_000_000_000_000)
    }

    @Test func aHeldImportantReadCostsOnlyThePurgeableLine() async throws {
        let rig = Rig()
        defer { rig.tearDown() }
        await rig.startAndPassTheDeadline(holding: HeldStorageDisk.important)
        #expect(try rig.latest().volumes.allSatisfy { $0.state == .ok })
        #expect(try rig.volume("/").purgeableBytes == nil)
    }

    @Test func heldDescriptionsStillShowTheVolumes() async throws {
        let rig = Rig()
        defer { rig.tearDown() }
        await rig.startAndPassTheDeadline(holding: HeldStorageDisk.descriptions)
        #expect(try rig.latest().volumes.allSatisfy { $0.state == .ok })
        #expect(try rig.volume("/").kind == .internal)
        #expect(try rig.volume(Self.usb).name == "USB")
        #expect(try rig.volume(Self.usb).kind == .external)
    }

    @Test func aDiskIsDescribedOnce() async throws {
        let rig = Rig()
        defer { rig.tearDown() }
        rig.start()
        await rig.finishRefresh()
        await rig.finishRefresh()
        #expect(rig.disk.count(HeldStorageDisk.descriptions) == 1)
        // Another disk under the same device name.
        rig.disk.remove(Self.usb)
        rig.disk.add(HeldStorageDisk.mount(Self.usb, from: "/dev/disk4s1", id: 9), description: StorageDiskDescription(volumeName: "Other", isInternal: false))
        await rig.finishRefresh()
        #expect(try rig.volume(Self.usb).name == "Other")
    }

    @Test func aVolumeUnmountedDuringTheReadIsDropped() async throws {
        let rig = Rig()
        defer { rig.tearDown() }
        rig.disk.setSpace(Self.usb, .success(StorageSpace(mountPath: "/", totalBytes: 7, freeBytes: 7)))
        rig.disk.setSpace(Self.share, .failure(FolderDiskError(code: ENOENT)))
        rig.start()
        await rig.finishRefresh()
        #expect(try rig.latest().volumes.map(\.mountPath) == ["/"])
    }

    @Test func aVolumeGoneFromTheListDisappears() async throws {
        let rig = Rig()
        defer { rig.tearDown() }
        rig.start()
        await rig.finishRefresh()
        #expect(try rig.latest().volumes.count == 3)
        rig.disk.remove(Self.usb)
        await rig.finishRefresh()
        #expect(try rig.latest().volumes.map(\.mountPath) == ["/", Self.share])
    }

    @Test func pausedReadsNothing() async throws {
        let rig = Rig()
        defer { rig.tearDown() }
        rig.start(paused: true)
        await rig.finishRefresh()
        #expect(rig.disk.asked.isEmpty)
        rig.source.setPaused(false)
        await rig.finishRefresh()
        #expect(await rig.clock.waitForSleepers(1))
        let asked = rig.disk.asked.count
        #expect(asked > 0)
        rig.source.setPaused(true)
        #expect(rig.clock.pendingCount == 0)
        await rig.finishRefresh()
        #expect(rig.disk.asked.count == asked)
    }

    @Test func anAnswerAfterAPauseIsDropped() async throws {
        let rig = Rig()
        defer { rig.tearDown() }
        rig.disk.hold(Self.usb)
        rig.start()
        let refresh = Task { await rig.source.refresh() }
        #expect(await rig.disk.started.next() == Self.usb)
        await rig.waitForTheOtherReads(holding: Self.usb)
        rig.source.setPaused(true)
        let delivered = rig.snapshots.buffered.count
        rig.disk.release(Self.usb)
        #expect(await rig.returned.next { $0 == "/Volumes/USB" } != nil)
        let finished = await awaitBounded { await refresh.value }
        #expect(finished)
        #expect(rig.snapshots.buffered.count == delivered)
    }

    @Test func stopIsFinal() async throws {
        let rig = Rig()
        defer { rig.tearDown() }
        rig.start()
        await rig.finishRefresh()
        #expect(await rig.clock.waitForSleepers(1))
        rig.source.stop()
        #expect(rig.clock.pendingCount == 0)
        let delivered = rig.snapshots.buffered.count, asked = rig.disk.asked.count
        rig.source.setPaused(false)
        rig.start()
        await rig.finishRefresh()
        #expect(rig.snapshots.buffered.count == delivered)
        #expect(rig.disk.asked.count == asked)
    }

    @Test func importantSpaceIsAskedForTheStartupDiskOnly() async throws {
        let rig = Rig()
        defer { rig.tearDown() }
        rig.start()
        await rig.finishRefresh()
        #expect(rig.disk.count(HeldStorageDisk.important) == 1)
        #expect(rig.disk.count("/System/Volumes/Data") == 0, "a hidden volume isn't read")
        rig.disk.remove("/")
        await rig.finishRefresh()
        #expect(rig.disk.count(HeldStorageDisk.important) == 1)
    }

    @Test func noReadRunsOnTheMainThread() async throws {
        let rig = Rig()
        defer { rig.tearDown() }
        rig.start()
        await rig.finishRefresh()
        #expect(Set(rig.disk.asked) == [HeldStorageDisk.mounts, HeldStorageDisk.important, HeldStorageDisk.descriptions, "/", Self.usb, Self.share])
        #expect(!rig.disk.touchedTheMainThread)
    }
}
