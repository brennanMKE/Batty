// GitStatusModel.swift

import BelfryProtocol
import Foundation

/// Two-letter/one-letter status kind for a single file entry, following
/// `git status --porcelain=v2`'s own X/Y status letters
/// (`docs/design/git-status-view.md` §2, §4). Pure value type — no I/O, no
/// view types — so `GitStatusPorcelainParser` is testable without a
/// subprocess or a filesystem.
public nonisolated enum GitFileStatusKind: String, Sendable, Equatable, CaseIterable {
    case added
    case modified
    case deleted
    case renamed
    case copied
    case unmerged
    case untracked

    /// Matches the design's badge convention: `M`/`A`/`D`/`R`/`C`, `U` for
    /// unmerged, `??` for untracked.
    public var badge: String {
        switch self {
        case .added: return "A"
        case .modified: return "M"
        case .deleted: return "D"
        case .renamed: return "R"
        case .copied: return "C"
        case .unmerged: return "U"
        case .untracked: return "??"
        }
    }

    /// `docs/design/git-status-view.md` §2: "green for added/staged,
    /// orange/yellow for modified, red for deleted/unmerged, gray for
    /// untracked." Named semantically here (not `Color`, which would pull
    /// SwiftUI into a Model-layer file) — the view maps these to
    /// `ChromePalette`-appropriate colors.
    public enum SemanticTone: Sendable, Equatable {
        case positive, caution, negative, neutral
    }

    public var tone: SemanticTone {
        switch self {
        case .added: return .positive
        case .modified, .renamed, .copied: return .caution
        case .deleted, .unmerged: return .negative
        case .untracked: return .neutral
        }
    }
}

/// A single file's status line within one group (conflicted/staged/
/// unstaged/untracked). `origPath` is set only for a rename/copy entry.
public nonisolated struct GitStatusFileEntry: Sendable, Equatable, Identifiable, Hashable {
    public let path: String
    public let origPath: String?
    public let statusKind: GitFileStatusKind

    public init(path: String, origPath: String? = nil, statusKind: GitFileStatusKind) {
        self.path = path
        self.origPath = origPath
        self.statusKind = statusKind
    }

    /// Stable across a re-scan producing an equal entry (path + origin +
    /// kind) so SwiftUI's `ForEach`/selection identity doesn't thrash on
    /// every refresh tick. Unique within one group only.
    public var id: String {
        if let origPath {
            return "\(statusKind.rawValue):\(origPath)->\(path)"
        }
        return "\(statusKind.rawValue):\(path)"
    }
}

/// The row whose diff is open. A file with staged and unstaged changes has a
/// row in both groups, so the entry alone doesn't name one.
public nonisolated struct GitStatusSelection: Sendable, Equatable {
    public let entry: GitStatusFileEntry
    public let staged: Bool

    public init(entry: GitStatusFileEntry, staged: Bool) {
        self.entry = entry
        self.staged = staged
    }
}

/// What `.git` marker files say about an in-progress operation, detected by
/// `GitStatusScanning` (existence checks only — see
/// `docs/design/git-status-view.md` §4's ".git churn during a rebase").
/// Deliberately does not carry a conflict count — that count comes from the
/// same porcelain scan's `u` (unmerged) lines, composed by
/// `GitStatusPaneContent` into `GitRepositoryOperationState.merge(conflictCount:)`.
public nonisolated enum GitOperationMarker: Sendable, Equatable {
    case none
    case rebase
    case merge
    case cherryPick
}

/// The state banner's content (`docs/design/git-status-view.md` §2.2).
public nonisolated enum GitRepositoryOperationState: Sendable, Equatable {
    case none
    case rebase
    case merge(conflictCount: Int)
    case cherryPick
}

