// ProjectOpenTargetTests.swift

@testable import BattyKit
@testable import BattyKitTestSupport
import Foundation
import Testing

@MainActor
struct ProjectOpenTargetTests {
    private static let gordon = RemoteServerRef(pin: "aa11", name: "gordon")
    private let home = "/Users/test"

    private func project(opensOn: ProjectOpensOn = .remote, remoteRoot: String = "~/Developer/Batty") -> Project {
        Project(
            name: "Batty", rootPath: "/Users/test/Developer/Batty",
            remote: ProjectRemote(serverKeyHash: "aa11", serverName: "gordon.local", rootPath: remoteRoot),
            opensOn: opensOn)
    }

    private func resolve(_ project: Project, flag: Bool = true, gate: Bool = true, paired: [RemoteServerRef] = [gordon], loaded: Bool = true, existing: Set<String> = [], localKeys: Set<String> = []) throws -> ProjectOpenTarget {
        try ProjectOpenTarget.resolve(project: project, remoteFlag: flag, gateOpen: gate, pairedServers: paired, serversLoaded: loaded, presence: { existing.contains($0) ? .folder : .missing }, home: home,
                                      localServerKeyHashes: localKeys)
    }

    @Test func thisMacProjectIgnoresServers() throws {
        #expect(try resolve(project(opensOn: .thisMac)) == .thisMac(root: "/Users/test/Developer/Batty"))
    }

