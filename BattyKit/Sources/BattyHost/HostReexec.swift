// HostReexec.swift

import BattyHostCore
import BattyXPCCore
import Darwin
import Foundation
import HostProtocol
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "HostReexec")

/// Replaces this process's image with the updated BattyHost at `path`,
/// keeping the pid, so the shells stay its children (#0716).
nonisolated enum HostReexec {
    /// Call on the supervisor's queue, so no read lands between export and
    /// exec. Returns only when the exec didn't happen; nothing has changed
    /// then.
    static func perform(path: String, supervisor: HostSupervisor, fdControl: any HostFDControl) -> Bool {
        let state: HostHandoffState
        do {
            state = try supervisor.exportHandoff()
        } catch {
            logger.error("exec skipped: \(String(describing: error), privacy: .public)")
            return false
        }
        let data: Data
        do {
            data = try HostHandoffEnvelope.encode(state, helperPID: getpid())
        } catch {
            logger.error("handoff encode failed: \(String(describing: error), privacy: .public)")
            return false
        }
        guard let fd = writeHandoffFile(data) else { return false }
        let masters = state.liveMasterFDs
        HostExecPreparation.prepare(keeping: Set(masters + [fd]), fdControl: fdControl)
        logger.notice("exec \(path, privacy: .public) --resume \(fd, privacy: .public) sessions=\(state.sessions.count, privacy: .public) bytes=\(data.count, privacy: .public)")
        let argv: [UnsafeMutablePointer<CChar>?] = [strdup(path), strdup("--resume"), strdup(String(fd)), nil]
        execv(path, argv)
        let failure = errno
        argv.forEach { free($0) }
        logger.error("execv failed errno=\(failure, privacy: .public)")
        HostExecPreparation.rollback(masters: masters, handoffFD: fd, fdControl: fdControl)
        return false
    }

    /// An unlinked temp file, not a pipe: the state can be megabytes, and a
    /// writer must not block on a full pipe.
    private static func writeHandoffFile(_ data: Data) -> Int32? {
        var dir = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard confstr(_CS_DARWIN_USER_TEMP_DIR, &dir, dir.count) > 0 else { return nil }
        var template = Array((String(cString: dir) + "battyhost-handoff.XXXXXX").utf8CString)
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
                let written = write(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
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

    /// The whole handoff file; the descriptor is closed.
    static func readHandoff(fd: Int32) -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        _ = lseek(fd, 0, SEEK_SET)
        while true {
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { break }
            data.append(contentsOf: buffer[0..<count])
        }
        close(fd)
        return data
    }
}
