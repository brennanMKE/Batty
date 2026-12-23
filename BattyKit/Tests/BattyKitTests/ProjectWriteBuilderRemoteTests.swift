// ProjectWriteBuilderRemoteTests.swift

import BattyXPCCore
import Foundation
import Testing
@testable import BattyKit
@testable import batty

/// `ProjectWriteBuilder.applyRemote` (#0911): the CLI's remote fields,
/// applied as the Project Editor applies them.
struct ProjectWriteBuilderRemoteTests {
    private let home = "/Users/u"
    private let gordon = RemoteServerRef(pin: "aa11aa11aa11", name: "gordon")
    private let joe = RemoteServerRef(pin: "bb22bb22bb22", name: "joe")

    private func local(root: String = "/Users/u/src/b") -> Project {
        Project(name: "B", rootPath: root)
    }

    private func remote(folder: String = "/srv/b", opensOn: ProjectOpensOn = .remote) -> Project {
        var project = local()
        project.remote = ProjectRemote(serverKeyHash: "cc33cc33", serverName: "old", rootPath: folder)
        project.opensOn = opensOn
        return project
    }

    private func apply(_ request: ProjectWriteRequest, server: RemoteServerRef? = nil, to project: Project) throws -> Project {
        try ProjectWriteBuilder.applyRemote(request, server: server, to: project, home: home)
    }

    @Test func firstRemoteDefaultsTheFolderFromTheLocalRootTildeRelative() throws {
        let made = try apply(ProjectWriteRequest(remoteServer: "gordon"), server: gordon, to: local())
        #expect(made.remote?.rootPath == "~/src/b")
    }

    @Test func firstRemoteKeepsOpensOnThisMacByDefault() throws {
        let made = try apply(ProjectWriteRequest(remoteServer: "gordon"), server: gordon, to: local())
        #expect(made.opensOn == .thisMac)
        #expect(!made.opensRemotely)
    }

    @Test func changingTheServerKeepsTheFolder() throws {
        let made = try apply(ProjectWriteRequest(remoteServer: "joe"), server: joe, to: remote())
        #expect(made.remote == ProjectRemote(serverKeyHash: joe.pin, serverName: "joe", rootPath: "/srv/b"))
        #expect(made.opensOn == .remote)
    }

    @Test func storesTheFullPinAndPairedNameNotTheTypedText() throws {
        let made = try apply(ProjectWriteRequest(remoteServer: "aa11aa11"), server: gordon, to: local())
        #expect(made.remote?.serverKeyHash == gordon.pin)
        #expect(made.remote?.serverName == "gordon")
    }

    @Test func noRemoteClearsRemoteAndOpensOn() throws {
        let made = try apply(ProjectWriteRequest(clearRemote: true), to: remote())
        #expect(made.remote == nil)
        #expect(made.opensOn == .thisMac)
    }

    @Test func opensOnRemoteWithoutARemoteFails() {
        #expect(throws: ProjectWriteError("opens-on: remote needs --remote; the Project has no remote")) {
            try apply(ProjectWriteRequest(opensOn: "remote"), to: local())
        }
    }

    @Test func unknownOpensOnFails() {
        #expect(throws: ProjectWriteError("opens-on: must be this-mac or remote")) {
            try apply(ProjectWriteRequest(opensOn: "elsewhere"), to: remote())
        }
    }

    @Test func remoteRootWithoutARemoteFails() {
        #expect(throws: ProjectWriteError("remote-root: needs --remote; the Project has no remote")) {
            try apply(ProjectWriteRequest(remoteRoot: "~/b"), to: local())
        }
    }

    @Test func remoteRootAndOpensOnAloneChangeTheStoredRemote() throws {
        let made = try apply(ProjectWriteRequest(remoteRoot: "~/other", opensOn: "this-mac"), to: remote())
        #expect(made.remote?.rootPath == "~/other")
        #expect(made.remote?.serverKeyHash == "cc33cc33")
        #expect(made.opensOn == .thisMac)
    }

    @Test(arguments: ["~/b", "~", "/srv/b"])
    func aRemoteFolderNeverFillsInTheRoot(folder: String) throws {
        let request = ProjectWriteRequest(remoteServer: "gordon", remoteRoot: folder, opensOn: "remote")
        let made = try apply(request, server: gordon, to: local(root: ""))
        #expect(made.rootPath == "")
        #expect(made.remote?.rootPath == folder)
        #expect(made.opensRemotely)
    }

    @Test func createWithPathKeepsIt() throws {
        let request = ProjectWriteRequest(remoteServer: "gordon", remoteRoot: "/srv/b", opensOn: "remote")
        let made = try apply(request, server: gordon, to: local())
        #expect(made.rootPath == "/Users/u/src/b")
    }

    @Test func noRemoteFieldsLeaveAStoredRemoteUnchanged() throws {
        let stored = remote(folder: "/srv/kept", opensOn: .remote)
        let made = try apply(ProjectWriteRequest(color: "red"), to: stored)
        #expect(made == stored)
    }

    /// Neither an empty nor a blank `--path` gets as far as a request that clears or sets the folder.
    @Test(arguments: ["", " "])
    func anEmptyProjectPathIsNotNoPath(path: String) {
        for arguments in [["edit", "B", "--path", path], ["create", "--name", "B", "--path", path],
                          ["create", "--name", "B", "--path", path, "--remote", "gordon", "--remote-root", "/srv/b"]] {
            do {
                _ = try BattyCLI.parseAsRoot(["project"] + arguments)
                Issue.record("accepted \(arguments)")
            } catch {
                #expect(BattyCLI.exitCode(for: error).rawValue == 64)
                #expect(BattyCLI.message(for: error).contains("use --no-path") == (arguments[0] == "edit"))
            }
        }
    }
}