/// One fully-parsed and composed scan result — everything the header, state
/// banner, and grouped file lists need to render (`docs/design/git-status-view.md`
/// §2). `updatedAt` is excluded from `Equatable` comparisons a caller cares
/// about content-equality for (there is no dedicated `contentEquals`
/// override here; callers that need "did anything visible change" compare
/// the other fields directly, matching this type's plain field-by-field
/// `Equatable`).
public nonisolated struct GitStatusSnapshot: Sendable, Equatable {
    public var repoName: String
    /// The repository's working-tree root (`git rev-parse --show-toplevel`)
    /// — the base every path in `conflicted`/`staged`/`unstaged`/`untracked`
    /// is relative to, per `git status --porcelain=v2`'s own contract
    /// (paths are always toplevel-relative, regardless of what directory
    /// `git` was invoked in). Review round 3, R1: this is *not*
    /// necessarily the same directory `GitStatusPaneContent.directoryPath`
    /// resolved to — a pane targeting a subdirectory of a repo has a
    /// `directoryPath` below this root.
    public var repositoryToplevel: String
    public var branch: String?
    public var detachedSHA: String?
    public var ahead: Int
    public var behind: Int
    public var hasUpstream: Bool
    public var stashCount: Int
    public var submoduleParentName: String?
    public var isWorktree: Bool
    public var operationState: GitRepositoryOperationState
    public var conflicted: [GitStatusFileEntry]
    public var staged: [GitStatusFileEntry]
    public var unstaged: [GitStatusFileEntry]
    public var untracked: [GitStatusFileEntry]
    public var worktrees: [GitWorktreeEntry]
    public var updatedAt: Date
    /// Entries counted but left out, per list.
    public var omitted: GitStatusOmittedCounts

    public init(
        repoName: String,
        repositoryToplevel: String,
        branch: String? = nil,
        detachedSHA: String? = nil,
        ahead: Int = 0,
        behind: Int = 0,
        hasUpstream: Bool = false,
        stashCount: Int = 0,
        submoduleParentName: String? = nil,
        isWorktree: Bool = false,
        operationState: GitRepositoryOperationState = .none,
        conflicted: [GitStatusFileEntry] = [],
        staged: [GitStatusFileEntry] = [],
        unstaged: [GitStatusFileEntry] = [],
        untracked: [GitStatusFileEntry] = [],
        worktrees: [GitWorktreeEntry] = [],
        updatedAt: Date = Date(),
        omitted: GitStatusOmittedCounts = .none
    ) {
        self.repoName = repoName
        self.repositoryToplevel = repositoryToplevel
        self.branch = branch
        self.detachedSHA = detachedSHA
        self.ahead = ahead
        self.behind = behind
        self.hasUpstream = hasUpstream
        self.stashCount = stashCount
        self.submoduleParentName = submoduleParentName
        self.isWorktree = isWorktree
        self.operationState = operationState
        self.conflicted = conflicted
        self.staged = staged
        self.unstaged = unstaged
        self.untracked = untracked
        self.worktrees = worktrees
        self.updatedAt = updatedAt
        self.omitted = omitted
    }

    /// The row for `path` among the staged ones or among all others; a path is
    /// in no more than one of the other groups.
    func row(at path: String, staged isStaged: Bool) -> GitStatusFileEntry? {
        if isStaged { return staged.first { $0.path == path } }
        return conflicted.first { $0.path == path } ?? unstaged.first { $0.path == path } ?? untracked.first { $0.path == path }
    }
}

/// How many entries of each list a snapshot leaves out: those a server didn't
/// send, or on this Mac those past `GitService.maxListEntries`.
public nonisolated struct GitStatusOmittedCounts: Sendable, Equatable {
    public var conflicted: Int
    public var staged: Int
    public var unstaged: Int
    public var untracked: Int

    public init(conflicted: Int = 0, staged: Int = 0, unstaged: Int = 0, untracked: Int = 0) {
        self.conflicted = conflicted
        self.staged = staged
        self.unstaged = unstaged
        self.untracked = untracked
    }

    public static let none = GitStatusOmittedCounts()
}

/// The inline diff peek's content.
public nonisolated enum GitDiffPeek: Sendable, Equatable {
    /// `""` means the file has no change in that view. `truncated` means the
    /// text stopped at `GitService.maxDiffBytes`, on this Mac or the server.
    case text(String, truncated: Bool)
    case binary
    /// Nil shows the generic "No diff available."
    case unavailable(String?)
}

