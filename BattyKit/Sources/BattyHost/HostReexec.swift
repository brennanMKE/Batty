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
        guard let fd = HostHandoffFile.write(data) else { return false }
        guard HostHandoffFile.holds(state, helperPID: getpid(), in: fd) else {
            logger.error("exec skipped: the handoff file doesn't hold the state")
            close(fd)
            return false
        }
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
}
