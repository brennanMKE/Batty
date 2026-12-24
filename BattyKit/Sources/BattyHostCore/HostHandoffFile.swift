// HostHandoffFile.swift

import Darwin
import Foundation
import os

nonisolated private let logger = Logger(subsystem: HostLogging.subsystem, category: "HostHandoffFile")

/// The file a handoff crosses exec in: unlinked, so only its descriptor
/// leads to it. Not a pipe: the state can be megabytes, and a writer must not
/// block on a full pipe.
public nonisolated enum HostHandoffFile {
    /// Nil when it couldn't be written in full.
    public static func write(_ data: Data) -> Int32? {
        var dir = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard confstr(_CS_DARWIN_USER_TEMP_DIR, &dir, dir.count) > 0 else { return nil }
        let folder = String(decoding: dir.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        var template = Array((folder + "battyhost-handoff.XXXXXX").utf8CString)
        let fd = mkstemp(&template)
        guard fd >= 0 else {
            logger.error("mkstemp failed errno=\(errno, privacy: .public)")
            return nil
        }
        unlink(template)
        _ = fchmod(fd, 0o600)
        let ok = data.withUnsafeBytes { buffer -> Bool in
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                if written < 0, errno == EINTR { continue }
                guard written > 0 else { return false }
                offset += written
            }
            return true
        }
        guard ok, lseek(fd, 0, SEEK_SET) == 0 else {
            logger.error("handoff write failed errno=\(errno, privacy: .public)")
            close(fd)
            return nil
        }
        return fd
    }

    /// The whole file, from its start. Leaves the descriptor open.
    public static func read(_ fd: Int32) -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        _ = lseek(fd, 0, SEEK_SET)
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { break }
            data.append(contentsOf: buffer[0..<count])
        }
        return data
    }

    /// Whether the next image will read exactly `state` from the file. Asked
    /// before the exec, while nothing has changed yet: afterwards the shells
    /// of a state that can't be read are all but lost.
    public static func holds(_ state: HostHandoffState, helperPID: Int32, in fd: Int32) -> Bool {
        do {
            return try HostHandoffEnvelope.decode(read(fd), expectedHelperPID: helperPID) == state
        } catch {
            logger.error("handoff file can't be read back: \(String(describing: error), privacy: .public)")
            return false
        }
    }
}
