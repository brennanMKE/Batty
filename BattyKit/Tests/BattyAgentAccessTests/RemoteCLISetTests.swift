// RemoteCLISetTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

@MainActor
struct RemoteCLISetTests {
    private static let gordon = RemoteCLIFixture.gordon
    private static let both = [ServerCapability.terminalTags, ServerCapability.terminalDescription]

    private func fixture(terminals: [TerminalInfo] = [RemoteCLIFixture.terminal("t1", tags: ["old"])],
                         capabilities: [String]? = both) -> RemoteCLIFixture {
        let f = RemoteCLIFixture()
        f.store.belfryClientName = "batty"
        f.list(terminals)
        f.device()
        f.calls.answer("info", pin: Self.gordon.pin, with: .success(.info(ServerInfo(name: "gordon", serverVersion: "1", keyHash: Self.gordon.pin,
                                                                                     capabilities: capabilities))))
        return f
    }

    private func patches(_ f: RemoteCLIFixture) -> [GatewayCall] {
        f.calls.calls.filter { $0.kind == "updateTags" || $0.kind == "updateDescription" }
    }

    @Test func addsAndRemovesTags() async throws {
        let f = fixture()
        defer { f.tearDown() }
        f.calls.answer("updateTags", pin: Self.gordon.pin, with: .success(.terminalTags(["agent", "deploy"])))
        let reply = try await f.store.remoteSetForCLI(RemoteSetRequest(server: "gordon", terminalID: "t1", addTags: ["deploy"], removeTags: ["old"])).get()
        let target = try #require(f.calls.calls.first { $0.kind == "info" }?.target)
        #expect(patches(f) == [.updateTags(target, id: "t1", add: ["deploy"], remove: ["old"])])
        #expect(reply == RemoteSetReply(server: "gordon", terminalID: "t1", tags: ["agent", "deploy"], terminalDescription: nil))
    }

