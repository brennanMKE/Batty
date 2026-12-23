// ProjectPickerFolderTests.swift

import Foundation
import Testing
@testable import BattyKit

/// The Open Project picker's cards never look at a disk (#1109).
@MainActor
struct ProjectPickerFolderTests {
    private let held = HeldFolders()

    private func project(_ name: String, root: String, remote: ProjectRemote? = nil) -> Project {
        Project(name: name, rootPath: root, remote: remote, opensOn: remote == nil ? .thisMac : .remote)
    }

    private func model(_ projects: [Project], missing: Set<String> = [], servers: [RemoteServerRef]? = nil) -> ProjectPickerModel {
        ProjectPickerModel(projects: projects, openProjectIDs: [], homeDirectory: "/Users/test", missingRoots: missing, remoteServers: servers)
    }

    @Test func cardsReadNoDisk() async {
        held.disk.addFolder("/a")
        let model = model([project("Alpha", root: "/a"), project("Beta", root: "/b")])
        let roots = ProjectPickerRoots(model.rootsOnThisMac, folders: held.folders)
        #expect(roots.missing.isEmpty)
        #expect(held.disk.calls.isEmpty)
        await roots.ask(for: model.rootsOnThisMac)
        #expect(roots.missing == ["/b"])
        #expect(!held.disk.touchedTheMainThread)
        // The next sheet starts with the answers.
        #expect(ProjectPickerRoots(model.rootsOnThisMac, folders: held.folders).missing == ["/b"])
        let cards = model.refreshed(projects: [project("Alpha", root: "/a"), project("Beta", root: "/b")], openProjectIDs: [], missingRoots: roots.missing).cards
        #expect(cards.first { $0.name == "Alpha" }?.rootIsMissing == false)
        #expect(cards.first { $0.name == "Beta" }?.rootIsMissing == true)
    }

    @Test func aHeldRootDoesNotDelayAnotherCard() async {
        defer { held.disk.releaseAll() }
        held.disk.hold("/a")
        let roots = ProjectPickerRoots(["/a", "/b"], folders: held.folders)
        let asked = Task { await roots.ask(for: ["/a", "/b"]) }
        #expect(await held.disk.started.next() == "/a")
        #expect(await held.returned.next() == "/b")
        // A second question answers after the card's own has been handled.
        _ = await held.folders.presence(of: "/b")
        #expect(roots.missing == ["/b"])
        held.disk.releaseAll()
        await asked.value
        #expect(roots.missing == ["/a", "/b"])
    }

    @Test func noAnswerShowsThePath() async {
        held.disk.fail("/a", with: ETIMEDOUT)
        let roots = ProjectPickerRoots(["/a"], folders: held.folders)
        await roots.ask(for: ["/a"])
        #expect(roots.missing.isEmpty)
        let card = model([project("Alpha", root: "/a")], missing: roots.missing).cards[0]
        #expect(!card.rootIsMissing && card.displayPath == "/a")
    }

    @Test func aProjectOnAServerIsNotAskedFor() {
        let remote = ProjectRemote(serverKeyHash: "aa11", serverName: "gordon", rootPath: "~/app")
        let projects = [project("Here", root: "/a"), project("Away", root: "/b", remote: remote)]
        #expect(model(projects, servers: []).rootsOnThisMac == ["/a"])
        // With Remote Terminals off it opens here.
        #expect(model(projects).rootsOnThisMac == ["/a", "/b"])
    }

    @Test func aProjectAddedWhileOpenIsAskedForOnce() async {
        held.disk.addFolder("/a")
        held.disk.addFolder("/b")
        let roots = ProjectPickerRoots(["/a"], folders: held.folders)
        await roots.ask(for: ["/a"])
        await roots.ask(for: ["/a", "/b"])
        await roots.ask(for: ["/a", "/b"])
        #expect(held.disk.count(.stamp, "/a") == 1)
        #expect(held.disk.count(.stamp, "/b") == 1)
    }
}