/// One worktree from `git worktree list --porcelain -z`. `isCurrent` is set
/// during composition (`GitWorktreeListParser.ordered`), never by the parser.
public nonisolated struct GitWorktreeEntry: Sendable, Equatable, Hashable, Identifiable {
    public var path: String
    public var headSHA: String?
    public var branch: String?
    public var isDetached: Bool
    public var isBare: Bool
    public var isLocked: Bool
    public var lockReason: String?
    public var isPrunable: Bool
    public var pruneReason: String?
    public var isCurrent: Bool
    /// A prunable worktree of this Mac whose folder isn't there, as of the
    /// last scan. The view shows this instead of asking the disk.
    public var folderIsMissing: Bool

    public var id: String { path }

    public init(
        path: String,
        headSHA: String? = nil,
        branch: String? = nil,
        isDetached: Bool = false,
        isBare: Bool = false,
        isLocked: Bool = false,
        lockReason: String? = nil,
        isPrunable: Bool = false,
        pruneReason: String? = nil,
        isCurrent: Bool = false,
        folderIsMissing: Bool = false
    ) {
        self.path = path
        self.headSHA = headSHA
        self.branch = branch
        self.isDetached = isDetached
        self.isBare = isBare
        self.isLocked = isLocked
        self.lockReason = lockReason
        self.isPrunable = isPrunable
        self.pruneReason = pruneReason
        self.isCurrent = isCurrent
        self.folderIsMissing = folderIsMissing
    }
}

/// What `GitStatusPaneContent` shows: either it hasn't scanned yet, the
/// resolved directory isn't a git repository (`docs/design/git-status-view.md`
/// §1's defined empty state), a scan that ran but whose output could not be
/// trusted (review round 1, B1 — e.g. `git status`'s stdout was not valid
/// UTF-8, which must surface as a visible failure rather than silently
/// rendering as a clean working tree), or a real snapshot.
public nonisolated enum GitStatusPaneState: Sendable, Equatable {
    case loading
    case notARepository(path: String)
    case snapshot(GitStatusSnapshot)
    case scanFailed(String)
    /// A folder that doesn't exist: a server folder as typed, or, from
    /// `MissingFolderGitStatusSource`, a remote Project's folder missing on
    /// this Mac.
    case folderMissing(path: String)
    /// A server folder macOS guards with a privacy prompt, waiting for the
    /// person to confirm before anything reads it. Only a remote source
    /// delivers it.
    case protectedFolder(path: String)
    /// A server Pane with no folder yet, waiting for its Tab to report one
    /// or for the person to choose one. Only a remote source delivers it.
    case awaitingFolder

    /// Equal apart from `updatedAt`, which no view shows.
    func shows(sameAs other: GitStatusPaneState) -> Bool {
        guard case .snapshot(var mine) = self, case .snapshot(let theirs) = other else { return self == other }
        mine.updatedAt = theirs.updatedAt
        return mine == theirs
    }
}

