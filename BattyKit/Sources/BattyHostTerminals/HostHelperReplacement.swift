// HostHelperReplacement.swift

import AppKit
import BattyXPCCore
import Darwin
import Foundation
import HostProtocol
import os
import PTYShim
import Security
import BattySystemSupport
import BattyServe
import BattyPaneModel
import BattyCLICore

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "HostHelperReplacement")

/// What a process is, for the log: its executable and that file's signature.
nonisolated enum HostPeerIdentity {
    static func path(pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    static func describe(pid: pid_t) -> String {
        guard let path = path(pid: pid) else { return "pid=\(pid) path=?" }
        var parts = ["pid=\(pid)", "path=\(path)"]
        var code: SecStaticCode?
        var info: CFDictionary?
        if SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess, let code,
           SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
           let info = info as? [String: Any] {
            parts.append("team=\(info[kSecCodeInfoTeamIdentifier as String] as? String ?? "none")")
            let cdhash = (info[kSecCodeInfoUnique as String] as? Data)?.map { String(format: "%02x", $0) }.joined()
            parts.append("cdhash=\(cdhash ?? "none")")
        } else {
            parts.append("unsigned")
        }
        return parts.joined(separator: " ")
    }
}

/// Whether a running process passes this app's code-signing requirement,
/// where its executable is, and when it started.
nonisolated package protocol HostPeerChecking: Sendable {
    func path(pid: pid_t) -> String?
    /// Microseconds since the epoch, or nil when the process is gone.
    func startTime(pid: pid_t) -> UInt64?
    func passesRequirement(pid: pid_t) -> Bool
    /// Running processes whose executable is `path`.
    func pids(runningAt path: String) -> [pid_t]
    /// How many child processes it has, which for a helper are the programs
    /// in its terminals, or nil when that can't be told.
    func childCount(pid: pid_t) -> Int?
    /// Whether this app's team signed the running image, as the kernel knows
    /// it even when the file has been replaced or deleted. Good only for not
    /// ending a process: Batty never talks to one for it.
    func isOurs(pid: pid_t) -> Bool
}

nonisolated extension HostPeerChecking {
    /// Not knowing counts as yes.
    func holdsPrograms(pid: pid_t) -> Bool {
        childCount(pid: pid).map { $0 > 0 } ?? true
    }

    /// Batty's own helper with programs in it: nobody but the user may end
    /// it, also when it fails the check because an update replaced its file.
    /// One that passes is Batty's own too, which matters in a build without a
    /// team. `ServerJobResolver.protectedPids` is the same rule for stopping a
    /// server.
    package func isProtected(pid: pid_t) -> Bool {
        (isOurs(pid: pid) || passesRequirement(pid: pid)) && holdsPrograms(pid: pid)
    }

    package func record(pid: pid_t) -> HostPeerRecord? {
        guard let path = path(pid: pid), let startTime = startTime(pid: pid) else { return nil }
        return HostPeerRecord(pid: pid, path: path, startTime: startTime)
    }
}

nonisolated struct LiveHostPeerCheck: HostPeerChecking {
    let requirement: String?
    var team: String?
    var listChildren: @Sendable (pid_t, UnsafeMutableRawPointer?, Int32) -> Int32 = { proc_listchildpids($0, $1, $2) }

    /// libproc reports an error as 0 children, with `errno` set.
    func childCount(pid: pid_t) -> Int? {
        var pids = [pid_t](repeating: 0, count: 4096)
        let (count, error) = pids.withUnsafeMutableBytes { buffer in
            errno = 0
            let count = listChildren(pid, buffer.baseAddress, Int32(buffer.count))
            return (count, errno)
        }
        guard count > 0 || (count == 0 && error == 0) else { return nil }
        return pids.prefix(min(Int(count), pids.count)).filter { $0 > 0 }.count
    }

    func isOurs(pid: pid_t) -> Bool {
        guard let team, !team.isEmpty else { return false }
        var buffer = [CChar](repeating: 0, count: 256)
        guard batty_code_team(pid, &buffer, buffer.count) == 0 else { return false }
        return buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) } == Array(team.utf8)
    }

    func path(pid: pid_t) -> String? {
        HostPeerIdentity.path(pid: pid)
    }

    func startTime(pid: pid_t) -> UInt64? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec
    }

    /// An unsigned or ad-hoc app has no requirement, so every peer passes and
    /// none is ever signalled.
    func passesRequirement(pid: pid_t) -> Bool {
        guard let requirement else { return true }
        var code: SecCode?
        let attributes = [kSecGuestAttributePid: NSNumber(value: pid)] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code else { return false }
        var req: SecRequirement?
        guard SecRequirementCreateWithString(requirement as CFString, [], &req) == errSecSuccess, let req else { return false }
        return SecCodeCheckValidity(code, [], req) == errSecSuccess
    }

    func pids(runningAt path: String) -> [pid_t] {
        let target = HostHelperReplacement.normalized(path)
        let capacity = proc_listallpids(nil, 0) + 64
        guard capacity > 64 else { return [] }
        var all = [pid_t](repeating: 0, count: Int(capacity))
        let count = proc_listallpids(&all, capacity * Int32(MemoryLayout<pid_t>.size))
        guard count > 0 else { return [] }
        let name = (path as NSString).lastPathComponent
        return all.prefix(Int(count)).filter { pid in
            guard pid > 0, let candidate = HostPeerIdentity.path(pid: pid), (candidate as NSString).lastPathComponent == name else { return false }
            return HostHelperReplacement.normalized(candidate) == target
        }
    }
}

