// FakeProcessSignaller.swift

@testable import BattySystemSupport
import Darwin
import Foundation
import Testing

final class FakeProcessSignaller: ProcessSignalling, @unchecked Sendable {
    var sent: [(StopTarget, Int32)] = []
    /// The target stops being alive once one of these signals is sent.
    var diesOn: Set<Int32>
    private(set) var alive = true

    init(diesOn: Set<Int32> = [SIGINT]) {
        self.diesOn = diesOn
    }

    var signals: [Int32] { sent.map(\.1) }
    /// The process table whose jobs end when signalled; without one, a
    /// single `alive` stands for every target.
    weak var table: FakeProcessTable?
    /// Called after a job of `table` ended.
    var onDeath: ((StopTarget) -> Void)?
    var survivesSIGKILL = false
    /// The errno of every send.
    var failure: Int32 = 0

    func signal(_ target: StopTarget, _ sig: Int32) -> Int32 {
        sent.append((target, sig))
        if failure != 0 { return failure }
        guard diesOn.contains(sig) || (sig == SIGKILL && !survivesSIGKILL) else { return 0 }
        alive = false
        if let table, case .processGroup(let group) = target {
            table.endJob(group)
            onDeath?(target)
        }
        return 0
    }

    func isAlive(_ target: StopTarget) -> Bool {
        if let table, case .processGroup(let group) = target { return !table.snapshot().liveMembers(ofGroup: group).isEmpty }
        return alive
    }
}

/// Advances `clock` by `step` each time the work registers a sleeper,
/// until `task` finishes.
@MainActor
func drive<T: Sendable>(_ task: Task<T, Never>, clock: TestClock, step: Duration = .milliseconds(250)) async -> T {
    while true {
        let next: DriveStep<T> = await withCheckedContinuation { continuation in
            let once = ResumeOnce(continuation)
            Task { once.resume(.done(await task.value)) }
            Task.detached { await clock.waitForSleepers(1); once.resume(.sleeper) }
        }
        if case .done(let value) = next { return value }
        await clock.advance(by: step)
    }
}

enum DriveStep<T: Sendable>: Sendable {
    case done(T)
    case sleeper
}
