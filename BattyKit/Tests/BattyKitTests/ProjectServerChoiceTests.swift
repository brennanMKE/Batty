// ProjectServerChoiceTests.swift

@testable import BattyKit
import Foundation
import Testing

@MainActor
struct ProjectServerChoiceTests {
    let a = RemoteServerRef(pin: "aa", name: "alpha")
    let b = RemoteServerRef(pin: "bb", name: "bravo")
    let c = RemoteServerRef(pin: "cc", name: "charlie")
    let home = "/Users/me"

    @Test func noCreatableServerIsUnavailable() {
        #expect(ProjectServerChoice.choose(creatable: [], projectPin: "aa", defaultPin: "aa", lastUsedPin: nil) == .unavailable)
    }

    @Test func oneCreatableServerOpensAtOnce() {
        #expect(ProjectServerChoice.choose(creatable: [b], projectPin: nil, defaultPin: nil, lastUsedPin: nil) == .open(b))
    }

    @Test func oneCreatableAmongDeniedOpensAtOnce() {
        let creatable = RemoteTerminalsMenu.createServers([a, b], denied: ["aa"])
        #expect(ProjectServerChoice.choose(creatable: creatable, projectPin: "aa", defaultPin: "aa", lastUsedPin: nil) == .open(b))
    }

    @Test func severalServersChooseInMenuOrderWithTheDefaultPreselected() {
        #expect(ProjectServerChoice.choose(creatable: [a, b, c], projectPin: nil, defaultPin: "cc", lastUsedPin: "bb")
            == .choose([c, b, a], preselectedPin: "cc"))
    }

    @Test func projectServerIsPreselectedAheadOfTheDefault() {
        #expect(ProjectServerChoice.choose(creatable: [a, b, c], projectPin: "bb", defaultPin: "cc", lastUsedPin: nil)
            == .choose([c, a, b], preselectedPin: "bb"))
    }

    @Test func deniedProjectServerFallsBackToTheDefault() {
        #expect(ProjectServerChoice.choose(creatable: [a, c], projectPin: "bb", defaultPin: "cc", lastUsedPin: nil)
            == .choose([c, a], preselectedPin: "cc"))
    }

    @Test func lastUsedIsPreselectedWithoutADefault() {
        #expect(ProjectServerChoice.choose(creatable: [a, b, c], projectPin: nil, defaultPin: nil, lastUsedPin: "bb")
            == .choose([b, a, c], preselectedPin: "bb"))
    }

    @Test func menuServersPutTheProjectServerFirst() {
        #expect(ProjectServerChoice.menuServers(creatable: [a, b, c], projectPin: "cc", defaultPin: "bb", lastUsedPin: nil) == [c, b, a])
        #expect(ProjectServerChoice.menuServers(creatable: [a, b], projectPin: "zz", defaultPin: "bb", lastUsedPin: nil) == [b, a])
    }

    @Test func remoteOnTheProjectsOwnServerKeepsItsSavedFolder() {
        let project = Project(name: "P", rootPath: "/Users/me/Developer/P",
                              remote: ProjectRemote(serverKeyHash: "bb", serverName: "old name", rootPath: "~/src/P"))
        #expect(ProjectServerChoice.remote(for: project, on: b, home: home)
            == ProjectRemote(serverKeyHash: "bb", serverName: "bravo", rootPath: "~/src/P"))
    }

    @Test func remoteOnAnotherServerWritesTheRootTildeRelative() {
        let project = Project(name: "P", rootPath: "/Users/me/Developer/P",
                              remote: ProjectRemote(serverKeyHash: "bb", serverName: "bravo", rootPath: "~/src/P"))
        #expect(ProjectServerChoice.remote(for: project, on: a, home: home)
            == ProjectRemote(serverKeyHash: "aa", serverName: "alpha", rootPath: "~/Developer/P"))
    }

    @Test func remoteForARootOutsideHomeIsAbsolute() {
        let project = Project(name: "P", rootPath: "/opt/work/P")
        #expect(ProjectServerChoice.remote(for: project, on: a, home: home).rootPath == "/opt/work/P")
    }

    @Test func anotherServerUsesTheRemoteFolderWithoutALocalOne() {
        let project = Project(name: "P", rootPath: "", remote: ProjectRemote(serverKeyHash: "bb", serverName: "bravo", rootPath: "~/src/P"), opensOn: .remote)
        #expect(ProjectServerChoice.remote(for: project, on: a, home: home)
            == ProjectRemote(serverKeyHash: "aa", serverName: "alpha", rootPath: "~/src/P"))
        #expect(ProjectServerChoice.remote(for: Project(name: "P", rootPath: ""), on: a, home: home).rootPath == "~")
    }

    @Test func remoteForTheHomeFolderIsTilde() {
        let project = Project(name: "P", rootPath: "/Users/me")
        #expect(ProjectServerChoice.remote(for: project, on: a, home: home).rootPath == "~")
    }
}
