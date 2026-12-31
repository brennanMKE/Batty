// AtomicFileWriterTests.swift

import Darwin
import Foundation
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

@MainActor
struct AtomicFileWriterTests {
    private let writer = AtomicFileWriter(fileManager: .default)

    private func link(_ url: URL, to path: String) throws {
        try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: path)
    }

    private func target(_ url: URL) throws -> String {
        try FileManager.default.destinationOfSymbolicLink(atPath: url.path)
    }

    private func text(_ url: URL) throws -> String {
        String(decoding: try Data(contentsOf: url), as: UTF8.self)
    }

    @Test func aSymlinkStaysAndItsFileIsUpdated() throws {
        let f = try ProjectsFolderFixture()
        let real = f.folder.appendingPathComponent("dotfiles-projects.json")
        try ProjectStore(fileURL: real).upsert(f.project("A"))
        try link(f.file, to: real.path)
        let store = f.store()
        #expect(store.projects.count == 1)
        try store.upsert(f.project("B"))
        #expect(try target(f.file) == real.path)
        #expect(ProjectStore(fileURL: real).projects.map(\.name) == ["A", "B"])
        #expect(try f.contents() == ["dotfiles-projects.json", "projects.json"])
    }

    @Test func aNamesFileThatIsASymlinkIsSaved() throws {
        let f = try ProjectsFolderFixture()
        let real = f.folder.appendingPathComponent("names-real.json"), names = f.folder.appendingPathComponent("names.json")
        try Data(#"{"version":2,"entries":[]}"#.utf8).write(to: real)
        try link(names, to: real.path)
        let cache = SessionNameCache(fileURL: names, debounce: .seconds(3600), homeDirectory: "/Users/test")
        cache.record(path: "/Users/test/Developer/Widget", name: "Widget")
        cache.save()
        #expect(try target(names) == real.path)
        #expect(try text(real).contains("Widget"))
        #expect(try f.contents() == ["names-real.json", "names.json"])
    }

    @Test func aRelativeLinkAndAChainAreFollowed() throws {
        let f = try ProjectsFolderFixture()
        let config = f.folder.appendingPathComponent("config"), store = f.folder.appendingPathComponent("store")
        for folder in [config, store] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let real = store.appendingPathComponent("real.json")
        try Data("old".utf8).write(to: real)
        try link(config.appendingPathComponent("second.json"), to: "../store/real.json")
        let first = f.folder.appendingPathComponent("first.json")
        try link(first, to: "config/second.json")

        try writer.write(Data("new".utf8), to: first)
        #expect(try text(real) == "new")
        #expect(try target(first) == "config/second.json")
        #expect(try target(config.appendingPathComponent("second.json")) == "../store/real.json")

        try FileManager.default.removeItem(at: real)
        try writer.write(Data("again".utf8), to: first)
        #expect(try text(real) == "again", "a link whose file is missing gets it back")
    }

    @Test func aLinkLoopThrows() throws {
        let f = try ProjectsFolderFixture()
        let a = f.folder.appendingPathComponent("a.json"), b = f.folder.appendingPathComponent("b.json")
        try link(a, to: "b.json")
        try link(b, to: "a.json")
        #expect(throws: AtomicFileWriterError.tooManyLinks(path: a.path)) { try writer.write(Data("x".utf8), to: a) }
        #expect(try f.contents() == ["a.json", "b.json"])
    }

    @Test func aLinkIntoAMissingFolderThrowsAndCreatesNothing() throws {
        let f = try ProjectsFolderFixture()
        let missing = f.folder.appendingPathComponent("not-mounted")
        try link(f.file, to: missing.appendingPathComponent("projects.json").path)
        #expect(throws: (any Error).self) { try f.store().upsert(f.project("A")) }
        #expect(!FileManager.default.fileExists(atPath: missing.path))
        #expect(try f.contents() == ["projects.json"])
    }

    @Test func aFailedWriteLeavesNoTemporaryFile() throws {
        let f = try ProjectsFolderFixture()
        let names = f.folder.appendingPathComponent("names.json")
        try Data("old".utf8).write(to: names)
        let failing = RecordingFileManager()
        failing.failReplace = true
        let writer = AtomicFileWriter(fileManager: failing)
        #expect(throws: (any Error).self) { try writer.write(Data("new".utf8), to: names) }
        #expect(throws: (any Error).self) { try writer.write(Data("new".utf8), to: names, expecting: .contents(Data("old".utf8))) }
        #expect(try text(names) == "old")
        #expect(try f.contents() == ["names.json"])
    }

    @Test func onlyUnexpectedContentsAreKept() throws {
        let f = try ProjectsFolderFixture()
        let url = f.folder.appendingPathComponent("x.json"), bak = url.appendingPathExtension("bak")
        #expect(try writer.write(Data("1".utf8), to: url, expecting: .contents(nil)) == nil)
        #expect(try writer.write(Data("2".utf8), to: url, expecting: .contents(Data("1".utf8))) == nil)
        #expect(try f.contents() == ["x.json"])
        #expect(try writer.write(Data("3".utf8), to: url, expecting: .contents(Data("1".utf8)))?.path == bak.path)
        #expect(try text(bak) == "2")
        #expect(try writer.write(Data("4".utf8), to: url, expecting: .contents(nil))?.path == bak.path + "-2")
        #expect(try text(url) == "4")
    }

    // MARK: Another process acting between the name check and the rename

    /// With `ENOTSUP` the file system can't rename exclusively, as on exFAT.
    @Test(arguments: [nil, ENOTSUP])
    func aBackupMadeAtTheSameMomentIsNotOverwritten(code: Int32?) throws {
        let f = try ProjectsFolderFixture()
        let url = f.folder.appendingPathComponent("x.json"), bak = url.appendingPathExtension("bak")
        try Data("theirs".utf8).write(to: url)
        let writer = AtomicFileWriter(fileManager: RivalFileManager(writing: "rival", code: code))
        let kept = try writer.write(Data("mine".utf8), to: url, expecting: .contents(Data("seen".utf8)))
        #expect(kept?.path == bak.path + "-2")
        #expect(try text(bak) == "rival")
        #expect(try text(URL(fileURLWithPath: bak.path + "-2")) == "theirs")
        #expect(try text(url) == "mine")
        #expect(try f.contents() == ["x.json", "x.json.bak", "x.json.bak-2"])
    }

    @Test func keepBackupDoesNotOverwriteABackupMadeAtTheSameMoment() throws {
        let f = try ProjectsFolderFixture()
        let url = f.folder.appendingPathComponent("x.json"), bak = url.appendingPathExtension("bak")
        let writer = AtomicFileWriter(fileManager: RivalFileManager(writing: "rival"))
        let kept = try writer.keepBackup(of: Data("damaged".utf8), for: url)
        #expect(try text(bak) == "rival")
        #expect(try text(kept) == "damaged")
        #expect(try f.contents() == ["x.json.bak", "x.json.bak-2"])
    }

    @Test func aProjectsFileCreatedAtTheSameMomentIsKept() throws {
        let f = try ProjectsFolderFixture()
        let rival = RivalFileManager()
        let other = f.store()
        rival.beforeRename = { _ in MainActor.assumeIsolated { try? other.upsert(f.project("Theirs")) } }
        try ProjectStore(fileURL: f.file, fileManager: rival).upsert(f.project("Mine"))
        #expect(f.names == ["Mine"])
        #expect(ProjectStore(fileURL: f.backup()).projects.map(\.name) == ["Theirs"])
        #expect(try f.contents() == ["projects.json", "projects.json.bak"])
    }

    @Test func aBackupOnAnotherDiskIsCopied() throws {
        let f = try ProjectsFolderFixture()
        let url = f.folder.appendingPathComponent("x.json"), bak = url.appendingPathExtension("bak")
        try Data("theirs".utf8).write(to: url)
        let rival = RivalFileManager()
        rival.code = EXDEV
        #expect(try AtomicFileWriter(fileManager: rival).write(Data("mine".utf8), to: url, expecting: .contents(nil)) != nil)
        #expect(try text(bak) == "theirs")
        #expect(try f.contents() == ["x.json", "x.json.bak"])
    }
}
