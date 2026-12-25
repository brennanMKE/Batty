// RemoteGitStatusSource.swift

import BelfryProtocol
import Foundation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "RemoteGitStatusSource")

/// Reads a repository on a paired server through Belfry's `git/1 status`
/// subscription. The server watches and scans and pushes state, so there is
/// no watcher or timer here. A server that offers `git.rescan` takes a
/// `rescan` request for *Refresh now* and *Try Again*; its result arrives as a
/// normal status update. It never falls back to this Mac: with the remote
/// views gate closed it reports `.gateOff` and holds nothing.
///
/// The path is the server's, sent as typed: no `~` expansion, standardizing or
/// symlink resolution on this Mac. A folder macOS guards on the server is
/// judged from its text alone and waits for `confirmProtectedFolder()` before
/// anything is sent, because any lookup there raises the prompt on the
/// server's screen. That check is only an early exit: Belfry judges the path
/// too, including through symlinks, and its `needsPermissionOnServer` refusal shows the same warning.
/// After *Continue* the git open and the stat carry `touch: true`, so Belfry
/// reads the path and the prompt appears on purpose.
@MainActor
public final class RemoteGitStatusSource: GitStatusSource {
    public let server: RemoteServerRef
    /// Set by the content before `start`. Main-actor calls, from `start`,
    /// `setPaused`, `retarget` and gateway events.
    public var onStatus: (@MainActor (RemoteViewStatus) -> Void)?

    private let data: any RemoteDataSubscribing
    private let now: () -> Date
    private let capabilities: @MainActor (String) -> [String]?

    private var path = ""
    private var onState: (@MainActor (GitStatusPaneState) -> Void)?
    private var isPaused = true
    private var isStopped = false
    /// The git subscription ended for good; nothing resubscribes until a
    /// retarget. A retryable end leaves this false, so showing the Pane again
    /// or a refresh subscribes again.
    private var isEnded = false
    /// Protected folders the person said to read, for this source's lifetime.
    private var confirmedPaths: Set<String> = []
    private var git: (any RemoteDataSubscription)?
    private var files: (any RemoteDataSubscription)?
    private var filesOpened = false
    private var pendingStatPath: String?
    /// The last git state was `notARepository` and no stat has answered for it.
    private var needsStat = false
    private var statTask: Task<Void, Never>?
    /// The last delivered snapshot's `seq` since the latest `opened`.
    private var lastSeq: UInt64?
    private var lastUpdated: Date?
    /// Counts delivered git updates, so a stat answer older than the latest one is dropped.
    private var gitUpdateCount = 0
    /// Bumped on every pause, retarget and stop, so a late stat answer is dropped.
    private var generation = 0

    /// `capabilities` gives a server's own capability list by pin, nil while unknown.
    public init(server: RemoteServerRef, data: any RemoteDataSubscribing = GatewayRemoteData.shared,
                now: @escaping () -> Date = Date.init,
                capabilities: @escaping @MainActor (String) -> [String]? = { RemoteServerDirectory.shared.capabilities[$0] }) {
        self.server = server
        self.data = data
        self.now = now
        self.capabilities = capabilities
    }

    /// The server takes a `rescan` request. Unknown capabilities count as not offered.
    public var offersRescan: Bool {
        capabilities(server.pin)?.contains(ServerCapability.gitRescan) == true
    }

    /// The open every Pane builds for `path`, byte for byte, so the gateway
    /// shares one Belfry subscription between them. An untouched open carries
    /// no `touch` key.
    public static func statusOpen(path: String, touch: Bool = false) -> DataOpen {
        DataOpen(service: "git", version: GitService.version, topic: GitService.statusTopic,
                 params: try? JSONValue(encoding: GitStatusParams(path: path, touch: touch ? true : nil)))
    }

    public static let filesOpen = DataOpen(service: "files", version: FilesService.version, topic: FilesService.topic, params: nil)

    // MARK: GitStatusSource

    public func start(
        path: String,
        paused: Bool,
        onState: @escaping @MainActor (GitStatusPaneState) -> Void,
        onRefreshing: @escaping @MainActor (Bool) -> Void
    ) {
        guard !isStopped else { return }
        self.path = path
        self.onState = onState
        isPaused = paused
        if !paused {
            begin()
        }
    }