/// Pure parser for `git --no-optional-locks status --porcelain=v2 --branch
/// --show-stash -z` output (`docs/design/git-status-view.md` §4). No I/O, no
/// subprocess — the subprocess call lives in `GitStatusScanning`; this type
/// only turns its stdout into structured data, so it's testable against
/// fixed string fixtures without spawning `git` (`GitStatusPorcelainParserTests`).
///
/// **`-z` is load-bearing, not cosmetic (review round 1, B1).** Without
/// `-z`, porcelain v2 C-quotes any "unusual" path — always for control
/// characters, and under the (default) `core.quotePath=true` for every byte
/// ≥ 0x80, i.e. any non-ASCII filename. An earlier version of this parser
/// ran the command without `-z` and took every path field literally, so a
/// file named `café.txt` rendered as the literal escaped text
/// `"caf\303\251.txt"` — quotes, backslashes, and all — which then broke
/// every downstream consumer of that string (`git diff -- <path>` matches
/// nothing against the mangled name; Reveal in Finder/Copy Path/Open in
/// Default Editor all resolve to a path that doesn't exist). `-z` disables
/// that quoting entirely per git's own documentation and switches every
/// record's terminator from `\n` to `\0` (including the rename/copy
/// record's `path`/`origPath` pair, which becomes **two separate
/// NUL-terminated tokens** instead of one token with an embedded tab) —
/// this is git's own documented recommendation for machine consumption,
/// and it removes the whole class of mis-decoding rather than papering
/// over one instance of it.
///
/// Field layout verified directly against real `git status --porcelain=v2
/// -z` output (git 2.50.1, via `od -c`) while writing this parser, for
/// plain-ASCII paths, a real (not literal-backslash) non-ASCII path, a path
/// containing a space, and a path containing a literal `"` — every one of
/// which appears as raw, unescaped bytes under `-z`, confirming there is no
/// per-field unescaping left to do once `-z` is in play.
public nonisolated enum GitStatusPorcelainParser {
    public nonisolated struct Result: Sendable, Equatable {
        public var branch: String?
        public var isDetached: Bool
        public var oid: String?
        public var ahead: Int
        public var behind: Int
        public var hasUpstream: Bool
        /// As git prints it: `origin/main`, or `main` for a local branch.
        public var upstream: String?
        public var stashCount: Int
        public var conflicted: [GitStatusFileEntry]
        public var staged: [GitStatusFileEntry]
        public var unstaged: [GitStatusFileEntry]
        public var untracked: [GitStatusFileEntry]
        /// Counted, but past `GitService.maxListEntries` of their group.
        public var omitted: GitStatusOmittedCounts

        public init(
            branch: String? = nil,
            isDetached: Bool = false,
            oid: String? = nil,
            ahead: Int = 0,
            behind: Int = 0,
            hasUpstream: Bool = false,
            upstream: String? = nil,
            stashCount: Int = 0,
            conflicted: [GitStatusFileEntry] = [],
            staged: [GitStatusFileEntry] = [],
            unstaged: [GitStatusFileEntry] = [],
            untracked: [GitStatusFileEntry] = [],
            omitted: GitStatusOmittedCounts = .none
        ) {
            self.branch = branch
            self.isDetached = isDetached
            self.oid = oid
            self.ahead = ahead
            self.behind = behind
            self.hasUpstream = hasUpstream
            self.upstream = upstream
            self.stashCount = stashCount
            self.conflicted = conflicted
            self.staged = staged
            self.unstaged = unstaged
            self.untracked = untracked
            self.omitted = omitted
        }
    }

    /// `output` is `-z`-terminated: every record (including header lines)
    /// ends at a NUL byte, not a newline. A rename/copy record is **two**
    /// consecutive NUL-terminated tokens — the `2 ...` record ending at
    /// `path`, immediately followed by a second token that is `origPath`
    /// alone. Each group holds at most `GitService.maxListEntries` entries;
    /// the rest are only counted, which needs no path.
    public static func parse(_ output: String) -> Result {
        var result = Result()
        PorcelainRecords.read(output) { records in
            while let record = records.next() {
                if let header = record.rest(after: "# ") {
                    apply(header: header, to: &result)
                } else if record.starts(with: "1 ") {
                    append(record, spacesBeforePath: 8, origPath: nil, to: &result)
                } else if record.starts(with: "2 ") {
                    append(record, spacesBeforePath: 9, origPath: records.next() ?? .empty, to: &result)
                } else if record.starts(with: "u ") {
                    append(.unmerged, record, spacesBeforePath: 10, origPath: nil, to: \.conflicted, \.conflicted, of: &result)
                } else if record.starts(with: "? ") {
                    append(.untracked, record, spacesBeforePath: 1, origPath: nil, to: \.untracked, \.untracked, of: &result)
                }
                // "!" (ignored) entries only appear with `--ignored`, not
                // requested here — nothing to handle.
            }
        }
        return result
    }

    private static func apply(header: PorcelainRecord, to result: inout Result) {
        if let oid = header.rest(after: "branch.oid ") {
            result.oid = oid.text
        } else if let head = header.rest(after: "branch.head ") {
            if head.text == "(detached)" {
                result.isDetached = true
            } else {
                result.branch = head.text
            }
        } else if let upstream = header.rest(after: "branch.upstream ") {
            result.hasUpstream = true
            result.upstream = upstream.text
        } else if let counts = header.rest(after: "branch.ab ") {
            for part in counts.text.split(separator: " ") {
                if part.hasPrefix("+"), let value = Int(part.dropFirst()) {
                    result.ahead = value
                } else if part.hasPrefix("-"), let value = Int(part.dropFirst()) {
                    result.behind = value
                }
            }
        } else if let count = header.rest(after: "stash ") {
            result.stashCount = Int(count.text) ?? 0
        }
    }

    /// Ordinary entry: `1 XY sub mH mI mW hH hI path`. Renamed or copied:
    /// `2 XY sub mH mI mW hH hI X<score> path`, with `origPath` in the token
    /// after it.
    private static func append(_ record: PorcelainRecord, spacesBeforePath: Int, origPath: PorcelainRecord?, to result: inout Result) {
        guard let staged = record.byte(at: 2), let unstaged = record.byte(at: 3), record.byte(at: 4) == UInt8(ascii: " ") else { return }
        if let kind = statusKind(for: staged) {
            append(kind, record, spacesBeforePath: spacesBeforePath, origPath: origPath, to: \.staged, \.staged, of: &result)
        }
        if let kind = statusKind(for: unstaged) {
            append(kind, record, spacesBeforePath: spacesBeforePath, origPath: origPath, to: \.unstaged, \.unstaged, of: &result)
        }
    }

    /// Unmerged entry: `u XY sub m1 m2 m3 mW h1 h2 h3 path`. Untracked:
    /// `? path`.
    private static func append(
        _ kind: GitFileStatusKind, _ record: PorcelainRecord, spacesBeforePath: Int, origPath: PorcelainRecord?,
        to list: WritableKeyPath<Result, [GitStatusFileEntry]>, _ omitted: WritableKeyPath<GitStatusOmittedCounts, Int>,
        of result: inout Result
    ) {
        guard result[keyPath: list].count < GitService.maxListEntries else {
            result.omitted[keyPath: omitted] += 1
            return
        }
        guard let path = record.rest(afterSpaces: spacesBeforePath) else { return }
        result[keyPath: list].append(GitStatusFileEntry(path: path.text, origPath: origPath?.text, statusKind: kind))
    }

    private static func statusKind(for code: UInt8) -> GitFileStatusKind? {
        switch code {
        case UInt8(ascii: "A"): return .added
        case UInt8(ascii: "M"), UInt8(ascii: "T"): return .modified
        case UInt8(ascii: "D"): return .deleted
        case UInt8(ascii: "R"): return .renamed
        case UInt8(ascii: "C"): return .copied
        case UInt8(ascii: "U"): return .unmerged
        default: return nil
        }
    }
}

