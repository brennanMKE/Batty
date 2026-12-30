// OpenFileCensus.swift

import Darwin
import Foundation

/// Counts this process's open files, for a run that asks for it with
/// `BATTY_OPEN_FILE_CENSUS=<file>`. All tests of a target share one process, so its
/// open files explain failures that no single test causes.
package nonisolated enum OpenFileCensus {
    package static let path = ProcessInfo.processInfo.environment["BATTY_OPEN_FILE_CENSUS"]

    /// Reads the list itself, because `ProcessInspector` needs the main actor
    /// and the count must be of this moment.
    package static func summary() -> String {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let bytes = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, nil, 0)
        guard bytes > 0 else { return "open files unknown" }
        var open = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / stride + 256)
        let filled = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, &open, Int32(open.count * stride))
        guard filled > 0 else { return "open files unknown" }
        open.removeSubrange((Int(filled) / stride)...)
        let count = { (type: Int32) in open.count { $0.proc_fdtype == UInt32(type) } }
        let files = count(PROX_FDTYPE_VNODE), sockets = count(PROX_FDTYPE_SOCKET), pipes = count(PROX_FDTYPE_PIPE)
        let folders = Dictionary(grouping: open.filter { $0.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) }) { folder(of: $0.proc_fd) }
            .map { (path: $0.key, count: $0.value.count) }
            .sorted { ($1.count, $0.path) < ($0.count, $1.path) }
            .prefix(5)
            .map { "\($0.path) \($0.count)" }
        return "\(open.count) open: \(files) files, \(sockets) sockets, \(pipes) pipes, \(open.count - files - sockets - pipes) other; "
            + "most files in: \(folders.joined(separator: ", "))"
    }

    private static func folder(of fd: Int32) -> String {
        var info = vnode_fdinfowithpath()
        let size = Int32(MemoryLayout<vnode_fdinfowithpath>.stride)
        guard proc_pidfdinfo(getpid(), fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size else { return "(unresolved)" }
        let path = withUnsafeBytes(of: info.pvip.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return (path as NSString).deletingLastPathComponent
    }

    /// Appends one line to the census file; does nothing without one.
    package static func note(_ label: String) {
        guard let path else { return }
        let line = Array("\(Date().ISO8601Format(.iso8601(timeZone: .gmt, includingFractionalSeconds: true))) pid \(getpid()) \(label): \(summary())\n".utf8)
        let fd = open(path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return }
        _ = Darwin.write(fd, line, line.count)
        close(fd)
    }
}
