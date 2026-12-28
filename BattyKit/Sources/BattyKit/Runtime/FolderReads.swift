// FolderReads.swift

import Foundation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "FolderReads")

/// Runs reads of the user's folders off the main thread. A disk or share that
/// doesn't answer holds the reading thread for as long as it likes, so every
/// read has a thread of its own, never one of Swift's cooperative pool or of a
/// shared queue, and every caller stops waiting after a limit.
///
/// Only bookkeeping happens on the main actor.
@MainActor
final class FolderReads {
    /// What is read. Callers that ask for the same path and kind share one
    /// read, so one kind always has one result type.
    nonisolated enum Kind: Hashable, Sendable {
        case names
        case signal
        case repository
        case listing
        case excerpt(String)
        case presence
        case links
        case identity
        case mounts
        case volumeSpace
        case importantSpace
        case diskDescriptions
    }

    /// How long a name waits for its folder, and how long a read runs before
    /// it counts as overdue and gives up its place.
    nonisolated static let waitLimit: Duration = .seconds(1)
    nonisolated static let runningLimit = 4
    /// Blocked threads allowed in all, for many folders that are links to
    /// disks that don't answer.
    nonisolated static let overdueLimit = 16

    typealias ThreadStarter = @Sendable (@escaping @Sendable () -> Void) -> Void

    private struct Key: Hashable {
        let path: String
        let kind: Kind
    }

    /// Tells a read that answered nil from a waiter that gave up.
    private nonisolated struct Answer<Value: Sendable>: Sendable {
        let value: Value
    }

    private struct Waiter {
        let resume: (Any?) -> Void
        let timer: Task<Void, Never>
    }

    private final class Read {
        enum State { case queued, running, overdue }

        let id = UUID()
        let key: Key
        let area: String
        let work: @Sendable () -> any Sendable
        let keep: (Any) -> Void
        var state = State.queued
        /// By `uptime`: a read isn't late because the Mac slept or its clock was set.
        var startedAt = Duration.zero
        var overdueTimer: Task<Void, Never>?
        var waiters: [UUID: Waiter] = [:]

        init(key: Key, area: String, work: @escaping @Sendable () -> any Sendable, keep: @escaping (Any) -> Void) {
            self.key = key
            self.area = area
            self.work = work
            self.keep = keep
        }
    }

    let clock: any SchedulingClock
    /// Test seam: the path of every read that returned, in time or not, after
    /// its answer was kept. Nil in production.
    var onReturn: ((String) -> Void)?
    private let homeDirectory: String
    private let run: ThreadStarter
    /// In the order they were asked for.
    private var reads: [Read] = []

    init(
        clock: any SchedulingClock = SystemClock(),
        homeDirectory: String = NSHomeDirectory(),
        run: @escaping ThreadStarter = FolderReads.startThread
    ) {
        self.clock = clock
        self.homeDirectory = homeDirectory
        self.run = run
    }