/// One token of git's `-z` output, as bytes: `String` compares and splits by
/// whole characters, which is slow for a huge list. Valid only inside
/// `PorcelainRecords.read`.
private nonisolated struct PorcelainRecord {
    static var empty: PorcelainRecord { PorcelainRecord(bytes: UnsafeRawBufferPointer(start: nil, count: 0)) }

    let bytes: UnsafeRawBufferPointer

    var text: String { String(decoding: bytes, as: UTF8.self) }

    func byte(at index: Int) -> UInt8? { index < bytes.count ? bytes[index] : nil }

    func starts(with prefix: StaticString) -> Bool {
        bytes.count >= prefix.utf8CodeUnitCount && (prefix.utf8CodeUnitCount == 0
            || memcmp(bytes.baseAddress!, prefix.utf8Start, prefix.utf8CodeUnitCount) == 0)
    }

    func rest(after prefix: StaticString) -> PorcelainRecord? {
        starts(with: prefix) ? PorcelainRecord(bytes: UnsafeRawBufferPointer(rebasing: bytes.dropFirst(prefix.utf8CodeUnitCount))) : nil
    }

    /// What follows the given number of spaces; a path may hold more.
    func rest(afterSpaces count: Int) -> PorcelainRecord? {
        var index = 0
        for _ in 0..<count {
            while index < bytes.count, bytes[index] != UInt8(ascii: " ") { index += 1 }
            guard index < bytes.count else { return nil }
            index += 1
        }
        return PorcelainRecord(bytes: UnsafeRawBufferPointer(rebasing: bytes[index...]))
    }
}