/// The pid of a running launchd job in this user's GUI domain.
nonisolated package enum LaunchdJob {
    package enum State: Sendable, Equatable {
        case running(pid_t)
        case notRunning
        /// launchd couldn't be asked. Never read this as "not running".
        case unknown

        var pid: pid_t? {
            if case .running(let pid) = self { pid } else { nil }
        }
    }

    /// `launchctl print` for a job that launchd doesn't have.
    static let noSuchJob: Int32 = 113

    static func state(fromPrint output: String, exitStatus: Int32) -> State {
        if exitStatus == noSuchJob { return .notRunning }
        guard exitStatus == 0, output.contains("\n\tstate = ") else { return .unknown }
        return pid(fromPrint: output).map(State.running) ?? .notRunning
    }

    /// The job's own `pid = N` line sits one tab in; nested blocks
    /// (endpoints, spawn info) are indented deeper. No such line means the
    /// job isn't running.
    static func pid(fromPrint output: String) -> pid_t? {
        for line in output.split(separator: "\n", omittingEmptySubsequences: false) {
            guard line.hasPrefix("\tpid = "), !line.hasPrefix("\t\t") else { continue }
            return pid_t(line.dropFirst("\tpid = ".count).trimmingCharacters(in: .whitespaces))
        }
        return nil
    }

    /// Read-only: `launchctl print`, terminated after `timeout`.
    static func state(label: String, timeout: TimeInterval = 2) -> State {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = ["print", "gui/\(getuid())/\(label)"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            logger.error("launchctl print failed to start: \(error.localizedDescription, privacy: .public)")
            return .unknown
        }
        // Read off this thread so a hung launchctl can't block past the timeout.
        let read = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var data = Data()
        let handle = pipe.fileHandleForReading
        DispatchQueue.global(qos: .userInitiated).async {
            data = handle.readDataToEndOfFile()
            process.waitUntilExit()
            read.signal()
        }
        guard read.wait(timeout: .now() + timeout) == .success else {
            _ = ProcessSignal.send(SIGTERM, to: process)
            logger.error("launchctl print timed out")
            return .unknown
        }
        return state(fromPrint: String(decoding: data, as: UTF8.self), exitStatus: process.terminationStatus)
    }
}

/// Ends a process: SIGTERM, then SIGKILL after a grace. `stillTarget` is
/// asked right before each signal; when it says no, nothing is sent.
nonisolated package protocol HostProcessTerminating: Sendable {
    func terminate(pid: pid_t, stillTarget: @escaping @Sendable () -> Bool, completion: @escaping @Sendable () -> Void)
}