    @Test func setsAndClearsDescription() async throws {
        let f = fixture()
        defer { f.tearDown() }
        f.calls.answerCall = { call in
            if case .updateDescription(_, _, let value) = call { return .success(.terminalDescription(value)) }
            return nil
        }
        let set = try await f.store.remoteSetForCLI(RemoteSetRequest(server: "gordon", terminalID: "t1", terminalDescription: "nightly\nbuild")).get()
        let target = try #require(f.calls.calls.first { $0.kind == "info" }?.target)
        #expect(set.terminalDescription == "nightly")
        #expect(set.tags == nil)
        let cleared = try await f.store.remoteSetForCLI(RemoteSetRequest(server: "gordon", terminalID: "t1", clearsDescription: true)).get()
        #expect(cleared.terminalDescription == nil)
        #expect(patches(f) == [.updateDescription(target, id: "t1", description: "nightly"),
                               .updateDescription(target, id: "t1", description: nil)])
    }

    @Test(arguments: [
        (TerminalCreator.device(name: "Other", keyHash: "other"), "batty"),
        (TerminalCreator.device(name: "Batty", keyHash: "cc33"), "agora"),
    ])
    func refusesNonOwnTerminal(creator: TerminalCreator, client: String) async {
        let f = fixture(terminals: [RemoteCLIFixture.terminal("t1", creator: creator, client: client)])
        defer { f.tearDown() }
        let refusal = await f.store.remoteSetForCLI(RemoteSetRequest(server: "gordon", terminalID: "t1", addTags: ["a"])).failure
        #expect(refusal?.kind == RemoteErrorPayload.notOwnTerminalKind)
        #expect(refusal?.message == "terminal t1 wasn't started from this app")
        #expect(patches(f).isEmpty)
    }

    @Test func reportsMissingCapability() async {
        let tagsOnly = fixture(capabilities: [ServerCapability.terminalDescription])
        defer { tagsOnly.tearDown() }
        let tags = await tagsOnly.store.remoteSetForCLI(RemoteSetRequest(server: "gordon", terminalID: "t1", addTags: ["a"])).failure
        #expect(tags?.kind == RemoteErrorPayload.notSupportedKind)
        #expect(tags?.message == "gordon can't change a terminal's tags; it needs a newer Belfry")
        let mixed = await tagsOnly.store.remoteSetForCLI(RemoteSetRequest(server: "gordon", terminalID: "t1", addTags: ["a"], terminalDescription: "x")).failure
        #expect(mixed?.kind == RemoteErrorPayload.notSupportedKind)
        #expect(patches(tagsOnly).isEmpty)

        let descriptionOnly = fixture(capabilities: [ServerCapability.terminalTags])
        defer { descriptionOnly.tearDown() }
        let description = await descriptionOnly.store.remoteSetForCLI(RemoteSetRequest(server: "gordon", terminalID: "t1", terminalDescription: "x")).failure
        #expect(description?.kind == RemoteErrorPayload.notSupportedKind)
        #expect(description?.message == "gordon can't change a terminal's description; it needs a newer Belfry")
        let both = await descriptionOnly.store.remoteSetForCLI(RemoteSetRequest(server: "gordon", terminalID: "t1", addTags: ["a"], clearsDescription: true)).failure
        #expect(both?.kind == RemoteErrorPayload.notSupportedKind)
        #expect(patches(descriptionOnly).isEmpty)
    }

    @Test(arguments: [
        (RemoteSetRequest(terminalID: "t1"), RemoteSetRequest.noChangeMessage),
        (RemoteSetRequest(terminalID: "t1", terminalDescription: "x", clearsDescription: true), RemoteSetRequest.bothDescriptionsMessage),
        (RemoteSetRequest(terminalID: "t1", terminalDescription: " \n "), "--description must have visible characters"),
        (RemoteSetRequest(terminalID: "t1", addTags: ["Bad Tag"]), "--add-tag: tag \"Bad Tag\" must be 1 to 64 bytes of [a-z0-9._-]"),
        (RemoteSetRequest(terminalID: "t1", removeTags: ["Bad Tag"]), "--remove-tag: tag \"Bad Tag\" must be 1 to 64 bytes of [a-z0-9._-]"),
        (RemoteSetRequest(terminalID: "t1", addTags: ["x"], removeTags: ["x"]), "x is in both --add-tag and --remove-tag"),
    ])
    func validatesBeforeAnyServerCall(request: RemoteSetRequest, message: String) async {
        let f = fixture()
        defer { f.tearDown() }
        let refusal = await f.store.remoteSetForCLI(request).failure
        #expect(refusal?.kind == "invalid-request")
        #expect(refusal?.message == message)
        #expect(f.calls.calls.isEmpty)
    }

    @Test func refusesPastTheTagLimit() async throws {
        let full = (0..<TerminalTags.maxCount).map { "t\($0)" }
        let f = fixture(terminals: [RemoteCLIFixture.terminal("t1", tags: full)])
        defer { f.tearDown() }
        let refusal = await f.store.remoteSetForCLI(RemoteSetRequest(server: "gordon", terminalID: "t1", addTags: ["extra"])).failure
        #expect(refusal?.kind == "invalid-request")
        #expect(refusal?.message == "--add-tag: at most 32 tags")
        #expect(patches(f).isEmpty)
        f.calls.answer("updateTags", pin: Self.gordon.pin, with: .success(.terminalTags(Array(full.dropFirst()) + ["extra"])))
        _ = try await f.store.remoteSetForCLI(RemoteSetRequest(server: "gordon", terminalID: "t1", addTags: ["extra"], removeTags: ["t0"])).get()
        #expect(patches(f).count == 1)
    }

    @Test func failedPatchReportsTheError() async {
        let f = fixture()
        defer { f.tearDown() }
        f.calls.answer("updateTags", pin: Self.gordon.pin, with: .failure(.belfry(.http(status: 409, message: "conflict"))))
        let refusal = await f.store.remoteSetForCLI(RemoteSetRequest(server: "gordon", terminalID: "t1", addTags: ["a"], terminalDescription: "x")).failure
        #expect(refusal?.category == RemoteErrorCategory.notPermitted.rawValue)
        #expect(patches(f).map(\.kind) == ["updateTags"])
    }
}

private extension Result {
    var failure: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}