    public func setPaused(_ paused: Bool) {
        guard !isStopped, paused != isPaused else { return }
        isPaused = paused
        if paused {
            generation += 1
            cancelStat()
            // Held open, it would keep the connection wanted while hidden.
            closeFiles()
            git?.setPaused(true)
        } else if let git {
            git.setPaused(false)
            if needsStat {
                statForMissingFolder()
            }
        } else {
            begin()
        }
    }

    /// Asks the server to rescan, and returns once it answers. The result, if
    /// any, arrives as a normal status update; an error changes nothing here.
    /// Without a subscription it subscribes instead, unless the last one ended
    /// for good.
    public func refresh() async {
        guard !isStopped, !isPaused else { return }
        guard let git else {
            begin()
            return
        }
        guard offersRescan else { return }
        do throws(RemoteTerminalError) {
            _ = try await git.request(DataRequest(name: GitService.Request.rescan, params: nil))
        } catch {
            logger.notice("rescan on \(self.server.logLabel, privacy: .public) failed: \(error.kind.rawValue, privacy: .public)")
        }
    }

    public func retarget(path: String) {
        guard !isStopped else { return }
        generation += 1
        cancelStat()
        git?.cancel()
        git = nil
        isEnded = false
        needsStat = false
        lastSeq = nil
        lastUpdated = nil
        self.path = path
        if !isPaused {
            begin()
        }
    }

    public func stop() {
        guard !isStopped else { return }
        isStopped = true
        generation += 1
        cancelStat()
        git?.cancel()
        git = nil
        closeFiles()
        onState = nil
        onStatus = nil
    }

    public func diff(atPath path: String, entry: GitStatusFileEntry, staged: Bool) async -> GitDiffPeek {
        if entry.path.contains("\u{FFFD}") || entry.origPath?.contains("\u{FFFD}") == true {
            return .unavailable(GitStatusRemoteText.diffUnreadableName)
        }
        guard GitDiffParams.isRelativePath(entry.path), entry.origPath.map(GitDiffParams.isRelativePath) ?? true else {
            return .unavailable(nil)
        }
        guard let git else { return .unavailable(nil) }
        let params = try? JSONValue(encoding: GitDiffParams(file: entry.path, staged: staged, origPath: entry.origPath))
        let answer: JSONValue
        do {
            answer = try await git.request(DataRequest(name: GitService.Request.diff, params: params))
        } catch {
            switch error.kind {
            case .timedOut: return .unavailable(GitStatusRemoteText.diffTimedOut(server: server.name))
            case .gone: return .unavailable(GitStatusRemoteText.diffGone(server: server.name))
            case .cancelled: return .unavailable(nil)
            default:
                logger.notice("diff on \(self.server.logLabel, privacy: .public) failed: \(error.kind.rawValue, privacy: .public)")
                return .unavailable(error.message)
            }
        }
        guard let diff = try? answer.decode(GitDiff.self) else {
            logger.error("diff answer from \(self.server.logLabel, privacy: .public) didn't decode")
            return .unavailable(nil)
        }
        if diff.binary { return .binary }
        return .text(diff.text ?? "", truncated: diff.truncated)
    }

    // MARK: Protected folders

    /// The person chose to read a protected folder. Remembered for this
    /// source's lifetime, so a pause, resume or retarget back doesn't ask again.
    public func confirmProtectedFolder() {
        guard !isStopped else { return }
        confirmedPaths.insert(path)
        // The touched open differs from the untouched one, so it is a new
        // subscription; a server refusal leaves the old one open.
        generation += 1
        cancelStat()
        git?.cancel()
        git = nil
        lastSeq = nil
        needsStat = false
        onState?(.loading)
        if !isPaused {
            subscribeGit()
        }
    }

    // MARK: Git subscription

    private func begin() {
        guard !isStopped, !isEnded else { return }
        guard !path.isEmpty else {
            onState?(.awaitingFolder)
            return
        }
        if ProtectedServerPath.mayPrompt(path), !confirmedPaths.contains(path) {
            logger.info("protected folder on \(self.server.logLabel, privacy: .public): \(self.path, privacy: .private)")
            onState?(.protectedFolder(path: path))
            return
        }
        subscribeGit()
    }

    private func subscribeGit() {
        guard git == nil, !isEnded else { return }
        let subscription = data.subscribe(server: server, open: Self.statusOpen(path: path, touch: isConfirmed), paused: false) { [weak self] event in
            self?.handleGit(event)
        }
        guard let subscription else {
            logger.info("gate off for \(self.server.logLabel, privacy: .public)")
            onStatus?(.gateOff)
            return
        }
        git = subscription
        onStatus?(.connecting)
    }

