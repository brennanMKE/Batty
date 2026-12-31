// ProjectNameResolverTests.swift

import Foundation
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

struct ProjectNameResolverTests {
    private static let fixturesURL: URL = {
        Bundle.module.url(forResource: "Fixtures", withExtension: nil)
            ?? Bundle.module.bundleURL.appendingPathComponent("Fixtures")
    }()

    private static let resolver = ProjectNameResolver.Resolver(rules: ProjectNameRules.bundled)

    private static func fixtureDir(_ name: String) -> String {
        fixturesURL.appendingPathComponent("projects/\(name)").path
    }

    @Test func nodeFixtureResolvesPackageName() {
        #expect(Self.resolver.resolve(at: Self.fixtureDir("node"), disk: .real).projectName == "test-node-project")
    }

    @Test func rustFixtureResolvesCargoName() {
        #expect(Self.resolver.resolve(at: Self.fixtureDir("rust"), disk: .real).projectName == "test-rust-project")
    }

    @Test func swiftSPMFixtureResolvesPackageName() {
        #expect(Self.resolver.resolve(at: Self.fixtureDir("swift-spm"), disk: .real).projectName == "TestSwiftPkg")
    }

    @Test func swiftXcodeFixtureResolvesBasename() {
        #expect(Self.resolver.resolve(at: Self.fixtureDir("swift-xcode"), disk: .real).projectName == "MyApp")
    }

    @Test func goFixtureResolvesLastModulePathSegment() {
        #expect(Self.resolver.resolve(at: Self.fixtureDir("go"), disk: .real).projectName == "test-go-project")
    }

    @Test func pythonFixtureResolvesProjectName() {
        #expect(Self.resolver.resolve(at: Self.fixtureDir("python"), disk: .real).projectName == "test-python-project")
    }

    @Test func reportsMatchedRuleID() {
        #expect(Self.resolver.resolve(at: Self.fixtureDir("swift-spm"), disk: .real).ruleID == "swift-spm")
        #expect(Self.resolver.resolve(at: Self.fixtureDir("node"), disk: .real).ruleID == "node")
    }

    @Test func matchedRuleIDNilForPlainFolder() {
        #expect(Self.resolver.resolve(at: Self.fixtureDir("no-manifest"), disk: .real).ruleID == nil)
        #expect(Self.resolver.resolve(at: "/path/that/does/not/exist", disk: .real).ruleID == nil)
    }

    @Test func noManifestReturnsNil() {
        #expect(Self.resolver.resolve(at: Self.fixtureDir("no-manifest"), disk: .real).projectName == nil)
    }

    @Test func missingDirectoryReturnsNilWithoutCrashing() {
        #expect(Self.resolver.resolve(at: "/path/that/does/not/exist", disk: .real).projectName == nil)
    }

    @Test func emptyPathReturnsNil() {
        #expect(Self.resolver.resolve(at: "", disk: .real).projectName == nil)
    }

    @Test func bundledRulesLoadFromResource() {
        let rules = ProjectNameRules.bundled
        #expect(!rules.rules.isEmpty)
        #expect(!rules.priority.isEmpty)
        let ids = Set(rules.rules.map(\.id))
        #expect(ids.contains("swift-spm"))
        #expect(ids.contains("rust"))
        #expect(ids.contains("node"))
    }

    // MARK: - One listing, and nothing that could wait or be huge

    @Test func oneListingAnswersNameRuleAndGit() {
        let held = HeldFolderDisk()
        held.addProject("/p", named: "widget")
        held.addFile("/p/README.md")
        held.addFile("/p/.git", kind: .folder)
        let names = Self.resolver.resolve(at: "/p", disk: held.disk)
        #expect(names.projectName == "widget")
        #expect(names.ruleID == "node")
        #expect(names.isGitWithReadme)
        #expect(held.count(.list, "/p") == 1)
    }

    @Test func aFileOverTheLimitIsNotRead() {
        let held = HeldFolderDisk()
        held.addFile("/p/package.json", #"{"name": "huge"}"#, size: Int64(ProjectNameResolver.fileLimit) + 1)
        held.addFile("/q/package.json", #"{"name": "large"}"#, size: Int64(ProjectNameResolver.fileLimit))
        let names = Self.resolver.resolve(at: "/p", disk: held.disk)
        #expect(names.projectName == nil)
        #expect(names.ruleID == "node")
        #expect(held.count(.read, "/p/package.json") == 0)
        #expect(Self.resolver.resolve(at: "/q", disk: held.disk).projectName == "large")
    }

    @Test func aFIFOIsNotOpened() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("batty-fifo-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try #require(mkfifo(dir.appendingPathComponent("package.json").path, 0o600) == 0)
        // Opening it would wait for a writer that never comes.
        let names = Self.resolver.resolve(at: dir.path, disk: .real)
        #expect(names.projectName == nil)
        #expect(names.ruleID == "node")
    }

    @Test func wildcardsMatchPrefixAndSuffix() throws {
        let json = """
            {"priority": ["both"], "rules": [
              {"id": "both", "label": "Both", "detect": ["ab*ba"], "extract": {"kind": "directory-basename-of-match"}}
            ]}
            """
        let rules = try JSONDecoder().decode(ProjectNameRules.self, from: Data(json.utf8))
        let resolver = ProjectNameResolver.Resolver(rules: rules)
        #expect(resolver.matchedRuleID(entries: ["ab-x-ba"]) == "both")
        #expect(resolver.matchedRuleID(entries: ["abba"]) == "both")
        // The prefix and the suffix may not share a letter.
        #expect(resolver.matchedRuleID(entries: ["aba"]) == nil)
        #expect(resolver.matchedRuleID(entries: ["ab-x", "x-ba"]) == nil)
    }
}
