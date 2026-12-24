// ProcessGitStatusScannerTests.swift

import BelfryProtocol
import Darwin
import Foundation
import Testing
@testable import BattyKit

/// Real, end-to-end tests against `ProcessGitStatusScanner` — spawning the
/// actual `git` binary against real temporary repositories on disk. Filed
/// in review round 1 as a gap: every other test in this area exercises the
/// pure parser or the lifecycle conformer's *seams* (test doubles); nothing
/// exercised the actual `Process`/`rev-parse` plumbing this type owns,
/// which is exactly where both round-1 blocking findings (B1 — path
/// quoting, B2 — worktree detection comparing two differently-shaped
/// paths) lived.
///
/// Each test builds its own temp directory under
/// `FileManager.default.temporaryDirectory` and removes it afterward.
///
/// The git fixtures block on `waitUntilExit()`, so the real-git tests and
/// their helpers are `nonisolated`: on the main actor they would stall every
/// other test in the run.
@Suite(.auditsSignals)
@MainActor
struct ProcessGitStatusScannerTests {

    // MARK: - Fixture helpers

    nonisolated private static func runGit(_ arguments: [String], in directory: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git"] + arguments
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try? process.run()
        process.waitUntilExit()
    }

    nonisolated private static func makeTempDirectory() -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("GitStatusScannerTests-\(UUID().uuidString)")
            .path
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    /// A repo with local (not global) user config and one commit, so
    /// `git commit` never depends on the test machine's own git identity.
    nonisolated private static func makeRepoWithOneCommit() -> String {
        let dir = makeTempDirectory()
        runGit(["init", "-q", "-b", "main"], in: dir)
        runGit(["config", "user.email", "test@example.com"], in: dir)
        runGit(["config", "user.name", "Test"], in: dir)
        FileManager.default.createFile(atPath: dir + "/README.txt", contents: Data("hello\n".utf8))
        runGit(["add", "."], in: dir)
        runGit(["commit", "-q", "-m", "init"], in: dir)
        return dir
    }

    nonisolated private static func removeTempDirectory(_ path: String) {
        try? FileManager.default.removeItem(atPath: path)
    }

    /// A repo whose `*.bin` files go through a required clean filter named by
    /// a bare command that lives only in the returned tool directory, with
    /// `data.bin`'s stat data dirtied so `git status` must run the filter.
    nonisolated private static func makeRepoWithARequiredCleanFilter() -> (repo: String, toolDirectory: String) {
        let toolDirectory = makeTempDirectory()
        let script = toolDirectory + "/batty-test-clean-filter"
        FileManager.default.createFile(atPath: script, contents: Data("#!/bin/sh\nexec cat\n".utf8))
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)