    private var isConfirmed: Bool { confirmedPaths.contains(path) }

    func handleGit(_ event: RemoteDataEvent) {
        guard !isStopped else { return }
        switch event {
        case .opened:
            lastSeq = nil
            onStatus?(.live)
        case .snapshot(let seq, let json):
            if let lastSeq, seq <= lastSeq { return }
            let update: GitStatusUpdate
            do {
                update = try BelfryJSON.decoder().decode(GitStatusUpdate.self, from: json)
            } catch {
                logger.error("git/1 status from \(self.server.logLabel, privacy: .public) didn't decode (\(json.count, privacy: .public) bytes)")
                return
            }
            lastSeq = seq
            lastUpdated = now()
            onStatus?(.live)
            deliver(update)
        case .events:
            break
        case .interrupted(let error, _, _):
            onStatus?(.interrupted(error, lastUpdated: lastUpdated))
        case .notPermitted(let error), .needsUser(let error):
            onStatus?(.stopped(error))
        case .ended(let error):
            git = nil
            isEnded = error.category != .retryable
            onStatus?(.stopped(error))
        }
    }

    private func deliver(_ update: GitStatusUpdate) {
        let state: GitStatusPaneState
        switch update.state {
        case .loading:
            state = .loading
        case .notARepository:
            state = .notARepository(path: path)
        case .scanFailed:
            if update.failure?.code == .needsPermissionOnServer, update.failure?.accessUnknown == true, !isConfirmed {
                logger.info("server judged protected on \(self.server.logLabel, privacy: .public): \(self.path, privacy: .private)")
                gitUpdateCount += 1
                needsStat = false
                onState?(.protectedFolder(path: path))
                return
            }
            state = .scanFailed(GitStatusRemoteText.scanFailure(update.failure, server: server.name))
        case .snapshot:
            guard let status = update.status else {
                logger.error("git/1 snapshot from \(self.server.logLabel, privacy: .public) without a status")
                return
            }
            state = .snapshot(GitRepositoryStatusMapping.snapshot(from: status, updatedAt: now()))
        default:
            logger.notice("git/1 state \(update.state.rawValue, privacy: .public) from \(self.server.logLabel, privacy: .public) isn't known")
            return
        }
        gitUpdateCount += 1
        needsStat = update.state == .notARepository
        onState?(state)
        if needsStat {
            statForMissingFolder()
        }
    }

    // MARK: Missing folder (files/1 stat)

    private func statForMissingFolder() {
        if files == nil {
            let subscription = data.subscribe(server: server, open: Self.filesOpen, paused: false) { [weak self] event in
                self?.handleFiles(event)
            }
            guard let subscription else { return }
            files = subscription
            filesOpened = false
        }
        pendingStatPath = path
        if filesOpened {
            sendStat()
        }
    }

    private func handleFiles(_ event: RemoteDataEvent) {
        guard !isStopped else { return }
        switch event {
        case .opened:
            filesOpened = true
            sendStat()
        case .notPermitted(let error), .needsUser(let error), .ended(let error):
            logger.notice("files/1 on \(self.server.logLabel, privacy: .public) ended: \(error.kind.rawValue, privacy: .public)")
            files?.cancel()
            files = nil
            filesOpened = false
            pendingStatPath = nil
        case .interrupted:
            // `opened` follows; a stat before it would be refused.
            filesOpened = false
        case .snapshot, .events:
            break
        }
    }

    private func closeFiles() {
        files?.cancel()
        files = nil
        filesOpened = false
    }

    private func sendStat() {
        guard let statPath = pendingStatPath, let files, !isPaused else { return }
        pendingStatPath = nil
        statTask?.cancel()
        let requestGeneration = generation
        let requestUpdate = gitUpdateCount
        let params = try? JSONValue(encoding: FileStatParams(path: statPath, touch: confirmedPaths.contains(statPath) ? true : nil))
        statTask = Task { [weak self] in
            let outcome: Result<JSONValue, RemoteTerminalError>
            do throws(RemoteTerminalError) {
                outcome = .success(try await files.request(DataRequest(name: FilesService.Request.stat, params: params)))
            } catch {
                outcome = .failure(error)
            }
            self?.handleStat(outcome, path: statPath, generation: requestGeneration, update: requestUpdate)
        }
    }

