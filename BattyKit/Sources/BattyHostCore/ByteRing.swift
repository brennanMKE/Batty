// ByteRing.swift

import Foundation

/// The newest `capacity` bytes of a Terminal Session's output. Storage is
/// allocated once and never grows, so sustained output can't grow the helper.
public nonisolated struct ByteRing: Sendable {
    public let capacity: Int
    private var storage: [UInt8]
    private var start = 0
    public private(set) var count = 0
    public private(set) var totalWritten: UInt64 = 0

    public init(capacity: Int = 2 * 1024 * 1024) {
        precondition(capacity > 0)
        self.capacity = capacity
        self.storage = [UInt8](repeating: 0, count: capacity)
    }

    /// A ring holding `contents` (oldest first), as if `totalWritten`
    /// bytes had gone through it: the state a handoff across exec carries
    /// (#0716).
    public init(capacity: Int, restoring contents: Data, totalWritten: UInt64) {
        self.init(capacity: capacity)
        append(contents)
        self.totalWritten = max(totalWritten, UInt64(count))
    }

    /// Bytes overwritten before anyone read them back.
    public var droppedBytes: UInt64 {
        totalWritten - UInt64(count)
    }

    public var storageCapacity: Int {
        storage.capacity
    }

    public mutating func append(_ data: Data) {
        guard !data.isEmpty else { return }
        totalWritten += UInt64(data.count)
        let tail = data.count > capacity ? data.suffix(capacity) : data[...]
        tail.withUnsafeBytes { source in
            storage.withUnsafeMutableBytes { target in
                var writeIndex = (start + count) % capacity
                var offset = 0
                while offset < source.count {
                    let run = min(source.count - offset, capacity - writeIndex)
                    target.baseAddress!.advanced(by: writeIndex).copyMemory(from: source.baseAddress!.advanced(by: offset), byteCount: run)
                    offset += run
                    writeIndex = (writeIndex + run) % capacity
                }
            }
        }
        let newCount = count + tail.count
        if newCount > capacity {
            start = (start + newCount - capacity) % capacity
            count = capacity
        } else {
            count = newCount
        }
    }

    /// Oldest first.
    public func contents() -> Data {
        var data = Data(capacity: count)
        let firstRun = min(count, capacity - start)
        data.append(contentsOf: storage[start..<start + firstRun])
        if count > firstRun {
            data.append(contentsOf: storage[0..<count - firstRun])
        }
        return data
    }

    public mutating func removeAll() {
        start = 0
        count = 0
    }
}
