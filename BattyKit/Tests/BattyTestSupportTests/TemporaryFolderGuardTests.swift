// TemporaryFolderGuardTests.swift

import BattyTestBootstrap
import Foundation
import Testing

/// `BattyTestBootstrap` gives the test process a temporary folder of its own and removes it, so a
/// run leaves nothing in the user's.
@Suite nonisolated struct TemporaryFolderGuardTests {
    private static let marker = "co.sstools.batty.unit-test-run"
    /// No process has this start time: it is one second after 1970 began.
    private static let longAgo: Int64 = 1_000_000

    // MARK: - Where the tests write

    @Test func everyWayToAskGivesTheRunsFolder() async throws {
        let folder = BattyTestFolder()
        #expect(NSTemporaryDirectory() == folder + "/")
        #expect(FileManager.default.temporaryDirectory.path == folder)
        #expect(FileManager().temporaryDirectory.path == folder)
        #expect(TestTemporaryDirectory.runRoot.path == folder)
        #expect(ProcessInfo.processInfo.environment["TMPDIR"] == folder + "/")
        #expect(URL(fileURLWithPath: folder).lastPathComponent.hasPrefix("batty-ut-\(getpid())-"))
    }

    /// A socket's path has room for 103 characters.
    @Test func aSocketFitsInTheRunsFolder() {
        #expect(BattyTestFolder().utf8.count + "/bls-12345678/s.sock".utf8.count <= 103)
    }

    /// The replacements don't reach these, so no source may use them. `confstr` is for
    /// `HostHandoffFile`, which unlinks its file at once.
    @Test func noSourceAsksAnotherWay() throws {
        let package = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var scanned = 0
        var found: [String] = []
        for folder in ["Sources", "Tests"] {
            let files = try #require(FileManager.default.enumerator(at: package.appendingPathComponent(folder), includingPropertiesForKeys: nil))
            for case let file as URL in files where file.pathExtension == "swift" && file.lastPathComponent != "TemporaryFolderGuardTests.swift" {
                scanned += 1
                let source = try String(contentsOf: file, encoding: .utf8)
                for other in ["URL.temporaryDirectory", "_CS_DARWIN_USER_TEMP_DIR"] where source.contains(other) {
                    found.append("\(file.lastPathComponent): \(other)")
                }
            }
        }
        #expect(scanned > 0)
        #expect(found.sorted() == ["HostHandoffFile.swift: _CS_DARWIN_USER_TEMP_DIR"])
    }

    // MARK: - What a killed run left

    @Test func theFolderOfADeadRunIsRemovedWithAllInIt() throws {
        let parent = TestTemporaryDirectory.directory("sweep")
        let outside = TestTemporaryDirectory.directory("sweep-outside")
        try Data("kept".utf8).write(to: outside.appendingPathComponent("file"))
        let dead = try make(BattyTestFolderName(getpid(), Self.longAgo), in: parent)
        let locked = dead.appendingPathComponent("a/locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try Data().write(to: locked.appendingPathComponent("file"))
        try FileManager.default.createSymbolicLink(at: dead.appendingPathComponent("link"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: dead.appendingPathComponent("broken"), withDestinationURL: parent.appendingPathComponent("none"))
        try #require(mkfifo(dead.appendingPathComponent("pipe").path, 0o600) == 0)
        let fixed = dead.appendingPathComponent("fixed").path
        try Data().write(to: URL(fileURLWithPath: fixed))
        try #require(chflags(fixed, UInt32(UF_IMMUTABLE)) == 0)
        try #require(chmod(locked.path, 0) == 0)

        #expect(BattyRemoveFoldersOfDeadRuns(parent.path) == [dead.lastPathComponent])
        #expect(try FileManager.default.contentsOfDirectory(atPath: parent.path) == [])
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path) == ["file"])
    }

    /// Only a folder with this scheme's exact name, its mark and an owner that has ended goes.
    @Test func nothingElseIsRemoved() throws {
        let parent = TestTemporaryDirectory.directory("sweep")
        let files = FileManager.default
        let dead = BattyTestFolderName(getpid(), Self.longAgo)
        let running = URL(fileURLWithPath: BattyTestFolder()).lastPathComponent
        _ = try make(running, in: parent)

        // No mark, another run's mark, and a mark on something that isn't a folder.
        try files.createDirectory(at: parent.appendingPathComponent(dead), withIntermediateDirectories: false)
        let renamed = BattyTestFolderName(getpid(), Self.longAgo + 1)
        try files.moveItem(at: try make(BattyTestFolderName(getpid(), Self.longAgo + 2), in: parent), to: parent.appendingPathComponent(renamed))
        let file = BattyTestFolderName(getpid(), Self.longAgo + 3)
        try Data().write(to: parent.appendingPathComponent(file))
        try mark(parent.appendingPathComponent(file), as: file)
        let link = BattyTestFolderName(getpid(), Self.longAgo + 4)
        let target = TestTemporaryDirectory.directory("sweep-target")
        try mark(target, as: link)
        try files.createSymbolicLink(at: parent.appendingPathComponent(link), withDestinationURL: target)

        for name in [
            "batty-ut-", "batty-ut-1", "batty-ut-1-", "batty-ut-0-f4240", "batty-ut--5-f4240", "batty-ut-1-0", "batty-ut-01-f4240",
            "batty-ut-1-F4240", "batty-ut-1-0xf4240", "batty-ut-1-f4240x", "batty-ut-1-f4240-2", "batty-ut- 1-f4240", "batty-ut-99999999999-f4240",
            "batty-ut-1-ffffffffffffffff", "batty-tests", "batty-uitest-1-f4240", "xbatty-ut-1-f4240", "yard-fixture-1", UUID().uuidString,
        ] {
            _ = try make(name, in: parent)
        }

        let before = try files.contentsOfDirectory(atPath: parent.path).sorted()
        #expect(before.count == 24)
        #expect(BattyRemoveFoldersOfDeadRuns(parent.path) == [])
        #expect(try files.contentsOfDirectory(atPath: parent.path).sorted() == before)
        #expect(files.fileExists(atPath: target.path))
    }

    /// Even if the system's answer about the process were wrong.
    @Test func aLockedFolderIsNotRemoved() throws {
        let parent = TestTemporaryDirectory.directory("sweep")
        let name = BattyTestFolderName(getpid(), Self.longAgo)
        let folder = try make(name, in: parent)
        let lock = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        try #require(lock >= 0)
        try #require(flock(lock, LOCK_EX | LOCK_NB) == 0)
        #expect(BattyRemoveFoldersOfDeadRuns(parent.path) == [])
        #expect(FileManager.default.fileExists(atPath: folder.path))
        // A child that another test starts can share the lock past the close.
        try #require(flock(lock, LOCK_UN) == 0)
        close(lock)
        #expect(BattyRemoveFoldersOfDeadRuns(parent.path) == [name])
    }

    @Test func thisProcessHoldsTheLockOfItsFolder() throws {
        let other = open(BattyTestFolder(), O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        try #require(other >= 0)
        defer { close(other) }
        #expect(flock(other, LOCK_EX | LOCK_NB) != 0)
    }

    @Test func aFileWithAnotherNameElsewhereIsUnchanged() throws {
        let parent = TestTemporaryDirectory.directory("sweep")
        let outside = TestTemporaryDirectory.directory("sweep-outside").appendingPathComponent("file").path
        try Data("kept".utf8).write(to: URL(fileURLWithPath: outside))
        let dead = try make(BattyTestFolderName(getpid(), Self.longAgo), in: parent)
        try #require(link(outside, dead.appendingPathComponent("link").path) == 0)
        try #require(chflags(outside, UInt32(UF_IMMUTABLE)) == 0)
        defer { chflags(outside, 0) }

        #expect(BattyRemoveFoldersOfDeadRuns(parent.path) == [])
        var info = stat()
        try #require(lstat(outside, &info) == 0)
        #expect(info.st_flags & UInt32(UF_IMMUTABLE) != 0)

        try #require(chflags(outside, 0) == 0)
        #expect(BattyRemoveFoldersOfDeadRuns(parent.path) == [dead.lastPathComponent])
        #expect(try String(contentsOfFile: outside, encoding: .utf8) == "kept")
    }

    /// The copy shares the folder's lock, as a child that another test starts meanwhile does.
    @Test func aSweepLeavesNoLockOnAFolderItCouldNotRemove() throws {
        let parent = TestTemporaryDirectory.directory("sweep")
        let outside = TestTemporaryDirectory.directory("sweep-outside").appendingPathComponent("file").path
        try Data("kept".utf8).write(to: URL(fileURLWithPath: outside))
        let name = BattyTestFolderName(getpid(), Self.longAgo)
        let dead = try make(name, in: parent)
        try #require(link(outside, dead.appendingPathComponent("link").path) == 0)
        try #require(chflags(outside, UInt32(UF_IMMUTABLE)) == 0)
        defer { chflags(outside, 0) }

        let all = open(parent.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        try #require(all >= 0)
        defer { close(all) }
        let folder = open(dead.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        try #require(folder >= 0)
        let copy = fcntl(folder, F_DUPFD_CLOEXEC, 0)
        defer { close(copy) }
        #expect(!BattyRemoveFolderOfDeadRun(all, folder, name))
        close(folder)
        try #require(copy >= 0)

        try #require(chflags(outside, 0) == 0)
        #expect(BattyRemoveFoldersOfDeadRuns(parent.path) == [name])
    }

    @Test func aFolderThatCannotBeReadRemovesNothing() {
        #expect(BattyRemoveFoldersOfDeadRuns(BattyTestFolder() + "/none") == [])
    }

    // MARK: - What a run left outside

    /// Slow tier: it depends on macOS's file events, as `FSEventsDirectoryWatcherTests` does.
    @Test(.enabled(if: SlowTests.enabled, "slow: run with ./build.sh unit --full"))
    func theWatchNamesWhatThisProcessLeft() throws {
        let folder = TestTemporaryDirectory.directory("watched").resolvingSymlinksInPath().path
        let path = try #require(realpath(folder, nil).map { pointer in defer { free(pointer) }; return String(cString: pointer) })
        try FileManager.default.createDirectory(atPath: path + "/own", withIntermediateDirectories: false)
        let watch = BattyFolderWatch(folders: [path], own: path + "/own")
        try FileManager.default.createDirectory(atPath: path + "/left/inner", withIntermediateDirectories: true)
        try Data().write(to: URL(fileURLWithPath: path + "/file"), options: .atomic)
        try Data().write(to: URL(fileURLWithPath: path + "/gone"))
        try FileManager.default.removeItem(atPath: path + "/gone")
        try Data().write(to: URL(fileURLWithPath: path + "/own/file"))
        // macOS keeps these two folders, but not what is in them.
        try FileManager.default.createDirectory(atPath: path + "/TemporaryItems/item", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: path + "/com.apple.test", withIntermediateDirectories: false)
        #expect(watch.stop() == [path + "/TemporaryItems/item", path + "/file", path + "/left"])
        #expect(watch.stop() == [])
    }

    private func make(_ name: String, in parent: URL) throws -> URL {
        let folder = parent.appendingPathComponent(name, isDirectory: true)
        try #require(BattyMakeTestFolder(folder.path))
        return folder
    }

    private func mark(_ item: URL, as name: String) throws {
        try #require(setxattr(item.path, Self.marker, name, name.utf8.count, 0, XATTR_NOFOLLOW) == 0)
    }
}