nonisolated final class HostProcessTerminator: HostProcessTerminating, @unchecked Sendable {
    private let clock: any SchedulingClock
    private let grace: Duration
    private let signal: @Sendable (pid_t, Int32) -> Int32
    private let queue = DispatchQueue(label: "co.sstools.Batty.HostProcessTerminator")

    init(clock: any SchedulingClock = SystemClock(), grace: Duration = .seconds(3), signal: @escaping @Sendable (pid_t, Int32) -> Int32 = HostProcessTerminator.send) {
        self.clock = clock
        self.grace = grace
        self.signal = signal
    }

    /// Signal 0 only asks whether the process exists. Returns 0 or an errno.
    @Sendable static func send(_ pid: pid_t, _ signal: Int32) -> Int32 {
        guard signal != 0 else { return kill(pid, 0) == 0 ? 0 : errno }
        return ProcessSignal.send(signal, toPid: pid)
    }

    func terminate(pid: pid_t, stillTarget: @escaping @Sendable () -> Bool, completion: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            guard signal(pid, 0) == 0 else {
                logger.info("pid=\(pid, privacy: .public) already gone")
                completion()
                return
            }
            guard stillTarget() else {
                logger.notice("not signalling pid=\(pid, privacy: .public): it is no longer the rejected helper")
                completion()
                return
            }
            let once = HostOnce()
            nonisolated(unsafe) var graceTask: Task<Void, Never>?
            let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
            let finish: @Sendable (String) -> Void = { outcome in
                guard once.claim() else { return }
                source.cancel()
                graceTask?.cancel()
                logger.notice("pid=\(pid, privacy: .public) \(outcome, privacy: .public)")
                completion()
            }
            source.setEventHandler { finish("exited after SIGTERM") }
            source.resume()
            let sent = signal(pid, SIGTERM)
            guard sent == 0 else {
                finish("couldn't be signalled (errno \(sent))")
                return
            }
            let clock = clock
            let grace = grace
            let queue = queue
            let signal = signal
            graceTask = Task {
                await clock.sleep(for: grace)
                guard !Task.isCancelled else { return }
                queue.async {
                    guard !once.isClaimed else { return }
                    guard signal(pid, 0) == 0 else {
                        finish("exited after SIGTERM")
                        return
                    }
                    guard stillTarget() else {
                        finish("not killed: it is no longer the rejected helper")
                        return
                    }
                    _ = signal(pid, SIGKILL)
                    finish("killed after \(grace) without exiting")
                }
            }
        }
    }
}