    @Test func flagOffOpensLocallyAndThrowsRootMissing() throws {
        #expect(try resolve(project(), flag: false) == .thisMac(root: "/Users/test/Developer/Batty"))
        #expect(throws: ProjectOpenError.rootMissing("/Users/test/Developer/Batty")) {
            try ProjectTreeBuilder.build(project: project(), isSessionSelected: false, target: try resolve(project(), flag: false))
        }
    }

    @Test func gateClosedOpensLocallyWhenTheFolderExists() throws {
        #expect(try resolve(project(), gate: false, existing: ["/Users/test/Developer/Batty"]) == .thisMac(root: "/Users/test/Developer/Batty"))
    }

    @Test func gateClosedWithoutTheFolderThrowsRemoteOff() {
        #expect(throws: ProjectOpenError.remoteOff("gordon.local")) { try resolve(project(), gate: false) }
        #expect(ProjectOpenError.remoteOff("gordon").errorDescription?.contains("Turn it on in Settings") == true)
    }

    @Test func unpairedServerWithTheFolderHereOpensLocally() throws {
        let target = try resolve(project(remoteRoot: "~/Code/Batty"), paired: [], existing: ["/Users/test/Code/Batty"])
        #expect(target == .thisMac(root: "/Users/test/Code/Batty"))
    }

    @Test func unpairedServerWithoutTheFolderOpensRemotelyAsNotPaired() throws {
        let target = try resolve(project(), paired: [])
        #expect(target == .remote(server: RemoteServerRef(pin: "aa11", name: "gordon.local"), root: "~/Developer/Batty", localRoot: nil))
    }

    @Test func pairedServerOpensRemotelyWithItsShortName() throws {
        let target = try resolve(project(), existing: ["/Users/test/Developer/Batty"])
        #expect(target == .remote(server: Self.gordon, root: "~/Developer/Batty", localRoot: "/Users/test/Developer/Batty"),
                "a paired Mac opens remotely even with the folder here")
    }

    // MARK: No folder on this Mac (#1090)

    private func withoutAFolder(opensOn: ProjectOpensOn = .remote, remoteRoot: String = "~/Developer/Batty") -> Project {
        var project = project(opensOn: opensOn, remoteRoot: remoteRoot)
        project.rootPath = ""
        return project
    }

    @Test func withoutAFolderItOpensOnItsServer() throws {
        #expect(try resolve(withoutAFolder()) == .remote(server: Self.gordon, root: "~/Developer/Batty", localRoot: nil))
        #expect(try resolve(withoutAFolder(), paired: [], loaded: false, existing: ["/Users/test/Developer/Batty"])
            == .remote(server: RemoteServerRef(pin: "aa11", name: "gordon.local"), root: "~/Developer/Batty", localRoot: nil))
    }

    @Test func withoutAFolderTheServerMacUsesTheRemoteFolder() throws {
        #expect(try resolve(withoutAFolder(), localKeys: ["aa11"]) == .thisMac(root: "/Users/test/Developer/Batty"))
        #expect(try resolve(withoutAFolder(), paired: [], existing: ["/Users/test/Developer/Batty"]) == .thisMac(root: "/Users/test/Developer/Batty"))
    }

    @Test func withoutAFolderThisMacThrowsNoLocalFolder() {
        #expect(throws: ProjectOpenError.noLocalFolder("Batty")) { try resolve(withoutAFolder(opensOn: .thisMac)) }
        #expect(throws: ProjectOpenError.noLocalFolder("Batty")) { try resolve(withoutAFolder(opensOn: .thisMac), gate: false) }
        #expect(throws: ProjectOpenError.noLocalFolder("Batty")) { try resolve(withoutAFolder(), flag: false) }
        #expect(throws: ProjectOpenError.noLocalFolder("Batty")) { try resolve(withoutAFolder(remoteRoot: "~ann/x"), localKeys: ["aa11"]) }
        #expect(throws: ProjectOpenError.noLocalFolder("Batty")) {
            try ProjectTreeBuilder.build(project: withoutAFolder(opensOn: .thisMac), isSessionSelected: false)
        }
    }

    @Test func withoutAFolderRemoteTerminalsOffSaysToTurnItOn() {
        #expect(throws: ProjectOpenError.remoteOff("gordon.local")) { try resolve(withoutAFolder(), gate: false, existing: ["/Users/test/Developer/Batty"]) }
    }

    @Test func eachMessageNamesItsComputer() {
        #expect(ProjectOpenError.noLocalFolder("App").errorDescription == "\u{201C}App\u{201D} has no folder on this Mac.")
        #expect(ProjectOpenError.rootMissing("/Users/me/app").errorDescription == "\u{201C}/Users/me/app\u{201D} doesn't exist on this Mac.")
        #expect(ProjectOpenError.rootNotADirectory("/etc/hosts").errorDescription == "\u{201C}/etc/hosts\u{201D} on this Mac isn't a folder.")
    }

    // MARK: A folder that doesn't answer (#1109)

    private func resolve(_ project: Project, gate: Bool = true, paired: [RemoteServerRef] = [gordon], answers: [String: FolderPresence]) throws -> ProjectOpenTarget {
        try ProjectOpenTarget.resolve(
            project: project, remoteFlag: true, gateOpen: gate, pairedServers: paired, serversLoaded: true,
            presence: { answers[$0] ?? .missing }, home: home)
    }

    @Test func noAnswerWithRemoteTerminalsOffNamesTheFolder() {
        #expect(throws: ProjectOpenError.folderNotAnswering("/Users/test/Developer/Batty")) {
            try resolve(project(), gate: false, answers: ["/Users/test/Developer/Batty": .noAnswer])
        }
        #expect(ProjectOpenError.folderNotAnswering("/Volumes/work/app").errorDescription
            == "Batty can't reach \u{201C}/Volumes/work/app\u{201D}. The disk or server it is on isn't answering.")
    }

    @Test func noAnswerForTheServerMacRuleOpensOnTheServer() throws {
        let target = try resolve(project(remoteRoot: "~/Code/Batty"), paired: [], answers: ["/Users/test/Code/Batty": .noAnswer])
        #expect(target == .remote(server: RemoteServerRef(pin: "aa11", name: "gordon.local"), root: "~/Code/Batty", localRoot: nil))
    }

    @Test func noAnswerLeavesNoLocalRoot() throws {
        let target = try resolve(project(), answers: ["/Users/test/Developer/Batty": .noAnswer])
        #expect(target == .remote(server: Self.gordon, root: "~/Developer/Batty", localRoot: nil))
    }

    @Test func theFoldersAskedForDependOnWhereItOpens() {
        func folders(_ project: Project, gate: Bool = true, paired: [RemoteServerRef] = [Self.gordon], localKeys: Set<String> = []) -> [String: Duration] {
            ProjectOpenTarget.folders(
                for: project, remoteFlag: true, gateOpen: gate, pairedServers: paired, serversLoaded: true, home: home, localServerKeyHashes: localKeys)
        }
        var here = project(opensOn: .thisMac, remoteRoot: "~/Code/Batty")
        here.layout.root = here.layout.root.withPanes([.terminal(tabs: [ProjectTab(workingDirectory: "src")])])
        var away = here
        away.opensOn = .remote
        let root = "/Users/test/Developer/Batty", place = "/Users/test/Code/Batty"
        #expect(folders(here) == [root: .seconds(3), root + "/src": .seconds(3)])
        #expect(folders(away) == [root: .milliseconds(250)])
        #expect(folders(away, gate: false) == [root: .seconds(3), root + "/src": .seconds(3)])
        #expect(folders(away, paired: []) == [root: .milliseconds(250), place: .seconds(3), place + "/src": .seconds(3)])
        #expect(folders(away, localKeys: ["aa11"]) == [place: .seconds(3), place + "/src": .seconds(3)])
        #expect(folders(away, localKeys: ["ffee"]) == [root: .milliseconds(250)])
    }

    // MARK: This Mac's own server key (#0910)

    @Test func thisMacsServerKeyOpensLocallyWhenUnpaired() throws {
        let target = try resolve(project(remoteRoot: "~/Code/Batty"), paired: [], localKeys: ["aa11"])
        #expect(target == .thisMac(root: "/Users/test/Code/Batty"))
    }

    @Test func thisMacsServerKeyOpensLocallyEvenWhenPaired() throws {
        let target = try resolve(project(remoteRoot: "~/Code/Batty"), localKeys: ["ffee", "aa11"])
        #expect(target == .thisMac(root: "/Users/test/Code/Batty"))
    }

    @Test func anotherServersKeyWithTheFolderHereOpensRemotely() throws {
        let target = try resolve(project(remoteRoot: "~/Code/Batty"), paired: [], existing: ["/Users/test/Code/Batty"], localKeys: ["ffee"])
        #expect(target == .remote(server: RemoteServerRef(pin: "aa11", name: "gordon.local"), root: "~/Code/Batty", localRoot: nil))
    }

    @Test func noLocalKeyFallsBackToTheFolderRule() throws {
        let target = try resolve(project(remoteRoot: "~/Code/Batty"), paired: [], existing: ["/Users/test/Code/Batty"], localKeys: [])
        #expect(target == .thisMac(root: "/Users/test/Code/Batty"))
    }

    // MARK: The paired servers not loaded yet (#1074)

    @Test func unloadedServersWithTheFolderHereOpenOnTheServer() throws {
        let target = try resolve(project(remoteRoot: "~/Code/Batty"), paired: [], loaded: false, existing: ["/Users/test/Code/Batty"])
        #expect(target == .remote(server: RemoteServerRef(pin: "aa11", name: "gordon.local"), root: "~/Code/Batty", localRoot: nil))
    }

    @Test func unloadedServersOnTheServerMacOpenHere() throws {
        let target = try resolve(project(remoteRoot: "~/Code/Batty"), paired: [], loaded: false, existing: ["/Users/test/Code/Batty"], localKeys: ["aa11"])
        #expect(target == .thisMac(root: "/Users/test/Code/Batty"))
    }

    @Test func needsServerListOnlyWhenTheFolderIsHere() {
        func needs(_ project: Project, flag: Bool = true, gate: Bool = true, loaded: Bool = false,
                   existing: Set<String> = ["/Users/test/Code/Batty"], localKeys: Set<String> = []) -> Bool {
            ProjectOpenTarget.needsServerList(project: project, remoteFlag: flag, gateOpen: gate, serversLoaded: loaded,
                                              presence: { existing.contains($0) ? .folder : .missing }, home: home, localServerKeyHashes: localKeys)
        }
        let here = project(remoteRoot: "~/Code/Batty")
        #expect(needs(here))
        #expect(!needs(here, existing: []))
        #expect(!needs(here, existing: ["/Users/test/Developer/Batty"]), "only the server's folder counts")
        #expect(!needs(here, loaded: true))
        #expect(!needs(here, flag: false))
        #expect(!needs(here, gate: false))
        #expect(!needs(project(opensOn: .thisMac, remoteRoot: "~/Code/Batty")))
        #expect(!needs(here, localKeys: ["aa11"]), "this Mac is the server")
        #expect(!needs(here, localKeys: ["ffee"]), "this Mac is another server")
    }

    @Test func gateClosedIgnoresTheLocalKey() throws {
        #expect(throws: ProjectOpenError.remoteOff("gordon.local")) { try resolve(project(), gate: false, localKeys: ["aa11"]) }
        #expect(try resolve(project(), flag: false, localKeys: ["aa11"]) == .thisMac(root: "/Users/test/Developer/Batty"))
    }

    @Test func localRootIsReportedOnlyWhenItExists() throws {
        guard case .remote(_, _, let localRoot) = try resolve(project()) else {
            Issue.record("expected remote")
            return
        }
        #expect(localRoot == nil)
    }
}