    private func handleStat(_ outcome: Result<JSONValue, RemoteTerminalError>, path statPath: String, generation requestGeneration: Int, update: Int) {
        guard !isStopped, requestGeneration == generation, update == gitUpdateCount, statPath == path else { return }
        switch outcome {
        case .success(let json):
            guard let stat = try? json.decode(FileStat.self) else {
                logger.error("stat answer from \(self.server.logLabel, privacy: .public) didn't decode")
                return
            }
            needsStat = false
            if stat.accessUnknown == true, !confirmedPaths.contains(statPath) {
                onState?(.protectedFolder(path: statPath))
            } else if stat.denied == true {
                onState?(.scanFailed(RemoteViewStatusText.needsPermission(server: server.name)))
            } else if !stat.exists || stat.kind == .symlink {
                // Belfry's stat follows links, so `.symlink` means the link couldn't be followed: a loop or a dangling target.
                onState?(.folderMissing(path: statPath))
            }
        case .failure(let error):
            switch error.kind {
            case .timedOut:
                needsStat = false
                onState?(.scanFailed(RemoteViewStatusText.needsPermission(server: server.name)))
            case .cancelled:
                break
            default:
                needsStat = false
                logger.notice("stat on \(self.server.logLabel, privacy: .public) failed: \(error.kind.rawValue, privacy: .public)")
            }
        }
    }

    private func cancelStat() {
        statTask?.cancel()
        statTask = nil
        pendingStatPath = nil
    }

    // MARK: Test support

    /// The stat request in flight, so a test awaits its answer.
    var statTaskForTesting: Task<Void, Never>? { statTask }

    // Deliberately no `deinit` cleanup: release happens synchronously in
    // `stop()` (`docs/pane-view-lifecycle.md` §5, the #0289 lesson), and a
    // `@MainActor` class's `deinit` runs nonisolated here, so it couldn't touch
    // the subscriptions anyway.
}

/// Whether reading a server path could raise a macOS privacy prompt, judged
/// from its text alone, before anything is sent. Mirrors Belfry's
/// `ProtectedLocations.mayPromptBeforeLookup`: `.` and `..` resolve
/// lexically, and any protected folder the path passes through counts, so
/// `~/Desktop/../proj` is protected. Two differences, because the server's
/// home isn't known here: `~` and `/Users/<any name>` count as a home, and a
/// `..` that leaves `~` stops the check (Belfry's refusal covers both). The
/// home spelled through the data volume, `/System/Volumes/Data/Users/<name>/…`,
/// counts as Belfry's does; `/System/Volumes/Data/Volumes/…` doesn't.
///
/// Guarded names compare as APFS resolves them: a full Unicode case fold, with
/// NFC and NFD spellings the same name. So `~/documents` counts as protected,
/// even on a case-sensitive volume. Belfry's `ProtectedLocations` enforces the
/// same rule on the server from e773bba on.
///
/// Belfry also walks symlinks before any lookup (Belfry 0075), which a text
/// check can't. A typed link into a guarded folder is caught by the server's
/// untouched answer (`needsPermissionOnServer` with `accessUnknown`) and shows
/// the same warning.
public nonisolated enum ProtectedServerPath {
    static let homeFolders = ["Desktop", "Documents", "Downloads", "Library/Mobile Documents", "Library/CloudStorage"]

    private static let foldedHomeFolders = homeFolders.map { $0.split(separator: "/").map { folded(String($0)) } }

    /// `name` case-folded the way APFS compares names. No diacritic or width
    /// folding: APFS keeps those distinct.
    static func folded(_ name: String) -> String {
        name.folding(options: [.caseInsensitive], locale: nil)
    }

    public static func mayPrompt(_ path: String) -> Bool {
        walk(path, stopWhen: isProtected)?.stopped ?? false
    }

    /// `path` with empty and `.` components dropped and `..` applied, keeping
    /// its `~` or `/` root, so two spellings of one folder compare equal. Nil
    /// when a `..` leaves `~`, since the server's home isn't known here.
    static func normalized(_ path: String) -> String? {
        guard let stack = walk(path)?.stack else { return nil }
        if stack.first == "~" {
            return stack.count == 1 ? "~" : "~/" + stack.dropFirst().joined(separator: "/")
        }
        return "/" + stack.joined(separator: "/")
    }

    /// Resolves `path` lexically, one component at a time, and stops early
    /// once `stopWhen` holds for the components so far. Nil when a `..`
    /// leaves `~`.
    private static func walk(_ path: String,
                             stopWhen: ([String]) -> Bool = { _ in false }) -> (stack: [String], stopped: Bool)? {
        let tilde = path == "~" || path.hasPrefix("~/")
        var parts = path.split(separator: "/").map(String.init)
        if tilde { parts.removeFirst() }
        var stack: [String] = tilde ? ["~"] : []
        for part in parts {
            switch part {
            case ".":
                continue
            case "..":
                if tilde, stack.count == 1 { return nil }
                if !stack.isEmpty { stack.removeLast() }
            default:
                stack.append(part)
                if stopWhen(stack) { return (stack, true) }
            }
        }
        return (stack, false)
    }

    private static func isProtected(_ components: [String]) -> Bool {
        if components.count >= 2, folded(components[0]) == "volumes" { return true }
        if startsFolded(components, with: ["system", "volumes", "data"]), inHomeFolder(Array(components.dropFirst(3))) { return true }
        return inHomeFolder(components)
    }

    private static func inHomeFolder(_ components: [String]) -> Bool {
        let underHome: ArraySlice<String>
        if components.first == "~" {
            underHome = components.dropFirst()
        } else if components.count >= 2, folded(components[0]) == "users" {
            underHome = components.dropFirst(2)
        } else {
            return false
        }
        return foldedHomeFolders.contains { startsFolded(underHome, with: $0) }
    }

    /// Whole components, so `Documentsx` doesn't match `Documents`. `names`
    /// are already folded.
    private static func startsFolded(_ components: some Collection<String>, with names: [String]) -> Bool {
        components.count >= names.count && zip(components, names).allSatisfy { folded($0) == $1 }
    }
}

