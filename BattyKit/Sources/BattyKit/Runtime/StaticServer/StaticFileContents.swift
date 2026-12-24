// StaticFileContents.swift

import Foundation

/// A served file, read with `pread` and never mapped: another program may cut
/// the file just before it is mapped, and touching a mapped page past the
/// file's end is a `SIGBUS`, which ends the app.
nonisolated final class StaticFileContents {
    /// `pread`'s arguments and result, so a test can change the file between two reads.
    typealias Read = (_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int, _ offset: Int) -> Int

    static let systemRead: @Sendable (Int32, UnsafeMutableRawPointer, Int, Int) -> Int = { pread($0, $1, $2, off_t($3)) }
    static let pieceSize = 256 * 1024

    /// The size when the file was opened.
    let size: Int
    private let descriptor: Int32
    private let read: Read

    /// Nil unless `path` is a regular file that can be opened. `O_NONBLOCK`
    /// keeps a pipe put there since the path was looked up from blocking.
    init?(path: String, read: @escaping Read = StaticFileContents.systemRead) {
        let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        guard let size = Self.regularFileSize(descriptor) else {
            close(descriptor)
            return nil
        }
        self.descriptor = descriptor
        self.size = size
        self.read = read
    }

    deinit { close(descriptor) }

    /// The size now, which differs from `size` once the file was rewritten.
    var currentSize: Int { Self.regularFileSize(descriptor) ?? 0 }

    /// The bytes of `range`, or fewer if the file ends before it does. Nil if
    /// a read fails.
    func bytes(in range: Range<Int>) -> Data? {
        var data = Data(count: range.count)
        let filled = data.withUnsafeMutableBytes { buffer -> Int? in
            guard let base = buffer.baseAddress else { return 0 }
            var filled = 0
            while filled < range.count {
                let count = read(descriptor, base + filled, min(Self.pieceSize, range.count - filled), range.lowerBound + filled)
                if count < 0 {
                    if errno == EINTR { continue }
                    return nil
                }
                if count == 0 { break }
                filled += count
            }
            return filled
        }
        guard let filled else { return nil }
        if filled < data.count { data.removeSubrange(filled...) }
        return data
    }

    private static func regularFileSize(_ descriptor: Int32) -> Int? {
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return Int(info.st_size)
    }
}
