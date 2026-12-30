// PTYMasterReader.swift

import Darwin
import Foundation

/// Reads a PTY master until every slave fd is closed (EOF or EIO), as an
/// event: a read source plus a continuation. `bound` is a hang guard only.
package nonisolated enum PTYMasterReader {
    package static func readToEnd(fd: Int32, bound: TimeInterval = TestBounds.hangGuard) async -> String? {
        await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            let queue = DispatchQueue(label: "PTYMasterReader")
            let once = ResumeOnce(continuation)
            let collected = LockedData()
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            let timeout = DispatchWorkItem {
                source.cancel()
                once.resume(nil)
            }
            once.setOnResumed { timeout.cancel() }
            source.setEventHandler {
                var buffer = [UInt8](repeating: 0, count: 4096)
                let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, 4096) }
                if count > 0 {
                    collected.append(Data(buffer[0..<count]))
                } else if count == 0 || (errno != EAGAIN && errno != EINTR) {
                    source.cancel()
                    once.resume(String(decoding: collected.value, as: UTF8.self))
                }
            }
            source.resume()
            queue.asyncAfter(deadline: .now() + bound, execute: timeout)
        }
    }
}

package nonisolated final class LockedData: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    package init() {}

    package func append(_ more: Data) {
        lock.withLock { data.append(more) }
    }

    package var value: Data {
        lock.withLock { data }
    }
}
