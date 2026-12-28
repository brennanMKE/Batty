// StorageLevelTests.swift

import Foundation
import Testing
@testable import BattyKit

struct StorageLevelTests {
    private static let gb: Int64 = 1_000_000_000

    private func volume(total: Int64, free: Int64, important: Int64? = nil, state: StorageVolumeState = .ok, readOnly: Bool = false) -> StorageVolume {
        StorageVolume(name: "V", mountPath: "/Volumes/V", fileSystem: "APFS", kind: .external, isReadOnly: readOnly,
                      totalBytes: total, freeBytes: free, importantBytes: important, state: state)
    }

    @Test(arguments: [(101, .normal), (100, .nearlyFull), (51, .nearlyFull), (50, .critical), (0, .critical)] as [(Int64, StorageLevel)])
    func limitsByPercent(free: Int64, level: StorageLevel) {
        #expect(volume(total: 1000 * Self.gb, free: free * Self.gb).level == level)
        // Purgeable space counts as used.
        #expect(volume(total: 1000 * Self.gb, free: free * Self.gb, important: 900 * Self.gb).level == level)
    }

    @Test func limitsByAvailableSpace() {
        let total = 60 * Self.gb
        #expect(volume(total: total, free: 10 * Self.gb).level == .normal)
        #expect(volume(total: total, free: 10 * Self.gb - 1).level == .nearlyFull)
        #expect(volume(total: 50 * Self.gb, free: 5 * Self.gb).level == .nearlyFull)
        #expect(volume(total: 50 * Self.gb, free: 5 * Self.gb - 1).level == .critical)
        // What macOS can free is available: 8 GB free alone would be marked.
        #expect(volume(total: total, free: 8 * Self.gb, important: 12 * Self.gb).level == .normal)
    }

    @Test func smallVolumesGoByPercentOnly() {
        #expect(volume(total: 8 * Self.gb, free: 8 * Self.gb).level == .normal)
        #expect(volume(total: 50 * Self.gb - 1, free: 6 * Self.gb).level == .normal)
        #expect(volume(total: 8 * Self.gb, free: Self.gb / 2).level == .nearlyFull)
    }

    @Test func readOnlyIsNeverMarked() {
        #expect(volume(total: 100 * Self.gb, free: 0).level == .critical)
        #expect(volume(total: 100 * Self.gb, free: 0, readOnly: true).level == .normal)
    }

    @Test func notRespondingIsNeverMarked() {
        #expect(volume(total: 100 * Self.gb, free: 0, state: .notResponding).level == .normal)
        #expect(volume(total: 100 * Self.gb, free: 0, state: .checking).level == .normal)
    }

    @Test func purgeableIsLeftOutWhenNotPositive() {
        #expect(volume(total: 100, free: 40, important: 60).purgeableBytes == 20)
        #expect(volume(total: 100, free: 40, important: 40).purgeableBytes == nil)
        #expect(volume(total: 100, free: 40, important: 0).purgeableBytes == nil)
        #expect(volume(total: 100, free: 40).purgeableBytes == nil)
    }

    @Test func zeroTotalIsNotFull() {
        let empty = volume(total: 0, free: 0)
        #expect(empty.level == .normal)
        #expect(empty.usedFraction == 0)
    }
}
