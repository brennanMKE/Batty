// StorageFormattingTests.swift

import Foundation
import Testing
@testable import BattyKit

struct StorageFormattingTests {
    private func volume(free: Int64, important: Int64? = nil, state: StorageVolumeState = .ok) -> StorageVolume {
        StorageVolume(name: "Macintosh HD", mountPath: "/", fileSystem: "APFS", kind: .internal, totalBytes: 994_700_000_000,
                      freeBytes: free, importantBytes: important, state: state)
    }

    /// Compared with the formatter, since the separators follow the Mac's region.
    @Test func bytesAsFinderShowsThem() {
        #expect(StorageFormatting.bytes(994_700_000_000) == ByteCountFormatter.string(fromByteCount: 994_700_000_000, countStyle: .file))
        #expect(StorageFormatting.bytes(2_000_000_000_000).hasPrefix("2"), "decimal units")
        #expect(StorageFormatting.purgeable(volume(free: 5)) == nil)
    }

    @Test func percentIsRoundedDown() {
        #expect(StorageFormatting.percentUsed(volume(free: 99_500_000_000)) == "89% used")
        #expect(StorageFormatting.percentUsed(volume(free: 1)) == "99% used")
        #expect(StorageFormatting.percentUsed(volume(free: 0)) == "100% used")
    }

    @Test func aWholePercentIsNotRoundedToTheOneBelow() {
        for percent in 0...100 {
            var exact = volume(free: Int64(100 - percent) * 1_000_000_000)
            exact.totalBytes = 100_000_000_000
            #expect(StorageFormatting.percentUsed(exact) == "\(percent)% used")
        }
        var unknown = volume(free: 0)
        unknown.totalBytes = 0
        #expect(StorageFormatting.percentUsed(unknown) == "0% used")
    }

    @Test func accessibilityTextNamesTheMark() {
        let marked = StorageFormatting.accessibilityText(volume(free: 80_000_000_000))
        #expect(marked.hasPrefix("Macintosh HD, APFS, Nearly full, 91% used, "))
        #expect(StorageFormatting.accessibilityText(volume(free: 1_000_000_000)).contains("Critical"))
        let normal = StorageFormatting.accessibilityText(volume(free: 500_000_000_000), sharingWith: ["B"])
        #expect(!normal.contains("Nearly full"))
        #expect(normal.hasSuffix("Shares its space with \u{201C}B\u{201D}"))
        #expect(StorageFormatting.accessibilityText(volume(free: 0, state: .notResponding)) == "Macintosh HD, APFS, Not responding")
    }
}
