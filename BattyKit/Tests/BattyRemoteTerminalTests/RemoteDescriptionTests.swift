// RemoteDescriptionTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Synchronization
import Testing

nonisolated struct RemoteDescriptionTests {
    typealias B = RemoteTerminalBridgeTests

    /// Serves `terminals`, `.info` with `capabilities`, a create and the
    /// description update, which answers with the value sent unless `update` fails.
    static func serving(_ terminals: [TerminalInfo] = [], capabilities: [String]? = [ServerCapability.terminalDescription],
                        created: TerminalInfo? = nil,
                        update: (@Sendable (String?) -> Result<GatewayReply, GatewayCallError>)? = nil) -> (GatewayCall) -> Result<GatewayReply, GatewayCallError> {
        { call in
            switch call {
            case .terminals: .success(.terminals(terminals))
            case .device: .success(.device(DeviceInfo(deviceName: "Batty", keyHash: RemoteTerminalBridgeFixtures.ackKeyHash, permissions: [])))
            case .info: .success(.info(ServerInfo(name: "gordon", serverVersion: "1", keyHash: RemoteTerminalBridgeFixtures.server.pin, capabilities: capabilities)))
            case .create: created.map { .success(.created($0, usage: nil)) } ?? .success(.done)
            case .updateDescription(_, _, let value): update?(value) ?? .success(.terminalDescription(value))
            default: .success(.done)
            }
        }
    }

    static func isUpdate(_ call: GatewayCall) -> Bool {
        if case .updateDescription = call { return true }
        return false
    }

    static func isInfo(_ call: GatewayCall?) -> Bool {
        if case .info? = call { return true }
        return false
    }

    /// A live controller Tab attached to `t1`, with its startup calls drained.
    static func liveController(_ reply: @escaping (GatewayCall) -> Result<GatewayReply, GatewayCallError> = serving()) async throws -> (RemoteTerminalBridgeFixtures.Harness, FakeRemoteChannel.Open) {
        let harness = RemoteTerminalBridgeFixtures.Harness()
        harness.channel.reply(reply)
        let open = try await harness.start()
        open.events(.frame(.replayEnd))
        while harness.channel.calls.buffered.isEmpty == false { _ = await harness.channel.calls.next() }
        return (harness, open)
    }

    @Test func renameSendsDescription() async throws {
        let (harness, _) = try await Self.liveController()
        harness.bridge.commitDescription("deploy")
        #expect(Self.isInfo(await harness.channel.calls.next()))
        #expect(await harness.channel.calls.next() == .updateDescription(RemoteTerminalBridgeFixtures.server.target, id: "t1", description: "deploy"))
        await harness.bridge.pendingDescriptionUpdate?.value
        #expect(harness.bridge.snapshot.metadata?.description == "deploy")
    }

    @Test func clearingRenameClearsIt() async throws {
        let (harness, _) = try await Self.liveController()
        harness.bridge.commitDescription("deploy")
        harness.bridge.commitDescription(nil)
        let updates = [await harness.channel.calls.next(where: Self.isUpdate), await harness.channel.calls.next(where: Self.isUpdate)]
        #expect(updates == [.updateDescription(RemoteTerminalBridgeFixtures.server.target, id: "t1", description: "deploy"),
                            .updateDescription(RemoteTerminalBridgeFixtures.server.target, id: "t1", description: nil)])
        await harness.bridge.pendingDescriptionUpdate?.value
        let metadata = harness.bridge.snapshot.metadata
        #expect(metadata?.description == nil)
        #expect(metadata?.descriptionCleared == true)
    }

    @Test func lastCommitWinsOverAnInFlightUpdate() async throws {
        let (harness, open) = try await Self.liveController()
        open.events(.frame(.metadata(.descriptionChanged(to: nil))))
        harness.bridge.commitDescription("deploy")
        harness.bridge.commitDescription(nil)
        let updates = [await harness.channel.calls.next(where: Self.isUpdate), await harness.channel.calls.next(where: Self.isUpdate)]
        #expect(updates == [.updateDescription(RemoteTerminalBridgeFixtures.server.target, id: "t1", description: "deploy"),
                            .updateDescription(RemoteTerminalBridgeFixtures.server.target, id: "t1", description: nil)])
        await harness.bridge.pendingDescriptionUpdate?.value
        let metadata = harness.bridge.snapshot.metadata
        #expect(metadata?.description == nil)
        #expect(metadata?.descriptionCleared == true)
    }

    @Test func failedEarlierUpdateDoesNotDropALaterRename() async throws {
        let updates = Mutex(0)
        let (harness, open) = try await Self.liveController(Self.serving(update: { value in
            let first = updates.withLock { count in
                count += 1
                return count == 1
            }
            return first ? .failure(.belfry(.http(status: 503, message: "unavailable"))) : .success(.terminalDescription(value))
        }))
        open.events(.frame(.metadata(TerminalMetadata(description: "x"))))
        harness.bridge.commitDescription("y")
        harness.bridge.commitDescription("z")
        #expect(await harness.channel.calls.next(where: Self.isUpdate) == .updateDescription(RemoteTerminalBridgeFixtures.server.target, id: "t1", description: "y"))
        // The second update starts only after the first has finished failing.
        #expect(Self.isInfo(await harness.channel.calls.next(where: { Self.isInfo($0) })))
        harness.bridge.commitDescription("x")
        let later = [await harness.channel.calls.next(where: Self.isUpdate), await harness.channel.calls.next(where: Self.isUpdate)]
        #expect(later == [.updateDescription(RemoteTerminalBridgeFixtures.server.target, id: "t1", description: "z"),
                          .updateDescription(RemoteTerminalBridgeFixtures.server.target, id: "t1", description: "x")])
        await harness.bridge.pendingDescriptionUpdate?.value
        #expect(harness.bridge.snapshot.metadata?.description == "x")
    }

    @Test func olderServerSendsNothing() async throws {
        let (harness, _) = try await Self.liveController(Self.serving(capabilities: [ServerCapability.streamIfUncontrolled]))
        let before = harness.bridge.snapshot.metadata
        harness.bridge.commitDescription("deploy")
        await harness.bridge.pendingDescriptionUpdate?.value
        harness.bridge.commitDescription("other")
        await harness.bridge.pendingDescriptionUpdate?.value
        let calls = harness.channel.calls.buffered
        #expect(calls.count == 2)
        #expect(calls.allSatisfy { Self.isInfo($0) })
        #expect(harness.bridge.snapshot.metadata == before)
    }

    @Test func failedPatchRetriesOnNextCommit() async throws {
        let (harness, _) = try await Self.liveController(Self.serving(update: { _ in .failure(.belfry(.http(status: 409, message: "not yours"))) }))
        harness.bridge.commitDescription("deploy")
        await harness.bridge.pendingDescriptionUpdate?.value
        #expect(harness.bridge.snapshot.metadata?.description == nil)
        harness.channel.reply(Self.serving())
        harness.bridge.commitDescription("deploy")
        await harness.bridge.pendingDescriptionUpdate?.value
        #expect(harness.channel.calls.buffered.filter(Self.isUpdate).count == 2)
        #expect(harness.bridge.snapshot.metadata?.description == "deploy")
    }

    /// The list may have been read before the rename.
    @Test func aRenameOfAnObservedTerminalWinsOverTheList() async throws {
        var listed = B.owned(controller: "belfry attach")
        listed.description = "old"
        let (harness, open) = try await B.liveObserver(listing: [listed])
        defer { harness.bridge.close() }
        #expect(harness.bridge.snapshot.metadata?.description == "old")
        harness.channel.reply(Self.serving([listed]))
        harness.bridge.commitDescription("deploy")
        await harness.bridge.pendingDescriptionUpdate?.value
        #expect(harness.bridge.snapshot.metadata?.description == "deploy")
        open.events(.frame(.role(.observer)))
        await harness.bridge.pendingControlLookup?.value
        #expect(harness.bridge.snapshot.metadata?.description == "deploy")
    }

    @Test func sameValueIsNotResent() async throws {
        let (harness, open) = try await Self.liveController()
        open.events(.frame(.metadata(TerminalMetadata(description: "deploy"))))
        harness.bridge.commitDescription("deploy")
        #expect(harness.bridge.pendingDescriptionUpdate == nil)
        #expect(harness.channel.calls.buffered.isEmpty)
    }

    @Test func notOwnTerminalSendsNothing() async throws {
        let (harness, _) = try await B.liveObserver(listing: [B.owned(creatorKey: "zz99", controller: "belfry attach")])
        #expect(harness.bridge.snapshot.control?.creatorIsMine == false)
        while harness.channel.calls.buffered.isEmpty == false { _ = await harness.channel.calls.next() }
        harness.bridge.commitDescription("deploy")
        #expect(harness.bridge.pendingDescriptionUpdate == nil)
        #expect(harness.channel.calls.buffered.isEmpty)
    }

    @Test func renameBeforeCreateGoesInTheCreate() async throws {
        let created = TerminalInfo(id: "new1", title: "zsh", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24, description: "api")
        let harness = RemoteTerminalBridgeFixtures.Harness(request: .create(workingDirectory: nil, command: nil, labels: [:], terminalDescription: "ignored"))
        harness.channel.reply(Self.serving(created: created))
        harness.bridge.commitDescription("api")
        _ = try await harness.start()
        guard case .create(_, let body)? = await harness.channel.calls.next() else {
            Issue.record("expected a create")
            return
        }
        #expect(body.description == "api")
        #expect(harness.bridge.pendingDescriptionUpdate == nil, "the create carried it")
        #expect(harness.bridge.snapshot.metadata?.description == "api")
    }

    @Test func createSendsTheRequestsDescriptionNormalized() async throws {
        let created = TerminalInfo(id: "new1", title: "zsh", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24)
        let harness = RemoteTerminalBridgeFixtures.Harness(request: .create(workingDirectory: nil, command: nil, labels: [:], terminalDescription: "  nightly\nbuild"))
        harness.channel.reply(Self.serving(created: created))
        _ = try await harness.start()
        guard case .create(_, let body)? = await harness.channel.calls.next() else {
            Issue.record("expected a create")
            return
        }
        #expect(body.description == "nightly")
    }

    @Test func projectSlotSendsSavedTitleAtCreate() async throws {
        let slot = ProjectSlotRequest(labels: ["batty.project": "p1", "batty.slot": "0.0"], workingDirectory: nil, terminalDescription: "web")
        let created = TerminalInfo(id: "new1", title: "zsh", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24, labels: slot.labels)
        let harness = RemoteTerminalBridgeFixtures.Harness(request: .projectSlot(slot))
        harness.channel.reply(Self.serving(created: created))
        _ = try await harness.start()
        guard case .create(_, let body)? = await harness.channel.calls.next(where: { if case .create = $0 { true } else { false } }) else {
            Issue.record("expected a create")
            return
        }
        #expect(body.description == "web")
    }

    @Test func projectSlotFindingItsTerminalSendsNoUpdate() async throws {
        let slot = ProjectSlotRequest(labels: ["batty.project": "p1", "batty.slot": "0.0"], workingDirectory: nil, terminalDescription: "web")
        var running = B.owned()
        running.labels = slot.labels
        let harness = RemoteTerminalBridgeFixtures.Harness(request: .projectSlot(slot))
        harness.channel.reply(Self.serving([running]))
        let open = try await harness.start()
        #expect(open.terminalID == "t1")
        #expect(harness.bridge.pendingDescriptionUpdate == nil)
        #expect(!harness.channel.calls.buffered.contains(where: Self.isUpdate))
        #expect(!harness.channel.calls.buffered.contains { if case .create = $0 { true } else { false } })
    }

    @Test func metadataFrameSetsAndClearsDescription() async throws {
        let (harness, open) = try await Self.liveController()
        open.events(.frame(.metadata(TerminalMetadata(description: "x"))))
        #expect(harness.bridge.snapshot.metadata?.description == "x")
        open.events(.frame(.metadata(TerminalMetadata(title: "vim"))))
        #expect(harness.bridge.snapshot.metadata?.description == "x")
        #expect(harness.bridge.snapshot.metadata?.title == "vim")
        open.events(.frame(.metadata(.descriptionChanged(to: nil))))
        #expect(harness.bridge.snapshot.metadata?.description == nil)
        #expect(harness.bridge.snapshot.metadata?.descriptionCleared == true)
    }

    @Test func knownDescriptionSeedsTheFirstSnapshot() {
        let bridge = RemoteTerminalBridge(tabID: UUID(), server: RemoteTerminalBridgeFixtures.server, request: .attach(terminalID: "t1", role: .controller),
                                          channel: FakeRemoteChannel(), knownDescription: "deploy")
        #expect(bridge.snapshot.metadata?.description == "deploy")
    }

    @Test func trimsToOneLineAnd256Bytes() {
        #expect(RemoteTerminalDescription.normalized("  deploy  \nsecond line") == "deploy")
        #expect(RemoteTerminalDescription.normalized("a\u{2028}b") == "a")
        #expect(RemoteTerminalDescription.normalized("de\u{1B}[31mploy\u{202E}") == "de[31mploy")
        #expect(RemoteTerminalDescription.normalized("   ") == nil)
        #expect(RemoteTerminalDescription.normalized("\n\nlater") == "later")
        #expect(RemoteTerminalDescription.normalized(nil) == nil)
        let long = String(repeating: "é", count: 150)
        let cut = RemoteTerminalDescription.normalized(long)
        #expect((cut?.utf8.count ?? 0) <= TerminalDescription.maxBytes)
        #expect(cut == String(repeating: "é", count: 128))
        for sample in ["deploy", "  x  ", "a\tb", long, "e\u{301}" + String(repeating: "x", count: 300)] {
            if let value = RemoteTerminalDescription.normalized(sample) { #expect(TerminalDescription.isValid(value)) }
        }
    }

    @Test func displayStripsControlsAndBlanks() {
        #expect(RemoteTerminalDescription.display(" deploy\u{7} ") == "deploy")
        #expect(RemoteTerminalDescription.display("  ") == nil)
        #expect(RemoteTerminalDescription.display(nil) == nil)
    }
}

