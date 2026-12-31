// OpenProjectChoiceTests.swift

import Foundation
import GatewayProtocol
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

/// Where a Project opens is what the user chose this time, whatever was chosen before.
@MainActor
struct OpenProjectChoiceTests {
    private static let gordon = RemoteServerRef(pin: "aa11", name: "gordon")
    private static let rimu = GatewayPairedServer(pin: "bb22", name: "rimu", pairedAt: .distantPast, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil, shortName: "rimu")

    /// The fixture's Project, last opened on `pins` in that order.
    private func opened(_ f: RemoteProjectFixture, on pins: String...) throws {
        for (index, pin) in pins.enumerated() {
            try f.store.projectStore.recordOpen(id: f.project.id, at: Date(timeIntervalSince1970: 1_700_000_000 + Double(index)), onHost: pin)
        }
    }

    private func picker(_ f: RemoteProjectFixture) -> ProjectPickerModel {
        ProjectPickerModel(
            projects: f.store.projectStore.projects, openProjectIDs: [], homeDirectory: NSHomeDirectory(),
            offersOnServer: !f.store.projectOnServerServers().isEmpty)
    }

    private func session(_ f: RemoteProjectFixture) -> SessionRuntime? { f.store.windows.flatMap(\.sessions).first { $0.projectID == f.project.id } }

    @Test func returnOpensHere() async throws {
        let f = try RemoteProjectFixture(localRootExists: true, plainSession: true)
        defer { f.tearDown() }
        try opened(f, on: "aa11")
        #expect(picker(f).openAction(optionHeld: false) == .open(f.project.id, .focusExistingOrOpen))
        f.store.requestOpenProject(id: f.project.id)
        await awaitTaskBounded(f.store.projectOpenTask)
        let opened = try #require(session(f))
        #expect(opened.remoteHome == nil && opened.remoteOverride == nil && f.requests.isEmpty)
        #expect(opened.tree.allPanes.flatMap(\.tabs).allSatisfy { !$0.isRemote })
    }

    /// Also when the Project was last opened on another host, which isn't paired any more.
    @Test func controlReturnOpensOnTheOnlyHost() async throws {
        let f = try RemoteProjectFixture(localRootExists: true, plainSession: true)
        defer { f.tearDown() }
        try opened(f, on: "cc33")
        #expect(picker(f).openAction(optionHeld: false, controlHeld: true) == .openOnServer(f.project.id))
        let window = f.store.windows[0]
        #expect(f.store.openProjectOnServer(id: f.project.id, in: window) == .opening(Self.gordon))
        await awaitTaskBounded(f.store.projectOpenTask)
        #expect(window.remoteSheet == nil && session(f)?.remoteHome?.server == Self.gordon)
    }

    @Test func severalHostsAskWithTheLastOnePreselected() throws {
        for (pins, expected) in [(["aa11", "bb22"], "bb22"), (["bb22", "aa11"], "aa11")] {
            let f = try RemoteProjectFixture(plainSession: true, servers: [RemoteProjectFixture.gordon, Self.rimu])
            defer { f.tearDown() }
            for pin in pins { try opened(f, on: pin) }
            try opened(f, on: "cc33")
            try f.store.projectStore.recordOpen(id: f.project.id, at: Date(timeIntervalSince1970: 1_800_000_000), onHost: expected)
            let window = f.store.windows[0]
            #expect(f.store.openProjectOnServer(id: f.project.id, in: window) == .choosing)
            guard case .openProjectOnServer(_, let servers, let pin)? = window.remoteSheet else {
                Issue.record("no question")
                return
            }
            #expect(pin == expected && Set(servers.map(\.pin)) == ["aa11", "bb22"])
        }
    }

    /// The path below the home folder is asked for below the host's; any other is the same there.
    @Test func aFolderThatIsNotHereOpensRemotely() async throws {
        for (folder, there) in [(NSHomeDirectory() + "/not/here", "~/not/here"), ("/srv/not/here", "/srv/not/here")] {
            let f = try RemoteProjectFixture(plainSession: true)
            defer { f.tearDown() }
            var project = f.project
            project.rootPath = folder
            try f.store.projectStore.upsert(project)
            #expect(f.store.openProjectOnServer(id: project.id) == .opening(Self.gordon))
            await awaitTaskBounded(f.store.projectOpenTask)
            #expect(session(f)?.remoteHome?.folder == there && f.slotRequests.first?.workingDirectory == there)
            #expect(f.store.projectStore.project(id: project.id)?.rootPath == folder)
        }
    }

    @Test(arguments: [true, false]) func aReminderOpensOnItsSessionsHost(isRemote: Bool) async throws {
        let f = try RemoteProjectFixture(localRootExists: true, plainSession: true)
        defer { f.tearDown() }
        // Opened on the other one last.
        try f.store.projectStore.recordOpen(id: f.project.id, at: .distantFuture, onHost: isRemote ? nil : "aa11")
        f.store.handleNotificationTap(NotificationTapPayload(reminderID: UUID(), projectID: f.project.id, sessionID: UUID(), hostPin: isRemote ? "aa11" : nil))
        await awaitTaskBounded(f.store.projectOpenTask)
        let opened = try #require(session(f))
        #expect(opened.remoteHome?.server == (isRemote ? Self.gordon : nil))
    }
}
