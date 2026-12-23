// ProjectRemoteCLITests.swift

import ArgumentParser
import BattyXPCCore
import Foundation
import Testing
@testable import batty

/// `project create`/`edit`'s remote options (#0911). Every gated rule takes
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
        try create.options.validateRemote(flags: Self.on, creating: true)
        let edit = try ProjectEditCommand.parse(["A"] + arguments)
        try edit.options.validateRemote(flags: Self.on, creating: false, noRemote: edit.noRemote)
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
        try edit.options.validateRemote(flags: Self.on, creating: false, noRemote: true)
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

    @Test(arguments: [["--remote", "gordon"], ["--remote-root", "~/b"], ["--opens-on", "remote"]])
    func noRemoteWithAnotherRemoteOptionIsAValidationError(other: [String]) throws {
        #expect(throws: (any Error).self) { try ProjectEditCommand.parse(["A", "--no-remote"] + other) }
        let options = try ProjectWriteOptions.parse(other)
        #expect(throws: ValidationError.self) {
            try options.validateRemote(flags: Self.on, creating: false, noRemote: true)
        }
    }

    @Test(arguments: [["--remote-root", "~/b"], ["--opens-on", "remote"]])
    func remoteRootAndOpensOnNeedRemoteOnCreate(other: [String]) throws {
        #expect(throws: (any Error).self) { try ProjectCreateCommand.parse(["--name", "A", "--path", "/tmp"] + other) }
        let options = try ProjectWriteOptions.parse(["--name", "A", "--path", "/tmp"] + other)
        #expect(throws: ValidationError.self) { try options.validateRemote(flags: Self.on, creating: true) }
        let edit = try ProjectEditCommand.parse(["A"] + other)
        try edit.options.validateRemote(flags: Self.on, creating: false)
    }

    @Test func remoteRootMustBeAbsoluteOrTilde() throws {
        for folder in ["Developer/x", "~user/x", "", "  "] {
            let options = try ProjectWriteOptions.parse(["--remote-root", folder])
            #expect(throws: ValidationError.self, "\(folder)") { try options.validateRemote(flags: Self.on, creating: false) }
        }
        for folder in ["~", "~/x", "/srv/x"] {
            let edit = try ProjectEditCommand.parse(["A", "--remote-root", folder])
            try edit.options.validateRemote(flags: Self.on, creating: false)
        }
    }

    @Test func unknownOpensOnIsAValidationError() throws {
        let options = try ProjectWriteOptions.parse(["--opens-on", "elsewhere"])
        #expect(throws: ValidationError.self) { try options.validateRemote(flags: Self.on, creating: false) }
    }

    @Test(arguments: ["", "   "])
    func blankRemoteIsAValidationError(name: String) throws {
        let options = try ProjectWriteOptions.parse(["--remote", name])
        #expect(throws: ValidationError.self) { try options.validateRemote(flags: Self.on, creating: false) }
    }

    @Test func createWithoutPathNeedsARemoteAndItsFolder() {
        #expect(throws: (any Error).self) { try ProjectCreateCommand.parse(["--name", "A", "--remote", "gordon", "--opens-on", "remote"]) }
        #expect(throws: (any Error).self) { try ProjectCreateCommand.parse(["--name", "A"]) }
        #expect(throws: Never.self) { try ProjectCreateCommand.parse(["--name", "A", "--remote", "gordon", "--remote-root", "~/b"]) }
        #expect(throws: Never.self) { try ProjectCreateCommand.parse(["--name", "A", "--remote", "gordon", "--remote-root", "~/b", "--opens-on", "this-mac"]) }
        #expect(throws: Never.self) { try ProjectCreateCommand.parse(["--name", "A", "--remote", "gordon", "--remote-root", "~/b", "--opens-on", "remote"]) }
    }

    @Test func noPathAndPathAreExclusive() throws {
        #expect(throws: (any Error).self) { try ProjectEditCommand.parse(["A", "--no-path", "--path", "/tmp"]) }
        #expect(throws: (any Error).self) { try ProjectCreateCommand.parse(["--name", "A", "--path", "/tmp", "--no-path"]) }
        let edit = try ProjectEditCommand.parse(["A", "--no-path"])
        #expect(edit.noPath)
        let made = try edit.options.request(target: "A", cwd: "/tmp", environment: [:], standardInput: .nullDevice, noPath: edit.noPath)
        #expect(made.clearRoot == true && made.rootPath == nil && !made.hasRemoteFields)
        #expect(ProjectWriteOptions.remoteProperties(edit: true)["no-path"] != nil)
        #expect(ProjectWriteOptions.remoteProperties(edit: false)["no-path"] == nil)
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

    @Test func remoteOptionsListedInHelpInBothVariants() {
        #expect(FeatureFlags.current.listsRemoteCLI, "precondition: this build lists remote")
        for help in [ProjectCreateCommand.helpMessage(), ProjectEditCommand.helpMessage()] {
            #expect(help.contains("--remote") && help.contains("--remote-root") && help.contains("--opens-on"))
        }
        #expect(ProjectEditCommand.helpMessage().contains("--no-remote"))
        #expect(!ProjectCreateCommand.helpMessage().contains("--no-remote"))
        #expect(ProjectCreateCommand.helpMessage(includeHidden: true).contains("--remote-root"))
        #expect(!ProjectCreateCommand.helpMessage(includeHidden: true).contains("--no-remote"))
    }

    @Test func remoteSyntaxRulesSkippedWithFlagOff() throws {
        let options = try ProjectWriteOptions.parse(["--remote-root", "relative/x"])
        try options.validateRemote(flags: Self.off, creating: false, noRemote: true)
        #expect(throws: ValidationError.self) { try options.validateRemote(flags: Self.on, creating: false, noRemote: true) }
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