    nonisolated static func startThread(_ work: @escaping @Sendable () -> Void) {
        let thread = Thread(block: work)
        thread.name = "co.sstools.Batty.FolderReads"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    /// The answer of `work`, or nil when it doesn't come within `limit`, when
    /// the caller is cancelled, or when `path` is on a disk already known not
    /// to answer. `keep` gets the answer whenever it comes, also when every
    /// caller has gone.
    func read<Value: Sendable>(
        _ path: String,
        _ kind: Kind,
        atMost limit: Duration = FolderReads.waitLimit,
        keep: @escaping (Value) -> Void = { _ in },
        _ work: @escaping @Sendable () -> Value
    ) async -> Value? {
        guard !Task.isCancelled else { return nil }
        noteOverdueReads()
        let area = Self.area(of: path, homeDirectory: homeDirectory)
        let overdue = reads.filter { $0.state == .overdue }
        guard overdue.count < Self.overdueLimit, !overdue.contains(where: { $0.area == area }) else { return nil }

        let key = Key(path: path, kind: kind)
        let read: Read
        if let current = reads.first(where: { $0.key == key }) {
            read = current
        } else {
            read = Read(
                key: key,
                area: area,
                work: { Answer(value: work()) },
                keep: { if let answer = $0 as? Answer<Value> { keep(answer.value) } }
            )
            reads.append(read)
        }
        let readID = read.id
        let waiterID = UUID()
        let answer: Answer<Value>? = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Answer<Value>?, Never>) in
                read.waiters[waiterID] = Waiter(
                    resume: { continuation.resume(returning: $0 as? Answer<Value>) },
                    timer: timer(limit) { $0.giveUp(waiter: waiterID, of: readID) }
                )
                startReads()
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.giveUp(waiter: waiterID, of: readID) }
        }
        return answer?.value
    }

    /// Fires after `duration` of `uptime`. A sleep of the clock can end early
    /// by that measure, right after the Mac wakes.
    private func timer(_ duration: Duration, _ fire: @escaping (FolderReads) -> Void) -> Task<Void, Never> {
        let clock = clock
        return Task { [weak self] in
            // From here, not from the call: after the main thread was busy, an
            // answer that came meanwhile is ahead of this in the queue only then.
            let deadline = clock.uptime + duration
            while !Task.isCancelled {
                let left = deadline - clock.uptime
                guard left > .zero else { break }
                await clock.sleep(for: left)
            }
            guard !Task.isCancelled, let self else { return }
            fire(self)
        }
    }

    private func giveUp(waiter waiterID: UUID, of readID: UUID) {
        guard let read = reads.first(where: { $0.id == readID }),
              let waiter = read.waiters.removeValue(forKey: waiterID) else { return }
        waiter.timer.cancel()
        waiter.resume(nil)
        if read.state == .queued, read.waiters.isEmpty {
            reads.removeAll { $0.id == readID }
        }
        noteOverdueReads()
    }

    /// Reads the clock rather than trusting only the timers, so a caller that
    /// arrives in the turn a read became overdue doesn't wait for it again.
    private func noteOverdueReads() {
        let now = clock.uptime
        var changed = false
        for read in reads where read.state == .running && now - read.startedAt >= Self.overdueAfter {
            read.state = .overdue
            read.overdueTimer?.cancel()
            read.overdueTimer = nil
            changed = true
        }
        guard changed else { return }
        let overdue = reads.filter { $0.state == .overdue }.count
        // The folder's path stays out of the log.
        logger.notice("a folder isn't answering; overdue reads: \(overdue, privacy: .public)")
        startReads()
    }

    /// `waitLimit`, a hair short: the first caller starts to wait just before
    /// its read starts, and the read counts as overdue once that caller gave up.
    private static let overdueAfter: Duration = .milliseconds(999)

    private func startReads() {
        for read in reads where read.state == .queued && canStart(read) {
            start(read)
        }
    }

    private func canStart(_ read: Read) -> Bool {
        var running = 0
        var overdue = 0
        for other in reads where other.state != .queued {
            if other.area == read.area { return false }
            if other.state == .running { running += 1 } else { overdue += 1 }
        }
        return running < Self.runningLimit && overdue < Self.overdueLimit
    }

    private func start(_ read: Read) {
        read.state = .running
        read.startedAt = clock.uptime
        read.overdueTimer = timer(Self.waitLimit) { $0.noteOverdueReads() }
        let readID = read.id
        let work = read.work
        run { [weak self] in
            let answer = work()
            Task { @MainActor [weak self] in self?.finish(readID, with: answer) }
        }
    }

    private func finish(_ readID: UUID, with answer: any Sendable) {
        guard let index = reads.firstIndex(where: { $0.id == readID }) else { return }
        let read = reads.remove(at: index)
        read.overdueTimer?.cancel()
        read.keep(answer)
        for waiter in read.waiters.values {
            waiter.timer.cancel()
            waiter.resume(answer)
        }
        startReads()
        onReturn?(read.key.path)
    }

    /// The part of the disk that answers or doesn't as one: a mounted volume
    /// or a cloud folder, otherwise the folder itself. Worked out from the
    /// path alone, so finding it never waits for a disk.
    nonisolated static func area(of path: String, homeDirectory: String) -> String {
        let parts = (path as NSString).pathComponents
        func prefix(_ count: Int) -> String {
            NSString.path(withComponents: Array(parts.prefix(count)))
        }
        if parts.count >= 3, parts[1] == "Volumes" { return prefix(3) }
        if parts.count >= 4, parts[1] == "Network" { return prefix(4) }
        let home = (homeDirectory as NSString).pathComponents
        for cloud in [["Library", "CloudStorage"], ["Library", "Mobile Documents"]] {
            let root = home + cloud
            if parts.count > root.count, Array(parts.prefix(root.count)) == root { return prefix(root.count + 1) }
        }
        return path
    }
}
