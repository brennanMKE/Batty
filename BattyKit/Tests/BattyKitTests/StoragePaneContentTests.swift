// StoragePaneContentTests.swift

import Foundation
import Observation
import Testing
@testable import BattyKit

@MainActor
final class FakeStorageSource: StorageSource {
    private(set) var started: (interval: Duration, paused: Bool)?
    private(set) var pauses: [Bool] = []
    private(set) var refreshes = 0
    private(set) var stops = 0
    private var onSnapshot: (@MainActor (StorageSnapshot) -> Void)?

    func start(interval: Duration, paused: Bool, onSnapshot: @escaping @MainActor (StorageSnapshot) -> Void) {
        started = (interval, paused)
        self.onSnapshot = onSnapshot
    }
    func setPaused(_ paused: Bool) { pauses.append(paused) }
    func refresh() async { refreshes += 1 }
    func stop() { stops += 1 }
    func deliver(_ snapshot: StorageSnapshot) { onSnapshot?(snapshot) }
}

private nonisolated final class ChangeFlag: @unchecked Sendable {
    var fired = false
}

@MainActor
struct StoragePaneContentTests {
    private static func snapshot(free: Int64, at seconds: TimeInterval) -> StorageSnapshot {
        StorageSnapshot(
            volumes: [StorageVolume(name: "V", mountPath: "/Volumes/V", fileSystem: "APFS", kind: .external, totalBytes: 100, freeBytes: free, state: .ok)],
            sampledAt: Date(timeIntervalSince1970: seconds))
    }

    @Test func hidingPausesAndShowingResumes() async {
        let source = FakeStorageSource()
        let content = StoragePaneContent(source: source)
        content.setUp(visible: true)
        defer { content.tearDown() }
        #expect(source.started?.interval == .seconds(10))
        #expect(source.started?.paused == false)
        content.setVisible(false)
        await content.refreshNow()
        #expect(source.refreshes == 0)
        content.setVisible(true)
        #expect(source.pauses == [true, false])
        await content.refreshNow()
        #expect(source.refreshes == 1)
    }

    @Test func anEqualSnapshotDoesNotNotify() {
        let source = FakeStorageSource()
        let content = StoragePaneContent(source: source)
        content.setUp(visible: true)
        defer { content.tearDown() }
        func notifies(_ snapshot: StorageSnapshot) -> Bool {
            let flag = ChangeFlag()
            withObservationTracking { _ = content.snapshot } onChange: { flag.fired = true }
            source.deliver(snapshot)
            return flag.fired
        }
        #expect(notifies(StorageSnapshot(volumes: [], sampledAt: Date(timeIntervalSince1970: 0))), "the first read, though it has no volumes")
        #expect(notifies(Self.snapshot(free: 50, at: 1)))
        #expect(!notifies(Self.snapshot(free: 50, at: 11)))
        #expect(notifies(Self.snapshot(free: 49, at: 21)))
    }

    @Test func tearDownStopsTheSource() {
        let source = FakeStorageSource()
        let content = StoragePaneContent(source: source)
        content.setUp(visible: true)
        content.tearDown()
        content.tearDown()
        #expect(source.stops == 1)
        source.deliver(Self.snapshot(free: 50, at: 1))
        #expect(content.snapshot == .empty)
    }
}
