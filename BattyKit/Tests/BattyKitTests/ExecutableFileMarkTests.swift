// ExecutableFileMarkTests.swift

import BattyXPCCore
import Foundation
import Testing

nonisolated struct ExecutableFileMarkTests {
    private let root: URL
    private var app: URL { root.appending(path: "Test.app", directoryHint: .isDirectory) }
    private var file: URL { app.appending(path: "bin/helper", directoryHint: .notDirectory) }

    init() throws {
        root = TestTemporaryDirectory.directory("ExecutableFileMarkTests")
    }

    private func install(_ contents: String) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: file)
    }

    private func moveAway() throws {
        try FileManager.default.moveItem(at: app, to: root.appending(path: "Old.app", directoryHint: .isDirectory))
    }

    @Test func theSameFileIsNotAReplacement() throws {
        try install("1")
        let mark = try #require(ExecutableFileMark(path: file.path))
        #expect(!mark.isReplaced)
        try? FileManager.default.removeItem(at: root)
    }

    @Test func anotherAppInItsPlaceIsAReplacement() throws {
        try install("1")
        let mark = try #require(ExecutableFileMark(path: file.path))
        try moveAway()
        // The same contents: only the file counts.
        try install("1")
        #expect(mark.isReplaced)
        try? FileManager.default.removeItem(at: root)
    }

    @Test func anAppMovedAwayWithNothingInItsPlaceIsNotAReplacement() throws {
        try install("1")
        let mark = try #require(ExecutableFileMark(path: file.path))
        try moveAway()
        #expect(!mark.isReplaced)
        try? FileManager.default.removeItem(at: root)
    }

    @Test func noFileHasNoMark() {
        #expect(ExecutableFileMark(path: file.path) == nil)
        try? FileManager.default.removeItem(at: root)
    }
}