        let repo = makeRepoWithOneCommit()
        FileManager.default.createFile(atPath: repo + "/.gitattributes", contents: Data("*.bin filter=battytest\n".utf8))
        runGit(["config", "filter.battytest.clean", script], in: repo)
        runGit(["config", "filter.battytest.required", "true"], in: repo)
        FileManager.default.createFile(atPath: repo + "/data.bin", contents: Data("payload\n".utf8))
        runGit(["add", "."], in: repo)
        runGit(["commit", "-q", "-m", "filtered"], in: repo)
        runGit(["config", "filter.battytest.clean", "batty-test-clean-filter"], in: repo)
        try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: repo + "/data.bin")
        return (repo, toolDirectory)
    }

    nonisolated private static var filterTestEnvironment: [String: String] {
        ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": NSHomeDirectory()]
    }

    // MARK: - Tool directories (#0812)

    @Test nonisolated func scanFindsAFilterCommandInAnAppendedToolDirectory() async {
        let fixture = Self.makeRepoWithARequiredCleanFilter()
        defer {
            Self.removeTempDirectory(fixture.repo)
            Self.removeTempDirectory(fixture.toolDirectory)
        }

        let scanner = ProcessGitStatusScanner(environment: Self.filterTestEnvironment, toolDirectories: [fixture.toolDirectory])
        let result = await scanner.scan(atPath: fixture.repo)
        guard case .snapshot(let raw) = result else {
            Issue.record("expected .snapshot, got \(result)")
            return
        }
        #expect(!raw.statusOutput.contains("data.bin"))
    }

    @Test nonisolated func scanReportsScanFailedWhenARequiredFilterCommandIsNotOnPATH() async {
        let fixture = Self.makeRepoWithARequiredCleanFilter()
        defer {
            Self.removeTempDirectory(fixture.repo)
            Self.removeTempDirectory(fixture.toolDirectory)
        }

        let scanner = ProcessGitStatusScanner(environment: Self.filterTestEnvironment, toolDirectories: [])
        let result = await scanner.scan(atPath: fixture.repo)
        guard case .scanFailed(let message) = result else {
            Issue.record("expected .scanFailed, got \(result)")
            return
        }
        #expect(!message.isEmpty)
    }

    // MARK: - Basic scan

    @Test nonisolated func scanOfACleanRepoReturnsASnapshotWithTheCorrectBranch() async {
        let dir = Self.makeRepoWithOneCommit()
        defer { Self.removeTempDirectory(dir) }

        let result = await ProcessGitStatusScanner().scan(atPath: dir)
        guard case .snapshot(let raw) = result else {
            Issue.record("expected .snapshot, got \(result)")
            return
        }
        let parsed = GitStatusPorcelainParser.parse(raw.statusOutput)
        #expect(parsed.branch == "main")
        #expect(raw.isWorktree == false)
        #expect(raw.submoduleParentName == nil)
        #expect(raw.operationMarker == .none)
    }

    // MARK: - Defined non-repo / hostile-path states

    @Test nonisolated func scanOfABareRepositoryReturnsNotARepository() async {
        let dir = Self.makeTempDirectory()
        defer { Self.removeTempDirectory(dir) }
        Self.runGit(["init", "-q", "--bare"], in: dir)

        let result = await ProcessGitStatusScanner().scan(atPath: dir)
        #expect(result == .notARepository)
    }

    @Test nonisolated func scanOfAMissingDirectoryReturnsNotARepository() async {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("GitStatusScannerTests-missing-\(UUID().uuidString)")
            .path
        let result = await ProcessGitStatusScanner().scan(atPath: missing)
        #expect(result == .notARepository)
    }

    @Test nonisolated func scanOfAPlainDirectoryThatIsNotARepositoryReturnsNotARepository() async {
        let dir = Self.makeTempDirectory()
        defer { Self.removeTempDirectory(dir) }
        // No `git init` — just an ordinary empty directory.
        let result = await ProcessGitStatusScanner().scan(atPath: dir)
        #expect(result == .notARepository)
    }

    // MARK: - Git that fails before it names a repository

    /// Scans with a fake `git` that runs `body`.
    nonisolated private static func scan(withGit body: String) async -> GitStatusScanResult {
        let bin = makeFakeGit(body)
        defer { removeTempDirectory(bin) }
        return await ProcessGitStatusScanner(environment: ["PATH": bin + ":/bin"], toolDirectories: []).scan(atPath: "/")
    }

    @Test nonisolated func gitThatRefusesToRunIsNotAMissingRepository() async {
        let result = await Self.scan(withGit: "echo 'You have not agreed to the Xcode license agreements.' >&2; exit 69")
        #expect(result == .scanFailed("You have not agreed to the Xcode license agreements."))
    }

    /// Git exits with 128 here, as it does without a repository.
    @Test nonisolated func aRefusedOwnerShowsGitsOwnText() async {
        let text = """
        fatal: detected dubious ownership in repository at '/x/not a git repository'
        To add an exception for this directory, call:

        \tgit config --global --add safe.directory '/x/not a git repository'
        """
        #expect(await Self.scan(withGit: "cat >&2 <<'END'\n\(text)\nEND\nexit 128") == .scanFailed(text))
    }

    @Test nonisolated func gitThatCannotStartIsAFailure() async {
        let empty = Self.makeTempDirectory()
        defer { Self.removeTempDirectory(empty) }
        let result = await ProcessGitStatusScanner(environment: ["PATH": empty], toolDirectories: []).scan(atPath: "/")
        #expect(result == .scanFailed(GitStatusRemoteText.gitNotInstalled))
    }

    /// Started without them, `/usr/bin/git` opens macOS's install dialog. Had
    /// it run here, "/" would be `.notARepository`.
    @Test nonisolated func macOSGitIsNotStartedWithoutDeveloperTools() async {
        let scanner = ProcessGitStatusScanner(environment: ["PATH": "/usr/bin:/bin"], toolDirectories: [], hasDeveloperTools: { false })
        #expect(await scanner.scan(atPath: "/") == .scanFailed(GitStatusRemoteText.gitNotInstalled))
    }

    @Test nonisolated func anotherGitNeedsNoDeveloperTools() async {
        let bin = Self.makeFakeGit("echo 'fatal: ran' >&2; exit 128")
        defer { Self.removeTempDirectory(bin) }
        let scanner = ProcessGitStatusScanner(environment: ["PATH": bin + ":/usr/bin:/bin"], toolDirectories: [], hasDeveloperTools: { false })
        #expect(await scanner.scan(atPath: "/") == .scanFailed("fatal: ran"))
    }

    @Test nonisolated func anUnknownExit128IsAFailure() async {
        #expect(await Self.scan(withGit: "echo 'fatal: something new' >&2; exit 128") == .scanFailed("fatal: something new"))
        #expect(await Self.scan(withGit: "exit 128") == .scanFailed("git rev-parse exited 128"))
    }

    @Test nonisolated func aWarningBeforeGitsReasonDoesNotMatter() async {
        let result = await Self.scan(withGit: """
        echo 'warning: something' >&2
        echo 'fatal: not a git repository (or any of the parent directories): .git' >&2
        exit 128
        """)
        #expect(result == .notARepository)
    }

    /// Git's reason is read in English, but a filter that `git status` starts
    /// keeps the user's language.
    @Test nonisolated func onlyTheFirstCommandGetsTheCLocale() async throws {
        let bin = Self.makeTempDirectory()
        defer { Self.removeTempDirectory(bin) }
        let log = bin + "/locales"
        let fake = Self.makeFakeGit("""
        echo "$3:$LC_ALL" >> '\(log)'
        [ "$3" = rev-parse ] && printf 'true\\n/r/.git\\n/r/.git\\n/r\\n'
        exit 0
        """)
        defer { Self.removeTempDirectory(fake) }
        let scanner = ProcessGitStatusScanner(environment: ["PATH": fake + ":/bin", "LC_ALL": "de_DE.UTF-8"], toolDirectories: [])
        guard case .snapshot = await scanner.scan(atPath: "/") else { Issue.record("no snapshot"); return }
        let lines = try String(contentsOfFile: log, encoding: .utf8).split(separator: "\n")
        #expect(lines == ["rev-parse:C", "/:de_DE.UTF-8", "worktree:de_DE.UTF-8"])
    }

    // MARK: - Worktree detection (review round 1, B2)

    /// The exact regression: a `.gitStatus` pane split off a terminal
    /// `cd`'d into any subdirectory of a plain (non-worktree) checkout —
    /// the common case, since `SplitTree.makePane` inherits the source
    /// pane's cwd — must not report a false "Worktree" badge.
    @Test nonisolated func scanOfAPlainSubdirectoryIsNotMisidentifiedAsAWorktree() async {
        let dir = Self.makeRepoWithOneCommit()
        defer { Self.removeTempDirectory(dir) }
        let subdir = dir + "/a/b"
        try? FileManager.default.createDirectory(atPath: subdir, withIntermediateDirectories: true)

        let rootResult = await ProcessGitStatusScanner().scan(atPath: dir)
        let subdirResult = await ProcessGitStatusScanner().scan(atPath: subdir)
        guard case .snapshot(let rootRaw) = rootResult, case .snapshot(let subdirRaw) = subdirResult else {
            Issue.record("expected both scans to succeed: root=\(rootResult) subdir=\(subdirResult)")
            return
        }
        #expect(rootRaw.isWorktree == false)
        #expect(subdirRaw.isWorktree == false)
    }

    /// Review round 3, R1 (blocking): `git status --porcelain=v2` always
    /// reports paths relative to the repository's *toplevel*, never the
    /// directory `-C` targeted. Scanning from a subdirectory and then
    /// building an absolute path from `directoryPath` (the subdirectory)
    /// instead of `raw.repositoryToplevel` silently doubles the
    /// subdirectory into the path — measured before this fix: a real
    /// 166-byte diff became 0 bytes, and a real file's composed URL
    /// stopped existing. This test scans from a subdirectory and pins
    /// both halves of the fix: `diff(atPath:)` using the resolved
    /// toplevel returns the real diff, and the toplevel-based absolute
    /// URL for the changed file actually exists on disk.
    @Test nonisolated func scanFromASubdirectoryResolvesPathsRelativeToTheRepositoryToplevel() async {
        let dir = Self.makeRepoWithOneCommit()
        defer { Self.removeTempDirectory(dir) }
        let srcDir = dir + "/src"
        try? FileManager.default.createDirectory(atPath: srcDir, withIntermediateDirectories: true)
        let filePath = srcDir + "/nested.txt"
        FileManager.default.createFile(atPath: filePath, contents: Data("original\n".utf8))
        Self.runGit(["add", "."], in: dir)
        Self.runGit(["commit", "-q", "-m", "add nested file"], in: dir)
        try? "original\nmodified\n".write(toFile: filePath, atomically: true, encoding: .utf8)

        // Scan FROM the subdirectory — directoryPath would be `srcDir`,
        // not the repo root, in a real `.gitStatus` pane targeting it.
        let result = await ProcessGitStatusScanner().scan(atPath: srcDir)
        guard case .snapshot(let raw) = result else {
            Issue.record("expected .snapshot, got \(result)")
            return
        }
        let parsed = GitStatusPorcelainParser.parse(raw.statusOutput)
        guard let entry = parsed.unstaged.first(where: { $0.path.hasSuffix("nested.txt") }) else {
            Issue.record("expected an unstaged entry for the nested file; parsed unstaged=\(parsed.unstaged)")
            return
        }

        // `entry.path` is relative to `raw.repositoryToplevel`, not
        // `srcDir` — the scan's own base directory is irrelevant to how
        // porcelain paths are expressed.
        let diff = await ProcessGitStatusScanner().diff(atPath: raw.repositoryToplevel, file: entry.path, origPath: nil, untracked: false, staged: false)
        #expect(Self.text(diff)?.isEmpty == false, "expected a non-empty diff using the resolved toplevel as the base; got \(diff)")

        let composedURL = URL(fileURLWithPath: raw.repositoryToplevel).appendingPathComponent(entry.path)
        #expect(FileManager.default.fileExists(atPath: composedURL.path), "composed absolute file URL must exist: \(composedURL.path)")

        // The bug this guards against, made explicit: building the same
        // URL from the *subdirectory* `git` was invoked in (the pre-fix
        // behavior) must NOT resolve to a real file — if it did, this
        // test would not actually be exercising the regression.
        let wrongURL = URL(fileURLWithPath: srcDir).appendingPathComponent(entry.path)
        #expect(!FileManager.default.fileExists(atPath: wrongURL.path), "sanity check: the pre-fix (directoryPath-based) URL must not exist, or this test isn't exercising R1")
    }

    @Test nonisolated func scanOfALinkedWorktreeIsIdentifiedAsAWorktreeAtRootAndInASubdirectory() async {
        let main = Self.makeRepoWithOneCommit()
        defer { Self.removeTempDirectory(main) }
        let worktreeDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("GitStatusScannerTests-worktree-\(UUID().uuidString)")
            .path
        defer { Self.removeTempDirectory(worktreeDir) }
        Self.runGit(["worktree", "add", "-q", worktreeDir, "-b", "wt-branch"], in: main)

        let rootResult = await ProcessGitStatusScanner().scan(atPath: worktreeDir)
        guard case .snapshot(let rootRaw) = rootResult else {
            Issue.record("expected .snapshot at worktree root, got \(rootResult)")
            return
        }
        #expect(rootRaw.isWorktree == true)

        let subdir = worktreeDir + "/sub"
        try? FileManager.default.createDirectory(atPath: subdir, withIntermediateDirectories: true)
        let subdirResult = await ProcessGitStatusScanner().scan(atPath: subdir)
        guard case .snapshot(let subdirRaw) = subdirResult else {
            Issue.record("expected .snapshot in worktree subdirectory, got \(subdirResult)")
            return
        }
        #expect(subdirRaw.isWorktree == true)
    }

    // MARK: - The folders to watch

    nonisolated private static func watchPlan(scanning path: String) async -> GitWatchPlan? {
        guard case .snapshot(let raw) = await ProcessGitStatusScanner().scan(atPath: path) else { return nil }
        return raw.watchPlan
    }

    nonisolated private static func real(_ path: String) -> String {
        StaticFilePathResolver.realPath(path) ?? path
    }

    @Test nonisolated func gitFoldersOfAPlainCheckout() async {
        let repo = Self.makeRepoWithOneCommit()
        defer { Self.removeTempDirectory(repo) }
        let top = Self.real(repo)
        #expect(top != repo, "the temporary folder is reached through a link, and FSEvents reports the real path")
        #expect(await Self.watchPlan(scanning: repo) == .repository(top: top, gitFolder: top + "/.git", commonFolder: top + "/.git"))
    }

    @Test nonisolated func gitFoldersSeenFromASubfolder() async {
        let repo = Self.makeRepoWithOneCommit()
        defer { Self.removeTempDirectory(repo) }
        try? FileManager.default.createDirectory(atPath: repo + "/one/two", withIntermediateDirectories: true)
        let top = Self.real(repo)
        #expect(await Self.watchPlan(scanning: repo + "/one/two") == .repository(top: top, gitFolder: top + "/.git", commonFolder: top + "/.git"))
    }

    @Test nonisolated func gitFoldersOfALinkedWorktree() async {
        let main = Self.makeRepoWithOneCommit()
        defer { Self.removeTempDirectory(main) }
        let linked = Self.makeTempDirectory()
        defer { Self.removeTempDirectory(linked) }
        Self.runGit(["worktree", "add", "-q", linked + "/wt", "-b", "wt-branch"], in: main)
        let common = Self.real(main) + "/.git"
        #expect(await Self.watchPlan(scanning: linked + "/wt")
            == .repository(top: Self.real(linked) + "/wt", gitFolder: common + "/worktrees/wt", commonFolder: common))
    }

    @Test nonisolated func gitFoldersOfASubmodule() async {
        let parent = Self.makeRepoWithOneCommit()
        defer { Self.removeTempDirectory(parent) }
        let childSource = Self.makeRepoWithOneCommit()
        defer { Self.removeTempDirectory(childSource) }
        Self.runGit(["-c", "protocol.file.allow=always", "submodule", "add", "-q", childSource, "child"], in: parent)
        let git = Self.real(parent) + "/.git/modules/child"
        #expect(await Self.watchPlan(scanning: parent + "/child")
            == .repository(top: Self.real(parent) + "/child", gitFolder: git, commonFolder: git))
    }

    @Test nonisolated func scanOfASubmoduleReportsTheSuperprojectName() async {
        let parent = Self.makeRepoWithOneCommit()
        defer { Self.removeTempDirectory(parent) }
        let childSource = Self.makeRepoWithOneCommit()
        defer { Self.removeTempDirectory(childSource) }

        Self.runGit(["-c", "protocol.file.allow=always", "submodule", "add", "-q", childSource, "child"], in: parent)
        let submodulePath = parent + "/child"

        let result = await ProcessGitStatusScanner().scan(atPath: submodulePath)
        guard case .snapshot(let raw) = result else {
            Issue.record("expected .snapshot inside submodule, got \(result)")
            return
        }
        #expect(raw.submoduleParentName == (parent as NSString).lastPathComponent)
    }

    /// Review round 3, R2: a `git status` that fails on a *real*
    /// repository (a corrupt index, a permissions problem) must not
    /// report `.notARepository` — `rev-parse --is-inside-work-tree`
    /// already confirmed this directory *is* one; `.scanFailed` (added in
    /// round 1 for exactly this "don't lie about the tree" class) is the
    /// honest answer, carrying the captured stderr.
    @Test nonisolated func scanOfARepositoryWithACorruptIndexReturnsScanFailedNotNotARepository() async {
        let dir = Self.makeRepoWithOneCommit()
        defer { Self.removeTempDirectory(dir) }
        // A truncated/corrupt index makes `git status` fail with exit 128
        // while `rev-parse --is-inside-work-tree` still succeeds — the
        // exact split this fix depends on.
        try? "corrupt".write(toFile: dir + "/.git/index", atomically: true, encoding: .utf8)

        let result = await ProcessGitStatusScanner().scan(atPath: dir)
        guard case .scanFailed(let message) = result else {
            Issue.record("expected .scanFailed for a real repo with a corrupt index, got \(result)")
            return
        }
        #expect(!message.isEmpty)
    }

    // MARK: - Real filesystem bytes (review round 1, B1)

    /// A real, on-disk non-ASCII filename, scanned end to end through the
    /// actual subprocess and parser — not just the pure-parser fixture
    /// test, which can't catch a decode step this class itself owns.
    @Test nonisolated func scanHandlesARealNonASCIIFilenameEndToEnd() async {
        let dir = Self.makeRepoWithOneCommit()
        defer { Self.removeTempDirectory(dir) }
        let fileName = "café.txt"
        #expect(fileName.utf8.contains(0xC3)) // sanity: genuinely non-ASCII bytes, not literal backslash text
        FileManager.default.createFile(atPath: dir + "/" + fileName, contents: Data("x".utf8))

        let result = await ProcessGitStatusScanner().scan(atPath: dir)
        guard case .snapshot(let raw) = result else {
            Issue.record("expected .snapshot, got \(result)")
            return
        }
        let parsed = GitStatusPorcelainParser.parse(raw.statusOutput)
        #expect(parsed.untracked == [GitStatusFileEntry(path: fileName, statusKind: .untracked)])
    }

    // MARK: - diff()

    nonisolated private static func text(_ peek: GitDiffPeek) -> String? {
        if case .text(let text, _) = peek { return text }
        return nil
    }

    nonisolated private static func diff(_ dir: String, _ file: String, origPath: String? = nil, untracked: Bool = false, staged: Bool = false) async -> GitDiffPeek {
        await ProcessGitStatusScanner().diff(atPath: dir, file: file, origPath: origPath, untracked: untracked, staged: staged)
    }

    /// A temp folder holding an executable `git` script with `body`, for a
    /// scanner whose `PATH` is only that folder.
    nonisolated private static func makeFakeGit(_ body: String) -> String {
        let dir = makeTempDirectory()
        let script = dir + "/git"
        FileManager.default.createFile(atPath: script, contents: Data("#!/bin/sh\n\(body)\n".utf8))
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)
        return dir
    }

    @Test nonisolated func diffReturnsTheUnstagedDiffForAModifiedFile() async {
        let dir = Self.makeRepoWithOneCommit()
        defer { Self.removeTempDirectory(dir) }
        try? "hello\nworld\n".write(toFile: dir + "/README.txt", atomically: true, encoding: .utf8)

        let diff = await Self.diff(dir, "README.txt")
        guard case .text(let text, let truncated) = diff else {
            Issue.record("expected .text, got \(diff)")
            return
        }
        #expect(text.contains("+world"))
        #expect(!truncated)
    }

    @Test nonisolated func diffOfAPathWithNoChangeIsEmptyText() async {
        let dir = Self.makeRepoWithOneCommit()
        defer { Self.removeTempDirectory(dir) }

        #expect(await Self.diff(dir, "does-not-exist.txt") == .text("", truncated: false))
    }

    @Test nonisolated func diffOfAStagedRenamePairsItWithItsOrigPath() async {
        let dir = Self.makeRepoWithOneCommit()
        defer { Self.removeTempDirectory(dir) }
        let lines = (1...20).map { "line \($0)" }
        try? (lines.joined(separator: "\n") + "\n").write(toFile: dir + "/old.txt", atomically: true, encoding: .utf8)
        Self.runGit(["add", "."], in: dir)
        Self.runGit(["commit", "-q", "-m", "old"], in: dir)
        Self.runGit(["mv", "old.txt", "new.txt"], in: dir)
        var edited = lines
        edited[9] = "line ten, edited"
        try? (edited.joined(separator: "\n") + "\n").write(toFile: dir + "/new.txt", atomically: true, encoding: .utf8)
        Self.runGit(["add", "."], in: dir)

        let text = Self.text(await Self.diff(dir, "new.txt", origPath: "old.txt", staged: true)) ?? ""
        #expect(text.contains("rename from old.txt"), "\(text)")
        #expect(text.contains("rename to new.txt"), "\(text)")
        #expect(text.contains("+line ten, edited"), "\(text)")
    }

    @Test nonisolated func diffOfAnUntrackedFileShowsItAgainstNothing() async {
        let dir = Self.makeRepoWithOneCommit()
        defer { Self.removeTempDirectory(dir) }
        try? "line\n".write(toFile: dir + "/new.txt", atomically: true, encoding: .utf8)

        let text = Self.text(await Self.diff(dir, "new.txt", untracked: true)) ?? ""
        #expect(text.contains("new file mode"), "\(text)")
        #expect(text.contains("+line"), "\(text)")
    }

    @Test nonisolated func diffOfAnUntrackedFolderRunsNoGit() async {
        let marker = Self.makeTempDirectory() + "/ran"
        let fakeDir = Self.makeFakeGit("touch '\(marker)'")
        defer {
            Self.removeTempDirectory(fakeDir)
            Self.removeTempDirectory((marker as NSString).deletingLastPathComponent)
        }
        let scanner = ProcessGitStatusScanner(environment: ["PATH": fakeDir], toolDirectories: [])

        let peek = await scanner.diff(atPath: fakeDir, file: "build/", origPath: nil, untracked: true, staged: false)
        #expect(peek == .unavailable(nil))
        #expect(!FileManager.default.fileExists(atPath: marker))
    }

    @Test nonisolated func diffOfABinaryFileIsBinary() async {
        let dir = Self.makeRepoWithOneCommit()
        defer { Self.removeTempDirectory(dir) }
        FileManager.default.createFile(atPath: dir + "/blob.bin", contents: Data([0, 1, 2, 0, 3]))
        Self.runGit(["add", "."], in: dir)
        Self.runGit(["commit", "-q", "-m", "blob"], in: dir)
        FileManager.default.createFile(atPath: dir + "/blob.bin", contents: Data([0, 9, 9, 0, 3]))
        FileManager.default.createFile(atPath: dir + "/loose.bin", contents: Data([0, 7, 0]))

        #expect(await Self.diff(dir, "blob.bin") == .binary)
        #expect(await Self.diff(dir, "loose.bin", untracked: true) == .binary)
    }

    @Test nonisolated func diffOverTheCapIsCutAtALineEnd() async {
        let dir = Self.makeRepoWithOneCommit()
        defer { Self.removeTempDirectory(dir) }
        let big = (0..<20_000).map { "numbered line \($0) of a long rewrite" }.joined(separator: "\n") + "\n"
        #expect(big.utf8.count > 300 << 10)
        try? big.write(toFile: dir + "/README.txt", atomically: true, encoding: .utf8)

        let diff = await Self.diff(dir, "README.txt")
        guard case .text(let text, let truncated) = diff else {
            Issue.record("expected .text, got \(diff)")
            return
        }
        #expect(truncated)
        #expect(text.utf8.count <= GitService.maxDiffBytes)
        #expect(text.utf8.count > GitService.maxDiffBytes - 200)
        #expect(text.hasSuffix("\n"))
    }

    /// A git that never stops writing ends only because the drain sends
    /// SIGTERM at the cap and keeps reading. The real-clock deadline is only
    /// the failure guard: without the cap this fails as a timeout.
    @Test nonisolated func diffOfAnEndlessGitStopsAtTheCap() async {
        let fakeDir = Self.makeFakeGit("exec /usr/bin/yes 'endless line'")
        defer { Self.removeTempDirectory(fakeDir) }
        let scanner = ProcessGitStatusScanner(environment: ["PATH": fakeDir], toolDirectories: [])

        let diff = await scanner.diff(atPath: fakeDir, file: "a.txt", origPath: nil, untracked: false, staged: false)
        guard case .text(let text, let truncated) = diff else {
            Issue.record("expected .text, got \(diff)")
            return
        }
        #expect(truncated)
        #expect(text.utf8.count <= GitService.maxDiffBytes)
        #expect(text.hasSuffix("endless line\n"))
    }

    @Test nonisolated func diffPeekKeepsAtMostTheCapWhenTheExtraByteEndsALine() {
        var data = Data(repeating: UInt8(ascii: "a"), count: GitService.maxDiffBytes)
        data[100] = UInt8(ascii: "\n")
        data.append(UInt8(ascii: "\n"))

        let peek = ProcessGitStatusScanner.diffPeek(data, capped: true)
        guard case .text(let text, let truncated) = peek else {
            Issue.record("expected .text, got \(peek)")
            return
        }
        #expect(truncated)
        #expect(text.utf8.count == 101)
    }

    @Test nonisolated func diffIgnoresExternalDiffAndTextconv() async {
        let dir = Self.makeRepoWithOneCommit()
        let tools = Self.makeTempDirectory()
        defer {
            Self.removeTempDirectory(dir)
            Self.removeTempDirectory(tools)
        }
        for name in ["external", "textconv"] {
            let script = tools + "/" + name
            FileManager.default.createFile(atPath: script, contents: Data("#!/bin/sh\necho EXTERNAL\n".utf8))
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)
        }
        Self.runGit(["config", "diff.external", tools + "/external"], in: dir)
        Self.runGit(["config", "diff.battytest.textconv", tools + "/textconv"], in: dir)
        FileManager.default.createFile(atPath: dir + "/.gitattributes", contents: Data("*.txt diff=battytest\n".utf8))
        Self.runGit(["add", ".gitattributes"], in: dir)
        Self.runGit(["commit", "-q", "-m", "attributes"], in: dir)
        try? "hello\nworld\n".write(toFile: dir + "/README.txt", atomically: true, encoding: .utf8)

        let text = Self.text(await Self.diff(dir, "README.txt")) ?? ""
        #expect(!text.contains("EXTERNAL"), "\(text)")
        #expect(text.contains("+world"), "\(text)")
    }

    @Test nonisolated func diffOfAHungGitIsKilledAtTheDeadline() async {
        // A git that never finishes, with no timer: `cat` blocks opening a
        // FIFO nobody writes to. `exec`, so the pid `Process` holds is `cat`
        // itself and SIGKILL closes the pipes.
        let fifoDir = Self.makeTempDirectory()
        let fifo = fifoDir + "/never-written"
        #expect(mkfifo(fifo, 0o600) == 0)
        let fakeDir = Self.makeFakeGit("exec /bin/cat '\(fifo)'")
        defer {
            // Releases a `cat` that a failed run left blocked on the FIFO.
            let writer = open(fifo, O_WRONLY | O_NONBLOCK)
            if writer >= 0 { close(writer) }
            Self.removeTempDirectory(fakeDir)
            Self.removeTempDirectory(fifoDir)
        }
        let clock = TestClock()
        let registry = PendingTeardownReapRegistry()
        let scanner = ProcessGitStatusScanner(teardownReapRegistry: registry, environment: ["PATH": fakeDir], toolDirectories: [], diffClock: clock)

        let task = Task.detached {
            await scanner.diff(atPath: fakeDir, file: "a.txt", origPath: nil, untracked: false, staged: false)
        }
        // The deadline sleep registers only once git has launched.
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: .seconds(GitService.scanTimeoutSeconds)) == 1)
        #expect(await task.value == .unavailable(GitStatusRemoteText.localDiffTimedOut))

        // Nothing left to reap: the killed git left `activeProcesses`.
        scanner.terminateAndWaitBriefly()
        #expect(registry.pendingCountForTesting == 0)
    }

    @Test nonisolated func diffDeadlineIsCancelledWhenGitFinishes() async {
        let dir = Self.makeRepoWithOneCommit()
        defer { Self.removeTempDirectory(dir) }
        try? "hello\nworld\n".write(toFile: dir + "/README.txt", atomically: true, encoding: .utf8)
        let clock = TestClock()
        let scanner = ProcessGitStatusScanner(diffClock: clock)

        let diff = await scanner.diff(atPath: dir, file: "README.txt", origPath: nil, untracked: false, staged: false)
        #expect(Self.text(diff)?.contains("+world") == true)
        #expect(clock.pendingCount == 0)
        #expect(await clock.advance(by: .seconds(GitService.scanTimeoutSeconds)) == 0)
    }

    // MARK: - terminate*() are safe no-ops when nothing is running

    @Test nonisolated func terminateIfRunningIsASafeNoOpWhenNothingHasEverRun() {
        let scanner = ProcessGitStatusScanner()
        scanner.terminateIfRunning() // must not crash / raise NSInvalidArgumentException
    }

    @Test nonisolated func terminateAndWaitBrieflyIsASafeNoOpWhenNothingHasEverRun() {
        let scanner = ProcessGitStatusScanner()
        scanner.terminateAndWaitBriefly() // must not crash and must not block
    }

    @Test nonisolated func terminateIfRunningAfterAScanCompletedIsASafeNoOp() async {
        let dir = Self.makeRepoWithOneCommit()
        defer { Self.removeTempDirectory(dir) }
        let scanner = ProcessGitStatusScanner()
        _ = await scanner.scan(atPath: dir)
        scanner.terminateIfRunning() // the process has already exited — must not crash
    }

    // MARK: - Overlapping scans
    //
    // `changeDirectory(to:)` suspends the current scan without waiting for
    // its subprocess to exit (fire-and-forget `terminateIfRunning()`) and
    // immediately starts a new one, so two `run()` calls can genuinely be
    // in flight on the same `ProcessGitStatusScanner` at once. These tests
    // register real, independently-spawned `/bin/cat` processes through
    // the `addActiveProcess`/`removeActiveProcess` testability hooks —
    // exactly the calls `run()` itself makes around a real `git`
    // subprocess — so the tracking behavior is exercised deterministically
    // instead of racing an actual git subprocess's short, nondeterministic
    // duration.

    /// A process that stays alive until it is signalled (its stdin is held
    /// open, never written), and that dies immediately on `SIGTERM`: `cat`
    /// has no handler for it, so the default disposition (terminate)
    /// applies — so assertions check final state, not timing.
    private static func makeHeldProcess() -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/cat")
        ChildLifetime.hold(process)
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        return process
    }

    @Test func terminateAndWaitBrieflyTerminatesEveryOverlappingTrackedProcess() async throws {
        let scanner = ProcessGitStatusScanner()
        let fixture = ChildProcessFixture()
        defer { await fixture.killAndAwaitAll() }
        let processA = Self.makeHeldProcess()
        let processB = Self.makeHeldProcess()
        try fixture.run(processA)
        try fixture.run(processB)

        // Simulates the exact interleaving that overlaps scans: scan B's
        // `run()` registers its process while scan A's is still tracked too.
        scanner.addActiveProcess(processA)
        scanner.addActiveProcess(processB)

        scanner.terminateAndWaitBriefly()
        // #0422: the bounded wait no longer happens synchronously inside
        // `terminateAndWaitBriefly()` — it's deferred to a background task
        // per process, so this test awaits that task deterministically
        // instead of asserting immediately after the call returns.
        await scanner.awaitPendingTeardownReapsForTesting()

        #expect(!processA.isRunning, "an older scan's process must not survive teardown")
        #expect(!processB.isRunning, "a newer, overlapping scan's process must not survive teardown")
    }

    // MARK: - #0422: teardown must not block the caller

    /// The regression this issue is about, pinned directly: a process that
    /// ignores `SIGTERM` entirely (`trap '' TERM`) used to keep
    /// `terminateAndWaitBriefly()` blocking its caller for the full 0.3s
    /// bound — and, pre-#0360, could silently escape signaling altogether.
    /// A single process, no grandchild (`exec` replaces the shell rather
    /// than leaving it as a parent of `sleep`), so there is exactly one PID
    /// for this test to track and reap — no orphan-detection subtlety about
    /// signaling a process group.
    ///
    /// `echo ready` before the `exec`, with stdout on a pipe the caller
    /// reads via `ChildProcessReadiness.waitForData(on:)`, closes a real
    /// race — without it, a
    /// test could call `terminateAndWaitBriefly()` (sending `SIGTERM`)
    /// before `sh` finished installing `trap '' TERM`, in which case the
    /// child died normally on the signal like any other process and every
    /// assertion in these tests about ignoring `SIGTERM` passed vacuously.
    private static func makeStubbornProcess() -> (process: Process, readyPipe: Pipe) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "trap '' TERM; echo ready; \(ChildLifetime.holdCommand)"]
        ChildLifetime.hold(process)
        let readyPipe = Pipe()
        process.standardOutput = readyPipe
        process.standardError = Pipe()
        return (process, readyPipe)
    }

    @Test func terminateAndWaitBrieflyReturnsImmediatelyEvenWhenTheProcessIgnoresSIGTERM() async throws {
        // #0428's reap gate: held closed, the deferred reap's
        // `Task.detached` can't even start `TeardownReaper.reap`, so the
        // child being alive right after `terminateAndWaitBriefly()`
        // returns is a *structural* proof the call didn't wait on the
        // reap — not a timing guess like the `elapsed < .milliseconds(50)`
        // this replaces, which could pass on a fast machine even if the
        // call secretly blocked a little.
        let gate = TestTeardownReapGate()
        defer { gate.open() } // safety net: never leave a parked waiter behind, even if an assertion above fails first
        let graceClock = TestClock()
        let scanner = ProcessGitStatusScanner(teardownWaitBound: 0.2, reapGate: gate, teardownClock: graceClock)
        let (process, readyPipe) = Self.makeStubbornProcess()
        try process.run()
        guard await ChildProcessReadiness.waitForData(on: readyPipe) else {
            Issue.record("child never signaled readiness")
            // No `defer` is registered yet at this point — release the
            // child directly so an early return here can't orphan it.
            await ChildProcessFixture.killAndAwaitExit(process)
            return
        }
        let pid = process.processIdentifier
        defer { await ChildProcessFixture.killAndAwaitExit(process) }
        scanner.addActiveProcess(process)

        scanner.terminateAndWaitBriefly()

        // The gate's closed state is only load-bearing proof if something
        // is actually parked on it — awaiting this confirms a caller has
        // actually reached `waitUntilOpen()`, rather than assuming the
        // detached reap task got there the instant
        // `terminateAndWaitBriefly()` returns.
        guard await gate.waitForParkedWaiter() else {
            Issue.record("waitForParkedWaiter() never reached its threshold")
            // Whether or not the detached reap task actually parked,
            // opening the gate and awaiting it here ensures it finishes
            // before the test returns — the child itself is still this
            // function's own `defer` above to release.
            gate.open()
            await scanner.awaitPendingTeardownReapsForTesting()
            return
        }

        #expect(process.isRunning, "sanity check: the child must still be alive immediately after SIGTERM, or this isn't exercising the ignore-SIGTERM path")
        #expect(graceClock.pendingCount == 0, "no grace period may start while the gate is closed")

        gate.open()

        #expect(await graceClock.waitForSleepers(1), "the deferred reap must start its grace period on the injected clock")
        #expect(process.isRunning, "nothing may SIGKILL the child before the grace period elapses")
        #expect(await graceClock.advance(by: .milliseconds(200)) == 1)

        // The deferred reap must still actually kill it (SIGKILL
        // escalation) — teardown's "verifiably reaps its subprocesses"
        // guarantee must not be weakened by moving the wait off-main.
        await scanner.awaitPendingTeardownReapsForTesting()
        #expect(!process.isRunning, "the deferred reap must SIGKILL a process that ignored SIGTERM")

        // No orphan: confirm the OS has actually reaped the pid, not just
        // that `Process.isRunning` (a Foundation-side flag) flipped. A
        // single check, no poll: `docs/async-test-seams.md` §5 Q3 found
        // (10/10, a standalone experiment mirroring this exact reap loop)
        // that once a `Process.isRunning`-polling reap loop like
        // `TeardownReaper.reap` returns, the child has already been
        // `waitpid`-ed, so `kill(pid, 0)` fails immediately with no extra
        // wait — `awaitPendingTeardownReapsForTesting()` above already
        // awaited that reap.
        #expect(kill(pid, 0) != 0, "pid \(pid) must not still be signalable after reap — orphaned process")
    }

    /// The quit-path variant: `waitForPendingTeardownSynchronously()` must
    /// itself block until the stubborn process is actually reaped (an
    /// acceptable brief block only because the app is quitting) rather than
    /// returning while the child is still alive.
    @Test func waitForPendingTeardownSynchronouslyBlocksUntilAStubbornProcessIsReaped() async throws {
        // A closed gate parks the scanner's own detached reap, so only the
        // synchronous path can start a grace period or send `SIGKILL`.
        let gate = TestTeardownReapGate()
        defer { gate.open() } // safety net: never leave a parked waiter behind
        let graceClock = TestClock()
        let scanner = ProcessGitStatusScanner(teardownWaitBound: 0.1, teardownReapRegistry: PendingTeardownReapRegistry(), reapGate: gate, teardownClock: graceClock)
        let (process, readyPipe) = Self.makeStubbornProcess()
        try process.run()
        guard await ChildProcessReadiness.waitForData(on: readyPipe) else {
            Issue.record("child never signaled readiness")
            await ChildProcessFixture.killAndAwaitExit(process)
            return
        }
        let pid = process.processIdentifier
        defer { await ChildProcessFixture.killAndAwaitExit(process) }
        scanner.addActiveProcess(process)

        scanner.terminateAndWaitBriefly()
        #expect(await gate.waitForParkedWaiter())

        // The main actor blocks in `waitForPendingTeardownSynchronously()`,
        // so the grace period is driven from a detached task.
        let driver = Task.detached {
            guard await graceClock.waitForSleepers(1) else { return false }
            return await graceClock.advance(by: .milliseconds(100)) == 1
        }
        scanner.waitForPendingTeardownSynchronously()

        #expect(!process.isRunning, "waitForPendingTeardownSynchronously() must not return before the process is reaped")
        #expect(kill(pid, 0) != 0, "pid \(pid) must not still be signalable after reap — orphaned process")
        #expect(await driver.value, "the quit path's grace period must run on the injected clock")

        gate.open()
        await scanner.awaitPendingTeardownReapsForTesting()
    }

    // MARK: - #0425: the scanner registers into the shared reap registry too

    /// `waitForPendingTeardownSynchronously()` above only helps a caller
    /// that still holds a reference to this `GitStatusPaneContent`/scanner
    /// — reachable only while the owning pane is still in
    /// `AppStateStore.windows`. #0425's actual gap is a pane, tab, session,
    /// or window closed moments before quit, which has already left that
    /// tree; nothing is left to call `waitForPendingTeardownSynchronously()`
    /// on. This proves `scheduleTeardownReap` also registers with
    /// `PendingTeardownReapRegistry` (injected here, not `.shared`), so
    /// `drainSynchronously()` alone — with no `waitForPendingTeardownSynchronously()`
    /// call at all — still reaps the stubborn process.
    ///
    /// #0440: with the default, always-open `OpenTeardownReapGate`, the
    /// scanner's own detached reap task raced `drainSynchronously()` for the
    /// `SIGKILL` — whichever fired first made the assertion below pass, so
    /// the test proved nothing about the drain's own `SIGKILL`. A closed
    /// `TestTeardownReapGate` parks that detached task before it can reach
    /// `TeardownReaper.reap` at all (confirmed via `waitForParkedWaiter()`,
    /// per `docs/async-test-seams.md` §3 — a closed gate proves nothing
    /// unless something is actually parked on it), so only
    /// `drainSynchronously()` can kill the child here.
    @Test func registryDrainReapsAStubbornProcessWithNoWaitForPendingTeardownCall() async throws {
        let registry = PendingTeardownReapRegistry()
        let gate = TestTeardownReapGate()
        defer { gate.open() } // safety net: never leave a parked waiter behind, even if an assertion above fails first
        let graceClock = TestClock()
        let scanner = ProcessGitStatusScanner(teardownWaitBound: 0.2, teardownReapRegistry: registry, reapGate: gate, teardownClock: graceClock)
        let (process, readyPipe) = Self.makeStubbornProcess()
        try process.run()
        guard await ChildProcessReadiness.waitForData(on: readyPipe) else {
            Issue.record("child never signaled readiness")
            // No `defer` is registered yet at this point — release the
            // child directly so an early return here can't orphan it.
            await ChildProcessFixture.killAndAwaitExit(process)
            return
        }
        let pid = process.processIdentifier
        defer { await ChildProcessFixture.killAndAwaitExit(process) }
        scanner.addActiveProcess(process)

        scanner.terminateAndWaitBriefly()

        // The gate's closed state is only load-bearing proof if something
        // is actually parked on it — see `terminateAndWaitBrieflyReturnsImmediatelyEvenWhenTheProcessIgnoresSIGTERM`.
        guard await gate.waitForParkedWaiter() else {
            Issue.record("waitForParkedWaiter() never reached its threshold")
            // The child itself is released by this function's own
            // `defer { await ChildProcessFixture.killAndAwaitExit(process) }` above —
            // opening the gate and awaiting the scanner's own reap here
            // ensures its detached task (parked or not) finishes before
            // the test returns, so it can't outlive the test.
            gate.open()
            await scanner.awaitPendingTeardownReapsForTesting()
            return
        }

        #expect(process.isRunning, "sanity check: the child must still be alive immediately after SIGTERM, or this isn't exercising the ignore-SIGTERM path")

        // No sleeper registers on `graceClock` unless the scanner passed
        // its clock to `register(…, clock:)`.
        let driver = Task.detached {
            guard await graceClock.waitForSleepers(1) else { return false }
            return await graceClock.advance(by: .milliseconds(200)) == 1
        }
        registry.drainSynchronously()
        #expect(await driver.value, "the registry entry must carry the scanner's teardown clock")

        #expect(!process.isRunning, "drainSynchronously() must reap a process this scanner scheduled, even with no waitForPendingTeardownSynchronously() call")
        // No orphan: confirm the OS has actually reaped the pid, not just
        // that `Process.isRunning` (a Foundation-side flag) flipped. A
        // single check, no poll — `docs/async-test-seams.md` §5 Q3.
        #expect(kill(pid, 0) != 0, "pid \(pid) must not still be signalable after reap — orphaned process")

        // Open the gate and let the scanner's own parked detached task run
        // to completion — it will find the child already gone. This way no
        // task outlives the test.
        gate.open()
        await scanner.awaitPendingTeardownReapsForTesting()
    }

    @Test func terminateIfRunningSignalsEveryOverlappingTrackedProcess() async throws {
        let scanner = ProcessGitStatusScanner()
        let fixture = ChildProcessFixture()
        defer { await fixture.killAndAwaitAll() }
        let processA = Self.makeHeldProcess()
        let processB = Self.makeHeldProcess()
        let exitedA = ChildProcessFixture.exitEvent(of: processA)
        let exitedB = ChildProcessFixture.exitEvent(of: processB)
        try fixture.run(processA)
        try fixture.run(processB)

        scanner.addActiveProcess(processA)
        scanner.addActiveProcess(processB)

        scanner.terminateIfRunning()
        #expect(await exitedA())
        #expect(await exitedB())

        #expect(!processA.isRunning)
        #expect(!processB.isRunning)
        // `cat` has no handler for `SIGTERM`, so a process that exited
        // for any other reason (e.g. a production regression that stopped
        // signaling it, and it merely ran to completion or was never
        // started) must not pass here just because it's no longer running.
        #expect(processA.terminationReason == .uncaughtSignal, "processA must have exited because it was signaled, not for some other reason")
        #expect(processB.terminationReason == .uncaughtSignal, "processB must have exited because it was signaled, not for some other reason")
    }

    /// The root-cause scenario, pinned directly: a scan that finishes and
    /// clears its own slot (`removeActiveProcess`, mirroring `run()`'s own
    /// `defer`) must not clobber a different, still-running scan's entry.
    @Test func aCompletedScansCleanupDoesNotClobberAnotherStillRunningScan() async throws {
        let scanner = ProcessGitStatusScanner()
        let fixture = ChildProcessFixture()
        defer { await fixture.killAndAwaitAll() }
        let processA = Self.makeHeldProcess()
        let processB = Self.makeHeldProcess()
        let exitedB = ChildProcessFixture.exitEvent(of: processB)
        try fixture.run(processA)
        try fixture.run(processB)

        scanner.addActiveProcess(processA)
        scanner.addActiveProcess(processB)

        // Scan A "finishes" and its own `run()` clears only its own entry.
        scanner.removeActiveProcess(processA)

        scanner.terminateIfRunning()
        #expect(await exitedB())

        #expect(!processB.isRunning, "the still-tracked process must still be signaled")
        #expect(processA.isRunning, "the untracked (already-cleared) process must be untouched by terminate calls")
        // As above: confirm processB actually died from the signal, not
        // some other exit path a production regression could substitute.
        #expect(processB.terminationReason == .uncaughtSignal, "processB must have exited because it was signaled, not for some other reason")
    }
}