/// Replaces a helper the app can't use, before Tabs fall back to an
/// in-process PTY (#0965): boots out this app's registration, ends a
/// rejected BattyHost that is still running, and registers again, so the
/// next lookup starts this app's own BattyHost.
///
/// Nothing destructive happens unless a fresh check, right before it, finds
/// the same rejected process (pid, path, start time) still failing the
/// requirement. A helper that passes, or a process that changed, cancels the
/// replacement and the client connects again normally.
///
/// One rule comes first (#1122): Batty's own helper is never ended while it
/// holds programs, whether it was the one that failed the check or only
/// launchd's running job. Only ``endForUser(completion:)`` does that.
nonisolated package final class HostHelperReplacement: HostConnectRecovering, @unchecked Sendable {
    private let makeAgent: @MainActor () -> any HostAgentControlling
    private let terminator: any HostProcessTerminating
    private let peers: any HostPeerChecking
    private let ownHelperPath: String
    /// nil when this app's BattyHost can be started; otherwise why not.
    private let launchProblem: @Sendable () -> String?
    /// This variant's helper job, from launchd. Can block for its timeout.
    private let job: @Sendable () -> LaunchdJob.State
    /// Another copy of this Batty may keep the helper from switching to the
    /// new version for as long as it is open.
    private let anotherCopyRuns: @Sendable () -> Bool
    private let endedRecord: HostEndedRecord?

    package init(makeAgent: @escaping @MainActor () -> any HostAgentControlling, terminator: any HostProcessTerminating, peers: any HostPeerChecking, ownHelperPath: String, launchProblem: @escaping @Sendable () -> String?, job: @escaping @Sendable () -> LaunchdJob.State = { .unknown }, anotherCopyRuns: @escaping @Sendable () -> Bool = { false }, endedRecord: HostEndedRecord? = nil) {
        self.job = job
        self.anotherCopyRuns = anotherCopyRuns
        self.endedRecord = endedRecord
        self.makeAgent = makeAgent
        self.terminator = terminator
        self.peers = peers
        self.ownHelperPath = ownHelperPath
        self.launchProblem = launchProblem
    }

    package static func live(bundleURL: URL = Bundle.main.bundleURL) -> HostHelperReplacement {
        let team = OwnCodeSigningIdentity.currentTeamIdentifier()
        let requirement = PeerCodeSigningRequirement.requirement(forTeamIdentifier: team)
        let path = bundleURL.appendingPathComponent(ServiceNames.hostBundleProgram).path
        let variant = ServiceNames.Variant(bundleIdentifier: Bundle.main.bundleIdentifier) ?? .prod
        let label = ServiceNames.hostLabel(for: variant)
        let bundleIdentifier = variant.appBundleIdentifier
        let isBatty = UserDataFolders.isBatty()
        return HostHelperReplacement(
            makeAgent: { HostAgentController() },
            terminator: HostProcessTerminator(),
            peers: LiveHostPeerCheck(requirement: requirement, team: team),
            ownHelperPath: path,
            launchProblem: { launchProblem(path: path, requirement: requirement) },
            // Only Batty itself may find its helper: a test runner would
            // otherwise get Prod's, the one the user's terminals run in.
            job: { isBatty ? LaunchdJob.state(label: label) : .unknown },
            anotherCopyRuns: {
                NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).contains { $0.processIdentifier != getpid() }
            },
            endedRecord: .app()
        )
    }

    static func launchProblem(path: String, requirement: String?) -> String? {
        guard FileManager.default.isExecutableFile(atPath: path) else { return "\(path) is missing or not executable" }
        guard let requirement else { return nil }
        var code: SecStaticCode?
        var status = SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code)
        guard status == errSecSuccess, let code else { return "\(path) has no readable signature (OSStatus \(status))" }
        var req: SecRequirement?
        status = SecRequirementCreateWithString(requirement as CFString, [], &req)
        guard status == errSecSuccess, let req else { return "bad requirement (OSStatus \(status))" }
        status = SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate), req)
        return status == errSecSuccess ? nil : "\(path) fails the code-signing requirement (OSStatus \(status))"
    }

    /// A rejection from this app's own BattyHost path is usually a helper
    /// whose executable an update replaced: it usually re-execs itself
    /// within the retry budget (#0716), though the exec is deferred while a
    /// connected app stays, so only the budget running out makes it final.
    /// A rejection from any other BattyHost is final now, unless it is
    /// protected.
    package func replacesAtOnce(_ failure: HostConnectFailure) -> Bool {
        guard failure.kind == .rejected, !failure.rejectedPeers.isEmpty else { return false }
        let own = Self.normalized(ownHelperPath)
        for pid in failure.rejectedPeers {
            guard let path = peers.path(pid: pid), Self.normalized(path) != own, !peers.isProtected(pid: pid) else { return false }
        }
        return true
    }

    /// Batty's own helper with programs in it usually switches to the new
    /// version soon, just not always within the budget: a slow Mac, a failed
    /// attempt, or an app that was slow to quit.
    package func patience(for failure: HostConnectFailure) -> TimeInterval {
        guard failure.kind == .rejected, failure.rejectedPeers.contains(where: peers.isProtected), !anotherCopyRuns() else { return 0 }
        guard launchProblem() == nil else { return 0 }
        return 40
    }

    package func identify(_ pid: pid_t) -> HostPeerRecord? {
        peers.record(pid: pid)
    }

    /// A pid-0 rejection (4102) is pinned on the job's running BattyHost
    /// only if that process fails the requirement; one that passes isn't
    /// what rejected us. The #0965 rules then apply as for any known pid.
    package func locateRejectingHelper() -> pid_t? {
        guard let pid = job().pid else {
            logger.notice("couldn't locate the rejecting helper (launchd has no running job)")
            return nil
        }
        guard let path = peers.path(pid: pid), (path as NSString).lastPathComponent == "BattyHost" else {
            logger.notice("couldn't locate the rejecting helper (pid=\(pid, privacy: .public) isn't BattyHost)")
            return nil
        }
        guard !peers.passesRequirement(pid: pid) else {
            logger.notice("couldn't locate the rejecting helper (pid=\(pid, privacy: .public) passes the code-signing requirement)")
            return nil
        }
        logger.notice("rejecting helper located through launchd: pid=\(pid, privacy: .public) path=\(path, privacy: .public)")
        return pid
    }

    package static func normalized(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    package func recover(_ failure: HostConnectFailure, cancellation: HostRecoveryCancellation, completion: @escaping @Sendable (Bool) -> Void) {
        let job = failure.kind == .versionMismatch ? .unknown : self.job()
        Task { @MainActor in
            self.run(failure, job: job, cancellation: cancellation, completion: completion)
        }
    }

    /// A helper that doesn't answer may still hold every program, so while
    /// its process runs, or that can't be told, nothing is touched. Without a
    /// process there is nothing to end, and launchd may be holding Batty's
    /// messages for a helper it can't start; registering again is the way out.
    @MainActor
    private func recoverUnresponsive(_ agent: any HostAgentControlling, job: LaunchdJob.State, cancellation: HostRecoveryCancellation, completion: @escaping @Sendable (Bool) -> Void) {
        guard job == .notRunning, peers.pids(runningAt: ownHelperPath).isEmpty else {
            logger.notice("not replacing: the helper doesn't answer, but it may still hold terminals (job \(String(describing: job), privacy: .public))")
            completion(false)
            return
        }
        guard !cancellation.isCancelled else {
            completion(true)
            return
        }
        logger.notice("the helper doesn't answer and isn't running; registering it again")
        agent.unregister()
        agent.register()
        completion(true)
    }

    /// Whether `recorded` is still that process and still fails the check.
    private func stillRejected(_ recorded: HostPeerRecord) -> Bool {
        peers.record(pid: recorded.pid) == recorded && !peers.passesRequirement(pid: recorded.pid)
    }

    @MainActor
    private func run(_ failure: HostConnectFailure, job: LaunchdJob.State, cancellation: HostRecoveryCancellation, completion: @escaping @Sendable (Bool) -> Void) {
        guard failure.kind != .versionMismatch else {
            logger.notice("not replacing: a helper that speaks another protocol passed the code-signing check")
            completion(false)
            return
        }
        let agent = makeAgent()
        agent.refresh()
        guard agent.isEmbedded else {
            logger.notice("can't replace: this app has no BattyHost agent")
            completion(false)
            return
        }
        if agent.state == .requiresApproval {
            logger.notice("can't replace: the helper needs approval in Login Items")
            completion(false)
            return
        }
        if let problem = launchProblem() {
            logger.error("can't replace: this app's BattyHost isn't launchable (\(problem, privacy: .public))")
            completion(false)
            return
        }
        if failure.kind == .unresponsive {
            recoverUnresponsive(agent, job: job, cancellation: cancellation, completion: completion)
            return
        }
        var targets: [HostPeerRecord] = []
        for pid in failure.rejectedPeers.sorted() {
            guard let recorded = failure.rejectedIdentities[pid] else {
                logger.notice("not signalling pid=\(pid, privacy: .public): its identity wasn't recorded at rejection")
                continue
            }
            guard (recorded.path as NSString).lastPathComponent == "BattyHost" else {
                logger.notice("not signalling pid=\(pid, privacy: .public): \(recorded.path, privacy: .public) isn't BattyHost")
                continue
            }
            guard peers.record(pid: pid) == recorded else {
                logger.notice("replacement cancelled: pid=\(pid, privacy: .public) is no longer the rejected helper; connecting again")
                completion(true)
                return
            }
            guard !peers.passesRequirement(pid: pid) else {
                logger.notice("replacement cancelled: pid=\(pid, privacy: .public) now passes this app's code-signing requirement; connecting again")
                completion(true)
                return
            }
            targets.append(recorded)
        }
        if let passing = peers.pids(runningAt: ownHelperPath).first(where: { peers.passesRequirement(pid: $0) }) {
            logger.notice("replacement cancelled: this app's BattyHost pid=\(passing, privacy: .public) is running and passes the code-signing requirement; connecting again")
            completion(true)
            return
        }
        guard job != .unknown else {
            logger.notice("not replacing: launchd didn't say whether a helper runs, and it may hold terminals")
            completion(false)
            return
        }
        // Everything that would end: the rejected ones, and the job that
        // unregistering boots out.
        let ending = Set(targets.map(\.pid) + [job.pid].compactMap(\.self) + peers.pids(runningAt: ownHelperPath))
        if let pid = ending.sorted().first(where: peers.isProtected) {
            logger.notice("not replacing: helper pid=\(pid, privacy: .public) is Batty's own and holds programs; Tabs fall back until it switches to this version")
            completion(false)
            return
        }
        guard !cancellation.isCancelled, targets.allSatisfy(stillRejected) else {
            logger.notice("replacement cancelled before boot-out; connecting again")
            completion(true)
            return
        }
        for target in targets {
            logger.notice("replacing helper pid=\(target.pid, privacy: .public) path=\(target.path, privacy: .public): its terminals end; restore starts the layout's Tabs fresh in the new helper")
        }
        // What is left with programs in it isn't Batty's own.
        let ended = ending.reduce(0) { $0 + (peers.childCount(pid: $1) ?? 0) }
        endedRecord?.append(HostEndedRecord.Entry(date: Date(), reason: .untrusted, terminals: ended))
        agent.unregister()
        nonisolated(unsafe) let agentRef = agent
        terminate(targets[...], cancellation: cancellation) {
            Task { @MainActor in
                agentRef.register()
                logger.notice("host agent registered again: state=\(String(describing: agentRef.state), privacy: .public)")
                completion(true)
            }
        }
    }

    /// **Kill Helper…** while Batty has no connection to send the request
    /// over. Ends the variant's running BattyHost, with every program in it,
    /// and nothing else: the process is checked right before each signal.
    package func endForUser(completion: @escaping @MainActor @Sendable () -> Void) {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let register: @Sendable () -> Void = { [self] in
                Task { @MainActor in
                    let agent = makeAgent()
                    agent.register()
                    completion()
                }
            }
            guard let pid = job().pid,
                  let recorded = peers.record(pid: pid), (recorded.path as NSString).lastPathComponent == "BattyHost"
            else {
                logger.notice("kill helper: no running BattyHost found")
                register()
                return
            }
            logger.notice("kill helper: ending pid=\(pid, privacy: .public) for the user")
            terminator.terminate(pid: pid, stillTarget: { [self] in peers.record(pid: pid) == recorded }, completion: register)
        }
    }

    var runningJob: LaunchdJob.State { job() }

    /// Whether unregistering would end programs. Can block, so not on the
    /// main thread.
    package func jobHoldsPrograms() -> Bool {
        switch job() {
        case .notRunning: false
        case .running(let pid): peers.holdsPrograms(pid: pid)
        case .unknown: true
        }
    }

    /// One at a time; the terminator asks `stillRejected` right before each
    /// signal, so a helper that passes, or a pid reused by another process,
    /// is never signalled.
    private func terminate(_ targets: ArraySlice<HostPeerRecord>, cancellation: HostRecoveryCancellation, then done: @escaping @Sendable () -> Void) {
        guard let target = targets.first else {
            done()
            return
        }
        let rest = targets.dropFirst()
        terminator.terminate(pid: target.pid, stillTarget: { [self] in
            !cancellation.isCancelled && stillRejected(target) && !peers.isProtected(pid: target.pid)
        }) { [self] in
            terminate(rest, cancellation: cancellation, then: done)
        }
    }
}
