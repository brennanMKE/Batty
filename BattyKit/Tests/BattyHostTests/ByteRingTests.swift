// ByteRingTests.swift

import BattyHostCore
import Foundation
import Testing

nonisolated struct ByteRingTests {
    private func bytes(_ text: String) -> Data { Data(text.utf8) }

    @Test func restoresContentsAndTotalWritten() {
        var ring = ByteRing(capacity: 4)
        ring.append(Data("abcdefg".utf8))
        var restored = ByteRing(capacity: 4, restoring: ring.contents(), totalWritten: ring.totalWritten)
        #expect(restored.contents() == Data("defg".utf8))
        #expect(restored.totalWritten == 7)
        #expect(restored.droppedBytes == 3)
        restored.append(Data("h".utf8))
        #expect(restored.contents() == Data("efgh".utf8))
        #expect(restored.totalWritten == 8)
    }

    @Test func keepsNewestBytesWhenFull() {
        var ring = ByteRing(capacity: 8)
        ring.append(bytes("abcdef"))
        ring.append(bytes("ghij"))
        #expect(ring.contents() == bytes("cdefghij"))
        #expect(ring.droppedBytes == 2)
        #expect(ring.totalWritten == 10)
    }

    @Test func contentsOldestFirstAcrossWrap() {
        var ring = ByteRing(capacity: 5)
        for chunk in ["ab", "cd", "ef", "g"] { ring.append(bytes(chunk)) }
        #expect(ring.contents() == bytes("cdefg"))
        ring.append(bytes("h"))
        #expect(ring.contents() == bytes("defgh"))
    }

    @Test func appendLargerThanCapacityKeepsTail() {
        var ring = ByteRing(capacity: 4)
        ring.append(bytes("x"))
        ring.append(bytes("0123456789"))
        #expect(ring.contents() == bytes("6789"))
        #expect(ring.count == 4)
    }

    @Test func memoryDoesNotGrowPastCapacity() {
        var ring = ByteRing(capacity: 4096)
        let before = ring.storageCapacity
        let chunk = Data(repeating: 0x79, count: 1000)
        for _ in 0..<41 { ring.append(chunk) }
        #expect(ring.storageCapacity == before)
        #expect(ring.count == 4096)
        #expect(ring.contents().count == 4096)
    }

    @Test func emptyRingHasNoContents() {
        let ring = ByteRing(capacity: 4)
        #expect(ring.contents().isEmpty)
        #expect(ring.droppedBytes == 0)
    }
}
