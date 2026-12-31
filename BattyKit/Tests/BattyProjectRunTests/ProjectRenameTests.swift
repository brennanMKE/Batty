// ProjectRenameTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

@MainActor
struct ProjectRenameTests {
    private static let gordon = RemoteCLIFixture.gordon
    private static let joe = RemoteCLIFixture.joe
    private static let projectID = UUID()

    private func fixture(optIn: Bool = true) -> RemoteCLIFixture {
        let f = RemoteCLIFixture(optIn: optIn)
        f.store.belfryClientName = "batty"
        f.device(on: Self.gordon)
        f.device(on: Self.joe)
        f.calls.answer("info", pin: Self.gordon.pin, with: .success(.info(ServerInfo(name: "gordon", serverVersion: "1", keyHash: Self.gordon.pin,
                                                                                     capabilities: [ServerCapability.terminalTags]))))
        f.calls.answer("info", pin: Self.joe.pin, with: .success(.info(ServerInfo(name: "joe", serverVersion: "1", keyHash: Self.joe.pin, capabilities: []))))
        return f
    }

    private func updates(_ f: RemoteCLIFixture) -> [GatewayCall] {
        f.calls.calls.filter { $0.kind == "updateTags" }
    }

    private func project(_ name: String) -> Project {
        Project(id: Self.projectID, name: name, rootPath: "/tmp/p")
    }

    @Test func patchesSlugTagOnRunningOwnTerminals() async throws {
        let f = fixture()
        defer { f.tearDown() }
        f.list([
            RemoteCLIFixture.terminal("t1", tags: ["project.alpha"]),
            RemoteCLIFixture.terminal("t2", state: .exited(code: 0), tags: ["project.alpha"]),
            RemoteCLIFixture.terminal("t3", creator: .device(name: "Other", keyHash: "other"), tags: ["project.alpha"]),
            RemoteCLIFixture.terminal("t4", tags: ["project.beta"]),
        ])
        let task = try #require(f.store.retagRemoteProjectTerminals(projectID: Self.projectID, from: "Alpha", to: "Beta"))
        await task.value
        let gordonTarget = try #require(f.calls.calls.first { $0.kind == "info" && $0.target?.pin == Self.gordon.pin }?.target)
        #expect(updates(f) == [.updateTags(gordonTarget, id: "t1", add: ["project.beta"], remove: ["project.alpha"])])
        #expect(f.calls.calls.contains(.terminals(gordonTarget, labels: [ProjectSlotRequest.projectLabel: Self.projectID.uuidString.lowercased()])))
        #expect(f.calls.calls.filter { $0.target?.pin == Self.joe.pin }.map(\.kind) == ["info"])
    }

    @Test func slugUnchangedSendsNothing() {
        let f = fixture()
        defer { f.tearDown() }
        #expect(f.store.retagRemoteProjectTerminals(projectID: Self.projectID, from: "Alpha", to: "alpha!") == nil)
        #expect(f.calls.calls.isEmpty)
    }

    @Test func failedPatchIsLoggedAndIgnored() async throws {
        let f = fixture()
        defer { f.tearDown() }
        f.list([RemoteCLIFixture.terminal("t1", tags: ["project.alpha"]), RemoteCLIFixture.terminal("t2", tags: ["project.alpha"])])
        f.calls.answerCall = { call in
            if case .updateTags(_, "t1", _, _) = call { return .failure(.belfry(.http(status: 409, message: "conflict"))) }
            return nil
        }
        let task = try #require(f.store.retagRemoteProjectTerminals(projectID: Self.projectID, from: "Alpha", to: "Beta"))
        await task.value
        #expect(updates(f).compactMap { if case .updateTags(_, let id, _, _) = $0 { id } else { nil } }.sorted() == ["t1", "t2"])
    }

    @Test func editorSaveRetags() async throws {
        let f = fixture()
        defer { f.tearDown() }
        f.list([RemoteCLIFixture.terminal("t1", tags: ["project.alpha"])])
        f.store.applyProjectSave(previous: project("Alpha"), saved: project("Alpha"), isDark: true, userInitiated: true)
        #expect(f.store.remoteProjectRetagTask == nil)
        f.store.applyProjectSave(previous: project("Alpha"), saved: project("Beta"), isDark: true, userInitiated: true)
        let task = try #require(f.store.remoteProjectRetagTask)
        await task.value
        #expect(updates(f).count == 1)
    }

    @Test func syncedRenameRetags() async throws {
        let f = fixture()
        defer { f.tearDown() }
        f.list([RemoteCLIFixture.terminal("t1", tags: ["project.alpha"])])
        f.store.applyRemoteProjectChanges([ProjectRemoteChange(previous: project("Alpha"), merged: project("Beta"))], isDark: true)
        let task = try #require(f.store.remoteProjectRetagTask)
        await task.value
        #expect(updates(f).count == 1)
    }

    @Test func remoteOffSendsNothing() {
        let f = fixture(optIn: false)
        defer { f.tearDown() }
        #expect(f.store.retagRemoteProjectTerminals(projectID: Self.projectID, from: "Alpha", to: "Beta") == nil)
        #expect(f.calls.calls.isEmpty)
    }
}
