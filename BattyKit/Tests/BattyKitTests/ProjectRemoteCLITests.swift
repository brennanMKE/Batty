// ProjectRemoteCLITests.swift

import ArgumentParser
import BattyXPCCore
import Foundation
import Testing
@testable import batty

/// `project create`/`edit`'s older remote options (#0911), which no help or
/// list names since #1349, but which are still read. Every gated rule takes
/// `flags:`. `FeatureFlags.current` lists remote in both variants (#0838), so
/// a command's own `parse` already validates with it on; tests of a rule
/// under explicit flags parse `ProjectWriteOptions` alone, which has no
/// `validate()`.
nonisolated struct ProjectRemoteCLITests {
    static let on = FeatureFlags(sharedProjectImages: true, remoteTerminals: true)
    static let off = FeatureFlags(sharedProjectImages: true)

    private func request(_ options: ProjectWriteOptions, target: String? = nil, noRemote: Bool = false) throws -> ProjectWriteRequest {
        try options.request(target: target, cwd: "/tmp", environment: [:], standardInput: .nullDevice, noRemote: noRemote)
    }

    @Test func remoteOptionsParseOnCreateAndEdit() throws {
        let arguments = ["--remote", "gordon", "--remote-root", "~/Developer/Batty", "--opens-on", "remote"]
        let create = try ProjectCreateCommand.parse(["--name", "A"] + arguments)
        try create.options.validateRemote(flags: Self.on)
        let edit = try ProjectEditCommand.parse(["A"] + arguments)
        try edit.options.validateRemote(flags: Self.on)
        for made in [try request(create.options), try request(edit.options, target: "A")] {
            #expect(made.remoteServer == "gordon")
            #expect(made.remoteRoot == "~/Developer/Batty")
            #expect(made.opensOn == "remote")
        }
    }

    @Test func opensOnThisMacParses() throws {
        let edit = try ProjectEditCommand.parse(["A", "--opens-on", "this-mac"])
        #expect(try request(edit.options, target: "A").opensOn == "this-mac")
    }

    @Test func noRemoteParsesOnEditToNone() throws {
        let edit = try ProjectEditCommand.parse(["A", "--no-remote"])
        #expect(edit.noRemote)
        try edit.options.validateRemote(flags: Self.on)
        let made = try request(edit.options, target: "A", noRemote: edit.noRemote)
        #expect(made.clearRemote == true && made.remoteServer == nil)
        #expect(made.remoteRoot == nil && made.opensOn == nil)
    }

    @Test func requestWithoutRemoteOptionsHasNoRemoteFields() throws {
        let edit = try ProjectEditCommand.parse(["A", "--color", "red"])
        #expect(!(try request(edit.options, target: "A")).hasRemoteFields)
    }

    @Test func noRemoteOnCreateIsAValidationError() {
        #expect(throws: (any Error).self) { try ProjectCreateCommand.parse(["--name", "A", "--path", "/tmp", "--no-remote"]) }
    }

    /// They save nothing, so none is an error, whatever it says and with any other.
    @Test(arguments: [["--no-remote", "--remote", "gordon"], ["--no-remote", "--remote-root", "~/b"], ["--no-remote", "--opens-on", "remote"],
                      ["--opens-on", "elsewhere"], ["--remote", "  "], ["--remote-root", "Developer/x"]])
    func whatIsIgnoredIsNeverAnError(arguments: [String]) throws {
        let edit = try ProjectEditCommand.parse(["A"] + arguments)
        #expect(try request(edit.options, target: "A", noRemote: edit.noRemote).hasRemoteFields)
    }

    @Test func remoteRootMustBeAbsoluteOrTilde() throws {
        for folder in ["Developer/x", "~user/x", "", "  "] {
            let options = try ProjectWriteOptions.parse(["--remote-root", folder])
            #expect(throws: ValidationError.self, "\(folder)") { try options.validateRemote(flags: Self.on) }
        }
        for given in [["~"], ["~/x"], ["/srv/x"], ["Developer/x", "--path", "/tmp"]] {
            try ProjectWriteOptions.parse(["--remote-root"] + given).validateRemote(flags: Self.on)
        }
    }

    /// The old options save nothing, so none needs another.
    @Test func createNeedsAFolderHereOrOneAsAServerHasIt() {
        for arguments in [[], ["--remote", "gordon"], ["--opens-on", "remote"], ["--remote", "gordon", "--opens-on", "remote"]] {
            do {
                _ = try ProjectCreateCommand.parse(["--name", "A"] + arguments)
                Issue.record("accepted \(arguments)")
            } catch {
                #expect(ProjectCreateCommand.message(for: error) == "--name and --path are required unless --from-session", "\(arguments)")
            }
            #expect(throws: Never.self, "\(arguments)") { try ProjectCreateCommand.parse(["--name", "A", "--path", "/tmp"] + arguments) }
            #expect(throws: Never.self, "\(arguments)") { try ProjectCreateCommand.parse(["--name", "A", "--remote-root", "~/b"] + arguments) }
        }
    }

    @Test func noPathAndPathAreExclusive() throws {
        #expect(throws: (any Error).self) { try ProjectEditCommand.parse(["A", "--no-path", "--path", "/tmp"]) }
        #expect(throws: (any Error).self) { try ProjectCreateCommand.parse(["--name", "A", "--path", "/tmp", "--no-path"]) }
        let edit = try ProjectEditCommand.parse(["A", "--no-path"])
        #expect(edit.noPath)
        let made = try edit.options.request(target: "A", cwd: "/tmp", environment: [:], standardInput: .nullDevice, noPath: edit.noPath)
        #expect(made.clearRoot == true && made.rootPath == nil && !made.hasRemoteFields)
    }

    @Test func anOlderAppThatIgnoresNoPathIsReported() throws {
        func reply(_ root: String) -> ProjectWriteReply {
            ProjectWriteReply(id: UUID(), name: "A", rootPath: root, paneCount: 1, tabCount: 1, created: false, warnings: [], appliesOnNextOpen: [])
        }
        let request = ProjectWriteRequest(target: "A", clearRoot: true)
        #expect(ProjectWriteOptions.ignoredNoPathError(request: request, reply: reply("/tmp")) == "this Batty ignored --no-path; update Batty")
        #expect(ProjectWriteOptions.ignoredNoPathError(request: request, reply: reply("")) == nil)
        #expect(ProjectWriteOptions.ignoredNoPathError(request: ProjectWriteRequest(target: "A"), reply: reply("/tmp")) == nil)
        #expect(!String(decoding: try JSONEncoder().encode(ProjectWriteRequest(target: "A")), as: UTF8.self).contains("clearRoot"))
    }

    @Test(arguments: ["--remote", "--remote-root", "--opens-on", "--no-remote"])
    func remoteOptionsRefusedWithFlagOff(option: String) {
        #expect(ProjectWriteOptions.remoteOptionsError(used: [option], flags: Self.off) == "\(option) isn't available in this build")
        #expect(ProjectWriteOptions.remoteOptionsError(used: [option], flags: Self.on) == nil)
        #expect(ProjectWriteOptions.remoteOptionsError(used: [], flags: Self.off) == nil)
    }

    @Test func refusalNamesTheFirstOptionGiven() throws {
        let edit = try ProjectEditCommand.parse(["A", "--opens-on", "remote", "--remote-root", "~/b"])
        #expect(edit.options.remoteOptionsUsed(noRemote: edit.noRemote) == ["--remote-root", "--opens-on"])
        #expect(ProjectWriteOptions.remoteOptionsError(used: edit.options.remoteOptionsUsed(), flags: Self.off) == "--remote-root isn't available in this build")
    }

    @Test func noHelpNamesTheOlderOptions() {
        #expect(FeatureFlags.current.listsRemoteCLI, "precondition: this build lists remote")
        for help in [ProjectCreateCommand.helpMessage(columns: 200), ProjectEditCommand.helpMessage(columns: 200)] {
            #expect(help.contains("--path <path>") && help.contains("--on <on>"))
            for option in ["--remote", "--opens-on", "--no-remote", "--no-path"] { #expect(!help.contains(option), "\(option)") }
        }
        #expect(ProjectEditCommand.helpMessage(includeHidden: true).contains("--remote-root"), "they are still read")
    }

    @Test func remoteSyntaxRulesSkippedWithFlagOff() throws {
        let options = try ProjectWriteOptions.parse(["--remote-root", "relative/x"])
        try options.validateRemote(flags: Self.off)
        #expect(throws: ValidationError.self) { try options.validateRemote(flags: Self.on) }
    }

    @Test func olderAppIgnoringRemoteIsAnError() {
        let reply = ProjectWriteReply(id: UUID(), name: "A", rootPath: "/tmp", paneCount: 1, tabCount: 1, created: true, warnings: [], appliesOnNextOpen: [])
        #expect(ProjectWriteOptions.ignoredRemoteError(request: ProjectWriteRequest(remoteServer: "gordon"), reply: reply) == "this Batty ignored --remote; update Batty")
        #expect(ProjectWriteOptions.ignoredRemoteError(request: ProjectWriteRequest(remoteRoot: "~/b"), reply: reply) == "this Batty ignored --remote-root; update Batty")
        #expect(ProjectWriteOptions.ignoredRemoteError(request: ProjectWriteRequest(opensOn: "remote"), reply: reply) == "this Batty ignored --opens-on; update Batty")
        #expect(ProjectWriteOptions.ignoredRemoteError(request: ProjectWriteRequest(clearRemote: true), reply: reply) == "this Batty ignored --no-remote; update Batty")
        #expect(ProjectWriteOptions.ignoredRemoteError(request: ProjectWriteRequest(remoteRoot: "~/b", opensOn: "remote"), reply: reply) == "this Batty ignored --remote-root; update Batty")
        #expect(ProjectWriteOptions.ignoredRemoteError(request: ProjectWriteRequest(color: "red"), reply: reply) == nil)
        let cleared = ProjectWriteReply(id: UUID(), name: "A", rootPath: "/tmp", paneCount: 1, tabCount: 1, created: false, warnings: [], appliesOnNextOpen: [], opensOn: "this-mac")
        #expect(ProjectWriteOptions.ignoredRemoteError(request: ProjectWriteRequest(clearRemote: true), reply: cleared) == nil)
        let answered = ProjectWriteReply(id: UUID(), name: "A", rootPath: "/tmp", paneCount: 1, tabCount: 1, created: true, warnings: [], appliesOnNextOpen: [],
                                         remote: ProjectRemotePayload(server: "gordon", pin: "aa11", rootPath: "~"), opensOn: "this-mac")
        #expect(ProjectWriteOptions.ignoredRemoteError(request: ProjectWriteRequest(remoteServer: "gordon"), reply: answered) == nil)
    }

    /// The same cases as `ProjectValidatorTests`' remote-folder tests.
    @Test func remoteRootShape() {
        for folder in ["~", "~/x", "/srv", " ~/x "] { #expect(ProjectWriteOptions.isRemoteRootShape(folder), "\(folder)") }
        for folder in ["x", "~u/x", "./x", ""] { #expect(!ProjectWriteOptions.isRemoteRootShape(folder), "\(folder)") }
    }

    @Test func prodRequestEncodingIsUnchanged() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let text = String(decoding: try encoder.encode(ProjectWriteRequest(name: "A", rootPath: "/tmp")), as: UTF8.self)
        #expect(!text.contains("remote") && !text.contains("opensOn"))
    }
}
