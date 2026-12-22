// RemoteTerminalLocator.swift

import Darwin
import Foundation

public nonisolated struct ProcessEntry: Equatable, Sendable {
    public var parent: pid_t
    /// The controlling terminal's name under `/dev`, or nil without one.
    public var device: String?
    public var name: String

    public init(parent: pid_t, device: String?, name: String) {
        self.parent = parent
        self.device = device
        self.name = name
    }
}

/// Finds the terminal Belfry shows by walking from a process to its parents.
/// `/dev/tty` alone isn't enough: an agent's shell often has no terminal, or
/// has a private one whose output the agent captures. The outermost terminal
/// below Belfry's server program is the one on screen.
public nonisolated enum RemoteTerminalLocator {
    public struct Location: Equatable, Sendable {
        /// Nil when no process on the way has a terminal.
        public var devicePath: String?
        public var isInsideTmux: Bool
        public var isInsideScreen: Bool

        public init(devicePath: String?, isInsideTmux: Bool, isInsideScreen: Bool) {
            self.devicePath = devicePath
            self.isInsideTmux = isInsideTmux
            self.isInsideScreen = isInsideScreen
        }
    }

    static let maxSteps = 64

    /// Matched whole against `p_comm`, which holds at most 16 characters
    /// (`MAXCOMLEN`): a longer name arrives cut and must be listed cut.
    static let belfryPrograms: Set<String> = ["belfry-host", "belfry-host-beta"]

    /// No default table, so a test can never find the runner's own terminal.
    public static func locate(from start: pid_t, table: (pid_t) -> ProcessEntry?) -> Location {
        var outermost: String?
        var own: String?
        var tmux = false
        var screen = false
        var pid = start
        for step in 0..<maxSteps {
            guard pid > 1, let entry = table(pid) else { break }
            let name = entry.name.lowercased()
            if belfryPrograms.contains(name) { break }
            if name == "tmux" { tmux = true }
            if name == "screen" || name.hasPrefix("screen-") { screen = true }
            if step == 0 { own = entry.device }
            outermost = entry.device ?? outermost
            pid = entry.parent
        }
        // After `su` the device belongs to another user, but `/dev/tty` opens.
        let path = outermost.map { $0 == own ? "/dev/tty" : "/dev/\($0)" }
        return Location(devicePath: path, isInsideTmux: tmux, isInsideScreen: screen)
    }
}

public nonisolated enum LiveProcessTable {
    public static func entry(pid: pid_t) -> ProcessEntry? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size == MemoryLayout<kinfo_proc>.stride else { return nil }
        let name = withUnsafeBytes(of: info.kp_proc.p_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return ProcessEntry(parent: info.kp_eproc.e_ppid, device: deviceName(info.kp_eproc.e_tdev), name: name)
    }

    private static func deviceName(_ device: dev_t) -> String? {
        guard device != -1 else { return nil }
        var buffer = [CChar](repeating: 0, count: 128)
        guard devname_r(device, S_IFCHR, &buffer, Int32(buffer.count)) != nil else { return nil }
        let name = String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        return name.isEmpty || name.hasPrefix("?") ? nil : name
    }
}