@MainActor
extension ProcessGitStatusScannerTests {
    nonisolated private static func siblingPath(_ label: String) -> String {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("GitStatusScannerTests-\(label)-\(UUID().uuidString)")
            .path
    }

    nonisolated private static func worktreeEntries(scanning path: String) async -> [GitWorktreeEntry]? {
        guard case .snapshot(let raw) = await ProcessGitStatusScanner().scan(atPath: path),
              let output = raw.worktreeListOutput else { return nil }
        return GitWorktreeListParser.ordered(GitWorktreeListParser.parse(output), currentPath: raw.repositoryToplevel)
    }

    nonisolated private static func resolved(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    @Test nonisolated func aPlainCheckoutListsOnlyItself() async {
        let main = Self.makeRepoWithOneCommit()
        defer { Self.removeTempDirectory(main) }
        let entries = await Self.worktreeEntries(scanning: main)
        #expect(entries?.count == 1)
        #expect(entries?.first?.isCurrent == true)
    }

    @Test nonisolated func twoLinkedWorktreesListMainFirstThenSortedAndMarkCurrent() async {
        let main = Self.makeRepoWithOneCommit()
        let wtB = Self.siblingPath("b")
        let wtA = Self.siblingPath("a")
        defer { [main, wtA, wtB].forEach(Self.removeTempDirectory) }
        Self.runGit(["worktree", "add", "-q", wtB, "-b", "branch-b"], in: main)
        Self.runGit(["worktree", "add", "-q", wtA, "-b", "branch-a"], in: main)

        let fromMain = await Self.worktreeEntries(scanning: main)
        #expect(fromMain?.count == 3)
        #expect(fromMain?.first.map { Self.resolved($0.path) } == Self.resolved(main))
        let linked = fromMain?.dropFirst().map { Self.resolved($0.path) }
        #expect(linked == [Self.resolved(wtA), Self.resolved(wtB)])
        #expect(fromMain?.filter(\.isCurrent).map { Self.resolved($0.path) } == [Self.resolved(main)])

        let subdir = wtA + "/sub"
        try? FileManager.default.createDirectory(atPath: subdir, withIntermediateDirectories: true)
        let fromLinkedSubdir = await Self.worktreeEntries(scanning: subdir)
        #expect(fromLinkedSubdir?.count == 3)
        #expect(fromLinkedSubdir?.filter(\.isCurrent).map { Self.resolved($0.path) } == [Self.resolved(wtA)])
        #expect(fromLinkedSubdir?.first(where: { Self.resolved($0.path) == Self.resolved(wtA) })?.branch == "branch-a")
    }

    @Test nonisolated func detachedAndLockedWorktreeReportsBothWithTheReason() async {
        let main = Self.makeRepoWithOneCommit()
        let wt = Self.siblingPath("locked")
        defer { [main, wt].forEach(Self.removeTempDirectory) }
        Self.runGit(["worktree", "add", "-q", "--detach", wt], in: main)
        Self.runGit(["worktree", "lock", "--reason", "keep me", wt], in: main)

        let entries = await Self.worktreeEntries(scanning: main)
        let entry = entries?.first { Self.resolved($0.path) == Self.resolved(wt) }
        #expect(entry?.isDetached == true)
        #expect(entry?.isLocked == true)
        #expect(entry?.lockReason == "keep me")
        #expect(entry?.headSHA?.isEmpty == false)
    }

    @Test nonisolated func aWorktreeWhoseDirectoryWasRemovedIsPrunableWithAReason() async {
        let main = Self.makeRepoWithOneCommit()
        let wt = Self.siblingPath("gone")
        defer { [main, wt].forEach(Self.removeTempDirectory) }
        Self.runGit(["worktree", "add", "-q", wt, "-b", "gone-branch"], in: main)
        try? FileManager.default.removeItem(atPath: wt)

        let entries = await Self.worktreeEntries(scanning: main)
        let entry = entries?.first { ($0.path as NSString).lastPathComponent == (wt as NSString).lastPathComponent }
        #expect(entry?.isPrunable == true)
        #expect(entry?.pruneReason?.isEmpty == false)
    }

    @Test nonisolated func aWorktreePathContainingASpaceIsListedIntact() async {
        let main = Self.makeRepoWithOneCommit()
        let parent = Self.siblingPath("space dir")
        defer { [main, parent].forEach(Self.removeTempDirectory) }
        try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        let wt = parent + "/my worktree"
        Self.runGit(["worktree", "add", "-q", wt, "-b", "space-branch"], in: main)

        let entries = await Self.worktreeEntries(scanning: main)
        #expect(entries?.contains { Self.resolved($0.path) == Self.resolved(wt) } == true)
    }

    @Test nonisolated func aLinkedWorktreeOfABareRepositoryListsTheBareEntryFirst() async {
        let seed = Self.makeRepoWithOneCommit()
        let bare = Self.siblingPath("bare") + ".git"
        let wt = Self.siblingPath("bare-wt")
        defer { [seed, bare, wt].forEach(Self.removeTempDirectory) }
        Self.runGit(["clone", "-q", "--bare", seed, bare], in: seed)
        Self.runGit(["worktree", "add", "-q", wt, "main"], in: bare)

        let entries = await Self.worktreeEntries(scanning: wt)
        #expect(entries?.count == 2)
        #expect(entries?.first?.isBare == true)
        #expect(entries?.first?.branch == nil)
        #expect(entries?.first?.isCurrent == false)
        #expect(entries?.last?.isCurrent == true)
        #expect(entries?.last?.branch == "main")

        let bareResult = await ProcessGitStatusScanner().scan(atPath: bare)
        #expect(bareResult == .notARepository)
    }
}