/// Maps Belfry's `GitRepositoryStatus` onto Batty's `GitStatusSnapshot`
/// without touching this Mac's filesystem.
public nonisolated enum GitRepositoryStatusMapping {
    public static func snapshot(from s: GitRepositoryStatus, updatedAt: Date) -> GitStatusSnapshot {
        let operation: GitRepositoryOperationState = switch s.operation {
        case .rebase: .rebase
        case .cherryPick: .cherryPick
        case .merge: .merge(conflictCount: s.conflicted.totalCount)
        default: .none
        }
        return GitStatusSnapshot(
            repoName: s.repoName,
            repositoryToplevel: s.toplevel,
            branch: s.branch,
            detachedSHA: s.detachedSHA.map { String($0.prefix(7)) },
            ahead: s.ahead,
            behind: s.behind,
            hasUpstream: s.hasUpstream,
            stashCount: s.stashCount,
            submoduleParentName: s.submoduleParentName,
            isWorktree: s.isWorktree,
            operationState: operation,
            conflicted: entries(s.conflicted),
            staged: entries(s.staged),
            unstaged: entries(s.unstaged),
            untracked: entries(s.untracked),
            // The server marks the current worktree; `ordered` would resolve
            // the paths on this Mac.
            worktrees: GitWorktreeListParser.sortedLinkedFirst(s.worktrees.map(worktree)),
            updatedAt: updatedAt,
            omitted: GitStatusOmittedCounts(
                conflicted: omitted(s.conflicted),
                staged: omitted(s.staged),
                unstaged: omitted(s.unstaged),
                untracked: omitted(s.untracked)
            )
        )
    }

    static func entries(_ list: GitStatusList) -> [GitStatusFileEntry] {
        list.entries.map { entry in
            GitStatusFileEntry(path: entry.path, origPath: entry.origPath,
                               statusKind: GitFileStatusKind(rawValue: entry.kind.rawValue) ?? .modified)
        }
    }

    static func omitted(_ list: GitStatusList) -> Int {
        max(0, list.totalCount - list.entries.count)
    }

    static func worktree(_ w: GitWorktree) -> GitWorktreeEntry {
        GitWorktreeEntry(path: w.path, headSHA: w.headSHA, branch: w.branch, isDetached: w.isDetached, isBare: w.isBare,
                         isLocked: w.isLocked, lockReason: w.lockReason, isPrunable: w.isPrunable,
                         pruneReason: w.pruneReason, isCurrent: w.isCurrent)
    }
}
