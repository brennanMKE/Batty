// LocalFoldersTests.swift

import Foundation
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

@MainActor
struct LocalFoldersTests {
    private let held = HeldFolders()
    private let path = "/Users/test/app"

    @Test func anUnchangedFolderIsNotListedAgain() async {
        held.disk.addProject(path, named: "alpha")
        #expect(await held.folders.names(of: path)?.projectName == "alpha")
        #expect(await held.folders.names(of: path)?.projectName == "alpha")
        #expect(held.disk.count(.list, path) == 1)
        #expect(held.disk.count(.read, path + "/package.json") == 1)
    }

    @Test func anEditedProjectFileIsReadAgain() async {
        held.disk.addProject(path, named: "alpha")
        #expect(await held.folders.names(of: path)?.projectName == "alpha")
        // The folder itself keeps its stamp when a file in it is written.
        held.disk.addProject(path, named: "omega")
        #expect(await held.folders.names(of: path)?.projectName == "omega")
    }

    @Test func aNewProjectFileIsFound() async {
        held.disk.addFolder(path, ["notes.txt"])
        let before = await held.folders.names(of: path)
        #expect(before != nil)
        #expect(before?.projectName == nil)
        held.disk.addFolder(path, ["notes.txt"], modified: Date(timeIntervalSince1970: -500))
        held.disk.addProject(path, named: "alpha")
        #expect(await held.folders.names(of: path)?.projectName == "alpha")
    }

    @Test func aFolderChangedInTheLastTwoSecondsIsListedAgain() async {
        held.disk.addFolder(path, ["notes.txt"], modified: Date(timeIntervalSince1970: -1))
        _ = await held.folders.names(of: path)
        _ = await held.folders.names(of: path)
        #expect(held.disk.count(.list, path) == 2)
        await held.clock.advance(by: .seconds(5))
        _ = await held.folders.names(of: path)
        _ = await held.folders.names(of: path)
        #expect(held.disk.count(.list, path) == 3)
    }

    @Test func aFolderReplacedByAnotherIsListedAgain() async {
        held.disk.addProject(path, named: "alpha")
        #expect(await held.folders.names(of: path)?.projectName == "alpha")
        // Same dates; only the inode tells them apart.
        held.disk.addFolder(path, ["notes.txt"])
        #expect(await held.folders.names(of: path)?.projectName == nil)
        #expect(held.disk.count(.list, path) == 2)
    }

    @Test func aLateAnswerIsKept() async {
        defer { held.disk.releaseAll() }
        held.disk.addProject(path, named: "alpha")
        held.disk.hold(path)
        let folders = held.folders
        let asked = Task { [path] in await folders.names(of: path) }
        #expect(await held.disk.started.next() == path)
        #expect(await held.clock.waitForSleepers(2))
        await held.clock.advance(by: .seconds(1))
        #expect(await asked.value == nil)
        #expect(folders.keptNames(of: path) == nil)
        held.disk.releaseAll()
        #expect(await held.returned.next() == path)
        #expect(folders.keptNames(of: path)?.projectName == "alpha")
    }

    @Test func noAnswerKeepsWhatWasKnown() async {
        held.disk.addProject(path, named: "alpha")
        #expect(await held.folders.names(of: path)?.projectName == "alpha")
        held.disk.fail(path, with: ETIMEDOUT)
        #expect(await held.folders.names(of: path) == nil)
        #expect(held.folders.keptNames(of: path)?.projectName == "alpha")
    }

    @Test func aFolderThatIsGoneHasNoNames() async {
        let names = await held.folders.names(of: path)
        #expect(names != nil)
        #expect(names?.projectName == nil)
        #expect(names?.hasProjectSignal == false)
    }

    @Test func aCallerThatKeepsJoinsOneThatDoesNot() async {
        defer { held.disk.releaseAll() }
        held.disk.addFolder(path)
        held.disk.hold(path)
        let folders = held.folders
        let typed = Task { [path] in await folders.presence(of: path, keeping: false) }
        #expect(await held.disk.started.next() == path)
        let needed = Task { [path] in await folders.presence(of: path) }
        #expect(await held.clock.waitForSleepers(3))
        held.disk.releaseAll()
        #expect(await typed.value == .folder)
        #expect(await needed.value == .folder)
        #expect(folders.keptPresence(of: path) == .folder)
        #expect(held.disk.count(.stamp, path) == 1)
    }

    @Test func aFolderInUseIsKeptWhoeverAsked() async {
        held.disk.addFolder(path)
        held.folders.foldersInUse = { [path] in [path] }
        #expect(await held.folders.presence(of: path, keeping: false) == .folder)
        #expect(held.folders.keptPresence(of: path) == .folder)
    }

    @Test func aPipeIsNotOpenedForTheModel() async {
        held.disk.addFile(path + "/README.md", kind: .other)
        let excerpt = await held.folders.readExcerpt(fileName: "README.md", folderPath: path, allowedNames: ["README.md"])
        #expect(excerpt == SessionNameToolSupport.unreadableFileMessage)
    }

    @Test func thePromptListingMarksFolders() async {
        held.disk.addFile(path + "/README.md")
        held.disk.addFile(path + "/src", kind: .folder)
        held.disk.addFile(path + "/.git", kind: .folder)
        let listing = await held.folders.promptListing(of: path)
        #expect(listing == FolderPromptListing(entries: ["README.md", "src"], lines: ["README.md", "src (folder)"]))
        #expect(!held.disk.touchedTheMainThread)
    }
}
