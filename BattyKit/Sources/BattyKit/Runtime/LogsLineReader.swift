// LogsLineReader.swift

import BelfryProtocol
import Foundation

/// Turns `log stream --style ndjson` pipe reads into entries. Runs on the pipe's reader queue, so
/// line splitting, JSON decoding and message capping stay off the main actor.
nonisolated struct LogsLineReader {
    struct Output: Equatable {
        var entries: [LogsEntry] = []
        /// Lines discarded for being over `maxLineBytes`.
        var dropped: UInt64 = 0
        /// At least one complete line arrived in this read, records or not (`log`'s
        /// `Filtering the log data` banner counts): `log` accepted the predicate.
        var sawLine = false
    }

    static let maxLineBytes = 65_536
    private static let newline = UInt8(ascii: "\n")

    private var carry = Data()
    /// The current line already passed `maxLineBytes`; discard up to its newline.
    private var discarding = false
    let maxLineBytes: Int

    init(maxLineBytes: Int = LogsLineReader.maxLineBytes) {
        self.maxLineBytes = maxLineBytes
    }

    mutating func read(_ data: Data) -> Output {
        var output = Output()
        var start = data.startIndex
        while let newlineIndex = data[start...].firstIndex(of: Self.newline) {
            let piece = data[start..<newlineIndex]
            start = data.index(after: newlineIndex)
            output.sawLine = true
            if discarding {
                discarding = false
                carry.removeAll(keepingCapacity: true)
                output.dropped += 1
                continue
            }
            if carry.count + piece.count > maxLineBytes {
                carry.removeAll(keepingCapacity: true)
                output.dropped += 1
                continue
            }
            let line: Data
            if carry.isEmpty {
                line = Data(piece)
            } else {
                carry.append(piece)
                line = carry
                carry = Data()
            }
            if let entry = Self.entry(line) {
                output.entries.append(entry)
            }
        }
        let rest = data[start...]
        if !rest.isEmpty, !discarding {
            if carry.count + rest.count > maxLineBytes {
                carry.removeAll(keepingCapacity: true)
                discarding = true
            } else {
                carry.append(rest)
            }
        }
        return output
    }

    static func entry(_ line: Data) -> LogsEntry? {
        guard line.first == UInt8(ascii: "{"),
              let record = MacOSLogEntry.decode(line: line)?.record() else { return nil }
        return LogsEntry(record)
    }
}
