// GitRepositoryNameTests.swift

import Foundation
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

struct GitRepositoryNameTests {
    private func config(_ remotes: [(String, String)]) -> String {
        var lines = ["[core]", "\trepositoryformatversion = 0"]
        for (name, url) in remotes {
            lines.append("[remote \"\(name)\"]")
            lines.append("\turl = \(url)")
            lines.append("\tfetch = +refs/heads/*:refs/remotes/\(name)/*")
        }
        return lines.joined(separator: "\n")
    }

    @Test func httpsURLGivesRepositoryName() {
        #expect(GitRepositoryName.parse(config: config([("origin", "https://github.com/owner/widget.git")])) == "widget")
    }

    @Test func credentialsAndHostAreStripped() throws {
        let name = try #require(GitRepositoryName.parse(config: config([("origin", "https://user:tok@host.example/o/repo.git")])))
        #expect(name == "repo")
        #expect(!name.contains("user"))
        #expect(!name.contains("tok"))
        #expect(!name.contains("host"))
    }

    @Test func scpFormGivesRepositoryName() {
        #expect(GitRepositoryName.parse(config: config([("origin", "git@github.com:owner/widget.git")])) == "widget")
    }

    @Test func sshURLWithPortGivesRepositoryName() {
        #expect(GitRepositoryName.parse(config: config([("origin", "ssh://git@host.example:22/owner/widget")])) == "widget")
    }

    @Test func trailingSlashAndDotGitRemoved() {
        #expect(GitRepositoryName.parse(config: config([("origin", "https://host.example/owner/widget.git/")])) == "widget")
        #expect(GitRepositoryName.parse(config: config([("origin", "/Users/test/src/widget/")])) == "widget")
    }

    @Test func originPreferredOverOtherRemotes() {
        let text = config([("upstream", "https://host.example/a/upstream-name.git"), ("origin", "https://host.example/b/origin-name.git")])
        #expect(GitRepositoryName.parse(config: text) == "origin-name")
    }

    @Test func firstRemoteUsedWithoutOrigin() {
        let text = config([("fork", "https://host.example/a/first.git"), ("upstream", "https://host.example/b/second.git")])
        #expect(GitRepositoryName.parse(config: text) == "first")
    }

    @Test func noRemoteGivesNil() {
        #expect(GitRepositoryName.parse(config: config([])) == nil)
        #expect(GitRepositoryName.parse(config: "") == nil)
        #expect(GitRepositoryName.parse(config: config([("origin", "https://user:tok@host.example")])) == nil)
    }

    @Test func gitFileWorktreeGivesNil() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("batty-git-name-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("gitdir: /somewhere/.git/worktrees/x\n".utf8).write(to: dir.appendingPathComponent(".git"))
        #expect(GitRepositoryName.repositoryName(atFolder: dir.path, disk: .real) == nil)
    }

    @Test func readsFromGitDirectory() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("batty-git-name-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let git = dir.appendingPathComponent(".git")
        try FileManager.default.createDirectory(at: git, withIntermediateDirectories: true)
        try Data(config([("origin", "git@host.example:owner/gadget.git")]).utf8).write(to: git.appendingPathComponent("config"))
        #expect(GitRepositoryName.repositoryName(atFolder: dir.path, disk: .real) == "gadget")
    }
}