@MainActor
struct RemoteDescriptionRowTests {
    private typealias F = RemoteRegistryFixture

    @Test func metadataFrameUpdatesRow() async {
        let f = F()
        defer { f.tearDown() }
        let registry = f.registry()
        var listed = F.terminal("t1")
        listed.description = "old"
        f.device()
        f.terminals([listed])
        await registry.refresh(pins: ["aa11"])
        #expect(registry.listed().first.map { RemoteTerminalRegistry.name(of: $0.terminal) } == "old")
        f.openTabs = [OpenRemoteTab(pin: "aa11", terminalID: "t1", tabID: UUID(), isController: true, terminalDescription: .set("x"))]
        #expect(registry.listed().first.map { RemoteTerminalRegistry.name(of: $0.terminal) } == "x")
        f.openTabs = [OpenRemoteTab(pin: "aa11", terminalID: "t1", tabID: UUID(), isController: true, terminalDescription: .cleared)]
        #expect(registry.listed().first.map { RemoteTerminalRegistry.name(of: $0.terminal) } == "zsh")
        f.openTabs = [OpenRemoteTab(pin: "aa11", terminalID: "t1", tabID: UUID(), isController: true)]
        #expect(registry.listed().first.map { RemoteTerminalRegistry.name(of: $0.terminal) } == "old")
    }

    @Test func knownDescriptionReadsTheLastListing() async {
        let f = F()
        defer { f.tearDown() }
        let registry = f.registry()
        var listed = F.terminal("t1")
        listed.description = "deploy"
        f.device()
        f.terminals([listed, F.terminal("t2")])
        await registry.refresh(pins: ["aa11"])
        #expect(registry.knownDescription(pin: "aa11", terminalID: "t1") == "deploy")
        #expect(registry.knownDescription(pin: "aa11", terminalID: "t2") == nil)
        #expect(registry.knownDescription(pin: "bb22", terminalID: "t1") == nil)
    }
}
