// HostFDControl.swift

import Darwin
import Foundation

/// The descriptor and child-process calls a handoff across exec makes,
/// injected so tests can record them (#0716).
public nonisolated protocol HostFDControl: Sendable {
    func listFDs() -> [Int32]
    @discardableResult func setCloseOnExec(_ fd: Int32, _ on: Bool) -> Bool
    /// Open, and a terminal.
    func isValidTerminal(_ fd: Int32) -> Bool
    func close(_ fd: Int32)
    func childPIDs() -> [pid_t]
}

public nonisolated struct LiveHostFDControl: HostFDControl {
    public init() {}

    public func listFDs() -> [Int32] {
        let pid = getpid()
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return [] }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var infos = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride + 16)
        let used = infos.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        guard used > 0 else { return [] }
        return infos.prefix(Int(used) / stride).map(\.proc_fd)
    }

    public func setCloseOnExec(_ fd: Int32, _ on: Bool) -> Bool {
        let flags = fcntl(fd, F_GETFD)
        guard flags >= 0 else { return false }
        return fcntl(fd, F_SETFD, on ? flags | FD_CLOEXEC : flags & ~FD_CLOEXEC) == 0
    }

    public func isValidTerminal(_ fd: Int32) -> Bool {
        fcntl(fd, F_GETFD) >= 0 && isatty(fd) == 1
    }

    public func close(_ fd: Int32) {
        _ = Darwin.close(fd)
    }

    public func childPIDs() -> [pid_t] {
        var pids = [pid_t](repeating: 0, count: 4096)
        let bytes = pids.withUnsafeMutableBytes { proc_listchildpids(getpid(), $0.baseAddress, Int32($0.count)) }
        guard bytes > 0 else { return [] }
        // proc_listchildpids returns a count of pids on current macOS.
        let count = min(Int(bytes), pids.count)
        return pids.prefix(count).filter { $0 > 0 }
    }
}

/// Which descriptors cross exec: exactly `keep`. Everything else at 3 or
/// above gets close-on-exec.
public nonisolated enum HostExecPreparation {
    public static func prepare(keeping keep: Set<Int32>, fdControl: any HostFDControl) {
        for fd in fdControl.listFDs() where fd > 2 && !keep.contains(fd) {
            fdControl.setCloseOnExec(fd, true)
        }
        for fd in keep {
            fdControl.setCloseOnExec(fd, false)
        }
    }

    /// After a failed exec: the masters go back to close-on-exec and the
    /// handoff file is closed.
    public static func rollback(masters: [Int32], handoffFD: Int32, fdControl: any HostFDControl) {
        for fd in masters { fdControl.setCloseOnExec(fd, true) }
        fdControl.close(handoffFD)
    }

    /// In a resumed image, before anything else opens a descriptor: any fd
    /// above 2 not in `expected` leaked across exec. Returns them, closed.
    public static func closeUnexpected(keeping expected: Set<Int32>, fdControl: any HostFDControl) -> [Int32] {
        let leaked = fdControl.listFDs().filter { $0 > 2 && !expected.contains($0) }
        leaked.forEach { fdControl.close($0) }
        return leaked
    }
}
