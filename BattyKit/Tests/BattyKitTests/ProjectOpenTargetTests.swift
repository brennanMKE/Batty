// ProjectOpenTargetTests.swift

@testable import BattyKit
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

    private func resolve(_ project: Project, flag: Bool = true, gate: Bool = true, paired: [RemoteServerRef] = [gordon], existing: Set<String> = [], localKeys: Set<String> = []) throws -> ProjectOpenTarget {
        try ProjectOpenTarget.resolve(project: project, remoteFlag: flag, gateOpen: gate, pairedServers: paired, directoryExists: { existing.contains($0) }, home: home,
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
        #expect(ProjectOpenError.remoteOff("gordon").errorDescription?.contains("Turn on Remote Terminals") == true)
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
