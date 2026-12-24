// TabForeground.swift

import Darwin
import Foundation
import GhosttyTerminal

extension TabRuntime {
    /// The process group in front in this Tab's terminal, which is its
    /// leader's pid; nil when there is none on this Mac.
    ///
    /// libghostty only knows it for a PTY it made. When BattyHost or Batty
    /// itself holds the PTY, the kernel's record of the shell names it. A
    /// remote Tab's processes aren't on this Mac.
    public var foregroundPID: pid_t? {
        foregroundPID(libghostty: terminalNSView?.foregroundPid)
    }

    func foregroundPID(libghostty: @autoclosure () -> pid_t?) -> pid_t? {
        if isRemote { return nil }
        let pid = hostBridge == nil ? libghostty() : shellRecord?.tpgid
        return pid.flatMap { $0 > 0 ? $0 : nil }
    }

    /// The path of this Tab's terminal device, such as `/dev/ttys004`, under
    /// the same rules as ``foregroundPID``.
    public var foregroundTTYName: String? {
        if isRemote { return nil }
        return hostBridge == nil ? terminalNSView?.ttyName : shellRecord?.terminalPath
    }

    /// Only while the shell is still a child of what started it: the news
    /// that it exited can be late or lost with the helper's connection, and
    /// macOS may have given its number to another process by then.
    private var shellRecord: ProcessRecord? {
        guard let shell = hostBridge?.shellPID, let record = processTable.record(of: shell), !record.isZombie,
              processTable.shellParentPids.contains(record.ppid) else { return nil }
        return record
    }
}
