// ServerEntryFixtures.swift

import Darwin
import Foundation
@testable import BattyHostTerminals
@testable import BattySystemSupport
@testable import BattyServe

/// A process table for Stop decisions. Pids sit above macOS's highest pid
/// (99998), so the stopper's own checks against Batty's real ancestors never
/// match them.
final class FakeProcessTable: ProcessTableReading, @unchecked Sendable {
    static let batty: pid_t = 100_100
    static let login: pid_t = 100_200
    static let shell: pid_t = 100_600
    static let jobLeader: pid_t = 100_700
    static let listener: pid_t = 100_900

    var selfPid: pid_t = FakeProcessTable.batty
    var records: [pid_t: ProcessRecord] = [:]
    var environments: [pid_t: [String]] = [:]
    var arguments: [pid_t: [String]] = [:]

    /// launchd, Batty's parent, Batty, `login`, the Tab's shell, and a
    /// `go run .` job (leader plus compiled listener) in its own group.
    init(tabID: UUID) {
        add(ProcessRecord(pid: 1, ppid: 0, pgid: 1, uid: 0))
        add(ProcessRecord(pid: 100_050, ppid: 1, pgid: 100_050))
        add(ProcessRecord(pid: Self.batty, ppid: 100_050, pgid: 100_050))
        add(ProcessRecord(pid: Self.login, ppid: Self.batty, pgid: Self.login, uid: 0))
        add(ProcessRecord(pid: Self.shell, ppid: Self.login, pgid: Self.shell, tpgid: Self.jobLeader))
        environments[Self.shell] = ["HOME=/tmp", ServerJobResolver.tabEnvironmentEntry(tabID)]
        startServerJob()
    }

    /// The `go run .` job, in front, as at first or after a Restart typed it
    /// again.
    func startServerJob(startSeconds: UInt64 = 10) {
        add(ProcessRecord(pid: Self.jobLeader, ppid: Self.shell, pgid: Self.jobLeader, startSeconds: startSeconds))
        add(ProcessRecord(pid: Self.listener, ppid: Self.jobLeader, pgid: Self.jobLeader, startSeconds: startSeconds + 1))
        setForeground(Self.jobLeader)
    }

    func add(_ record: ProcessRecord) {
        records[record.pid] = record
    }

    /// Puts group `pgid` in front in the Tab's terminal.
    func setForeground(_ pgid: pid_t) {
        records[Self.shell]?.tpgid = pgid
    }

    /// Removes group `pgid`; the shell is in front again if it was.
    func endJob(_ pgid: pid_t) {
        records = records.filter { $0.value.pgid != pgid }
        if records[Self.shell]?.tpgid == pgid { setForeground(Self.shell) }
    }

    /// A job of the Tab's shell, in front, with one process.
    func startJob(_ pid: pid_t, name: String = "", startSeconds: UInt64 = 20) {
        add(ProcessRecord(pid: pid, ppid: Self.shell, pgid: pid, startSeconds: startSeconds, name: name))
        setForeground(pid)
    }

    /// As when `sysctl` fails: a snapshot without processes.
    var snapshotFails = false
    private(set) var snapshotReads = 0
    private(set) var recordReads: [pid_t] = []

    func snapshot() -> ProcessSnapshot {
        snapshotReads += 1
        return ProcessSnapshot(snapshotFails ? [] : Array(records.values))
    }
    func record(of pid: pid_t) -> ProcessRecord? {
        recordReads.append(pid)
        return records[pid]
    }
    func environment(of pid: pid_t) -> [String]? { environments[pid] }
    func arguments(of pid: pid_t) -> [String]? { arguments[pid] }

    /// A PTY host whose children are Tab shells too (#0696).
    var hostPid: pid_t?
    var shellParentPids: Set<pid_t> { hostPid.map { [selfPid, $0] } ?? [selfPid] }
}
