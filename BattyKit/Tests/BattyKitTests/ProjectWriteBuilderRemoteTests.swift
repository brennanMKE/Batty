// ProjectWriteBuilderRemoteTests.swift

import BattyXPCCore
import Foundation
import Testing
@testable import BattyKit
@testable import batty

/// The CLI's options for a server (#0911, #1349): a Project stores none of
/// them, and `--remote-root` can stand for the folder of a new one.
struct ProjectWriteBuilderRemoteTests {
    private let home = "/Users/u"

    private func root(_ request: ProjectWriteRequest, serverHome: String? = nil) -> String? {
        ProjectWriteBuilder.takingServerFolder(request, serverHome: serverHome, home: home).rootPath
    }

    @Test func aServersFolderBecomesTheFolderOfANewProject() {
        #expect(root(ProjectWriteRequest(remoteRoot: "~/src/b")) == "/Users/u/src/b")
        #expect(root(ProjectWriteRequest(remoteRoot: "~")) == "/Users/u")
        #expect(root(ProjectWriteRequest(remoteRoot: "/srv/b")) == "/srv/b")
        #expect(root(ProjectWriteRequest(remoteRoot: "/home/ann/src/b"), serverHome: "/home/ann") == "/Users/u/src/b")
    }

    @Test func aGivenPathWins() {
        #expect(root(ProjectWriteRequest(rootPath: "/Users/u/mine", remoteRoot: "/srv/b")) == "/Users/u/mine")
    }

    @Test(arguments: ["src/b", "", "~ann/b"])
    func aFolderWithoutAPlaceIsNotTaken(folder: String) {
        #expect(root(ProjectWriteRequest(remoteRoot: folder)) == nil)
    }

    /// Each option × create and edit: whether it is said that nothing is saved of it.
    @Test func everyOptionThatSavesNothingSaysSo() {
        let table: [(request: ProjectWriteRequest, create: Bool, edit: Bool)] = [
            (ProjectWriteRequest(rootPath: "/a"), false, false),
            (ProjectWriteRequest(remoteServer: "gordon"), true, true),
            (ProjectWriteRequest(clearRemote: true), true, true),
            (ProjectWriteRequest(opensOn: "remote"), true, true),
            (ProjectWriteRequest(opensOn: "this-mac"), true, true),
            (ProjectWriteRequest(remoteRoot: "~/b"), false, true),
            (ProjectWriteRequest(rootPath: "/a", remoteRoot: "~/b"), true, true),
        ]
        for row in table {
            #expect(ProjectWriteBuilder.ignoresPlace(row.request, creating: true) == row.create, "\(row)")
            #expect(ProjectWriteBuilder.ignoresPlace(row.request, creating: false) == row.edit, "\(row)")
        }
    }

    @Test @MainActor func aProjectAlwaysHasAFolder() {
        #expect(throws: ProjectWriteError("path: a Project needs a folder; give another one with --path")) {
            try ProjectWriteBuilder.apply(ProjectWriteRequest(clearRoot: true), to: Project(name: "B", rootPath: "/Users/u/b"), imagePath: nil)
        }
    }

    /// Neither an empty nor a blank `--path` gets as far as a request that sets the folder.
    @Test(arguments: ["", " "])
    func anEmptyProjectPathIsRefused(path: String) {
        for arguments in [["edit", "B", "--path", path], ["create", "--name", "B", "--path", path],
                          ["create", "--name", "B", "--path", path, "--remote", "gordon", "--remote-root", "/srv/b"]] {
            do {
                _ = try BattyCLI.parseAsRoot(["project"] + arguments)
                Issue.record("accepted \(arguments)")
            } catch {
                #expect(BattyCLI.exitCode(for: error).rawValue == 64)
                #expect(!BattyCLI.message(for: error).contains("--no-path"))
            }
        }
    }
}
