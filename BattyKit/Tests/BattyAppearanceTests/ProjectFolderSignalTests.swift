// ProjectFolderSignalTests.swift

import Foundation
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

@MainActor
final class ProjectFolderSignalTests {
    private let base: URL
    private let fakeHome = "/Users/test"

    init() throws {
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("batty-folder-signal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: base)
    }

    private func make(_ relative: String, files: [String] = [], directories: [String] = []) throws -> String {
        let dir = relative.isEmpty ? base : base.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for name in directories {
            try FileManager.default.createDirectory(at: dir.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        for name in files {
            try Data("x\n".utf8).write(to: dir.appendingPathComponent(name))
        }
        return dir.path
    }

    private func standardized(_ path: String) -> String {
        (path as NSString).standardizingPath
    }

    private func signal(cwd: String, home: String) -> ProjectFolderSignal.Resolution? {
        let resolver = ProjectNameResolver.shared
        return ProjectFolderSignal.resolve(
            cwd: cwd, home: home, ruleID: resolver.resolve(at: cwd, disk: .real).ruleID, resolver: resolver, disk: .real)
    }

    @Test func projectFileFolderResolvesToItself() throws {
        let dir = try make("pkg", files: ["Package.swift"])
        let resolution = try #require(signal(cwd: dir, home: fakeHome))
        #expect(resolution.root == dir)
        #expect(resolution.ruleID == "swift-spm")
        #expect(resolution.gitRoot == nil)
    }

    @Test func gitRootWithoutReadmeCounts() throws {
        let dir = try make("repo", directories: [".git"])
        let resolution = try #require(signal(cwd: dir, home: fakeHome))
        #expect(resolution.root == dir)
        #expect(resolution.gitRoot == standardized(dir))
        #expect(resolution.ruleID == nil)
    }

    @Test func gitFileWorktreeCounts() throws {
        let dir = try make("worktree", files: [".git"])
        let resolution = try #require(signal(cwd: dir, home: fakeHome))
        #expect(resolution.root == dir)
        #expect(resolution.gitRoot == standardized(dir))
    }

    @Test func subfolderResolvesToGitRoot() throws {
        let repo = try make("repo", files: ["Package.swift"], directories: [".git"])
        let cwd = try make("repo/docs/notes")
        let resolution = try #require(signal(cwd: cwd, home: fakeHome))
        #expect(resolution.root == standardized(repo))
        #expect(resolution.gitRoot == standardized(repo))
        #expect(resolution.ruleID == "swift-spm")
    }

    @Test func projectFileInSubfolderKeepsCwdAsRoot() throws {
        let repo = try make("repo", directories: [".git"])
        let cwd = try make("repo/tools", files: ["Cargo.toml"])
        let resolution = try #require(signal(cwd: cwd, home: fakeHome))
        #expect(resolution.root == cwd)
        #expect(resolution.ruleID == "rust")
        #expect(resolution.gitRoot == standardized(repo))
    }

    @Test func plainFolderDoesNotCount() throws {
        let cwd = try make("plain/inner", files: ["notes.txt"])
        #expect(signal(cwd: cwd, home: fakeHome) == nil)
    }

    @Test func walkStopsBeforeHome() throws {
        let home = try make("home", directories: [".git"])
        let cwd = try make("home/projects/notes", files: ["notes.txt"])
        #expect(signal(cwd: cwd, home: home) == nil)
    }

    @Test func homeItselfIsNeverAGitRoot() throws {
        let home = try make("home", directories: [".git"])
        #expect(signal(cwd: home, home: home) == nil)
    }
}
