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

    /// Whether a program runs in this Tab's terminal on this Mac, read from the
    /// process table now. For the moment of a close: a few `sysctl` calls, no
    /// waiting. Always `.idle` for a remote Tab, whose terminal a close doesn't
    /// end.
    var localActivity: ForegroundActivity {
        localActivity(settingsShell: SettingsPreference.resolvedShell(), libghostty: terminalNSView?.foregroundPid)
    }

    func localActivity(settingsShell: String, libghostty: pid_t?) -> ForegroundActivity {
        if isRemote { return .idle }
        if commandRun.phase.isRunning { return .running(program: runningTrackedCommand.map(CloseRefusal.display)) }
        if commandRun.mayBeRunning { return .unknown }
        if holdsNoProgram(libghostty: libghostty) { return .idle }
        guard let pid = foregroundPID(libghostty: libghostty), let leader = processTable.record(of: pid),
              !leader.isZombie, leader.pgid == pid else {
            // Libghostty can go on naming the group of a command that has ended.
            return hostBridge == nil && commandRun.endedWithItsTerminal ? .idle : .unknown
        }
        let shells = StuckMouseReportGuard.shellNames.union([(settingsShell as NSString).lastPathComponent])
        guard leader.name == Self.loginName || leader.name == Self.shellWithoutJobGroups else {
            return activity(of: leader, shells: shells)
        }
        return activityInSharedGroup(leader: leader, shells: shells)
    }

    /// Nothing was started, or what ran has ended and nothing took its place.
    private func holdsNoProgram(libghostty: pid_t?) -> Bool {
        if shellExited { return true }
        guard (hostBridge == nil ? libghostty ?? 0 : hostBridge?.shellPID ?? 0) == 0 else { return false }
        return commandRun.endedWithItsTerminal || (hostBridge?.holdsNoProgram ?? !terminalDelegate.hasAttachedSurface)
    }

    private func activity(of process: ProcessRecord, shells: Set<String>) -> ForegroundActivity {
        guard process.uid == getuid() else { return .running(program: nil) }
        let arguments = processTable.arguments(of: process.pid)
        var name = process.name
        // The kernel cuts the name.
        if name.utf8.count >= Int(MAXCOMLEN), let program = arguments?.first.map({ ($0 as NSString).lastPathComponent }), program.hasPrefix(name) {
            name = program
        }
        return ForegroundActivity.of(name: name, arguments: arguments, shells: shells)
    }

    /// `/usr/bin/login`, which libghostty starts the shell with.
    private static let loginName = "login"
    /// Elvish stays in the group it was started in and runs its programs there.
    private static let shellWithoutJobGroups = "elvish"

    /// The leader alone doesn't tell here: the shell and what it runs are both
    /// in the leader's group.
    private func activityInSharedGroup(leader: ProcessRecord, shells: Set<String>) -> ForegroundActivity {
        let members = processTable.snapshot().liveMembers(ofGroup: leader.pid)
        guard members.contains(where: { $0.pid == leader.pid }) else { return .unknown }
        var others = members.filter { $0.pid != leader.pid }
        var shell = leader
        if leader.name == Self.loginName {
            // Without a child it asks for a name or a password.
            guard let child = others.first(where: { $0.ppid == leader.pid }) else { return .running(program: nil) }
            shell = child
            others.removeAll { $0.pid == child.pid }
        }
        let activity = activity(of: shell, shells: shells)
        guard activity == .idle, let program = others.max(by: { $0.pid < $1.pid }) else { return activity }
        return .running(program: program.name.isEmpty ? nil : program.name)
    }
}