/// Walks the NUL-terminated tokens of git's `-z` output.
private nonisolated struct PorcelainRecords {
    private var remaining: UnsafeRawBufferPointer
    private let skipsEmpty: Bool

    static func read(_ output: String, skippingEmpty: Bool = true, _ body: (inout PorcelainRecords) -> Void) {
        var output = output
        output.withUTF8 { utf8 in
            var records = PorcelainRecords(remaining: UnsafeRawBufferPointer(utf8), skipsEmpty: skippingEmpty)
            body(&records)
        }
    }

    mutating func next() -> PorcelainRecord? {
        while let start = remaining.baseAddress, !remaining.isEmpty {
            let length = memchr(start, 0, remaining.count).map { UnsafeRawPointer($0) - start } ?? remaining.count
            let record = PorcelainRecord(bytes: UnsafeRawBufferPointer(rebasing: remaining[..<length]))
            remaining = UnsafeRawBufferPointer(rebasing: remaining[min(length + 1, remaining.count)...])
            if length > 0 || !skipsEmpty { return record }
        }
        return nil
    }
}

/// Pure parser for `git worktree list --porcelain -z`: every attribute is its
/// own NUL-terminated token and records are separated by an extra NUL. `-z`
/// avoids git's C-quoting of unusual paths, the same reason the status parser
/// uses it.
public nonisolated enum GitWorktreeListParser {
    public static func parse(_ output: String) -> [GitWorktreeEntry] {
        var entries: [GitWorktreeEntry] = []
        var current: GitWorktreeEntry?

        func flush() {
            if let entry = current { entries.append(entry) }
            current = nil
        }

        PorcelainRecords.read(output, skippingEmpty: false) { records in
            while let line = records.next() {
                if line.bytes.isEmpty {
                    flush()
                } else if let path = line.rest(after: "worktree ") {
                    flush()
                    current = GitWorktreeEntry(path: path.text)
                } else if current != nil {
                    apply(line, to: &current!)
                }
            }
        }
        flush()
        return entries
    }

    private static func apply(_ line: PorcelainRecord, to entry: inout GitWorktreeEntry) {
        if let head = line.rest(after: "HEAD ") {
            entry.headSHA = head.text
        } else if let ref = line.rest(after: "branch ") {
            entry.branch = (ref.rest(after: "refs/heads/") ?? ref).text
        } else if let reason = line.rest(after: "locked ") {
            entry.isLocked = true
            entry.lockReason = reason.text
        } else if let reason = line.rest(after: "prunable ") {
            entry.isPrunable = true
            entry.pruneReason = reason.text
        } else {
            switch line.text {
            case "detached": entry.isDetached = true
            case "bare": entry.isBare = true
            case "locked": entry.isLocked = true
            case "prunable": entry.isPrunable = true
            default: break
            }
        }
    }

    /// Main worktree first (git prints it first), then the linked worktrees
    /// sorted by path; the entry whose path matches `currentPath` (compared
    /// after symlink resolution, so `/tmp` and `/private/tmp` agree) is marked
    /// current. A bare entry is never current. `resolve` reads the disk, so
    /// this never runs on the main thread.
    public static func ordered(
        _ entries: [GitWorktreeEntry], currentPath: String, resolve: (String) -> String = resolvingLinks
    ) -> [GitWorktreeEntry] {
        let normalizedCurrent = resolve(currentPath)
        return sortedLinkedFirst(entries).map { entry in
            var marked = entry
            marked.isCurrent = !entry.isBare && resolve(entry.path) == normalizedCurrent
            return marked
        }
    }

    /// The first entry (the main worktree), then the rest sorted by path.
    /// Pure: it never touches the filesystem, so it suits a server's paths.
    public static func sortedLinkedFirst(_ entries: [GitWorktreeEntry]) -> [GitWorktreeEntry] {
        guard let first = entries.first else { return [] }
        let linked = entries.dropFirst().sorted {
            $0.path.localizedStandardCompare($1.path) == .orderedAscending
        }
        return [first] + linked
    }

    public static func resolvingLinks(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }
}
