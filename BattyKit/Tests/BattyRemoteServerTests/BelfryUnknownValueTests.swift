// BelfryUnknownValueTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// Values a newer Belfry may send that this build doesn't know (#0998, #1003).
nonisolated struct BelfryUnknownValueTests {
    static let me = "mykey"
    static let client = "batty"

    static func terminal(state: TerminalState = .running, creator: TerminalCreator? = .device(name: "This Mac", keyHash: me),
                         kind: TerminalKind = .terminal, policy: ControllerPolicy = .any,
                         attention: AttentionLevel = .none, labels: [String: String] = [:]) -> TerminalInfo {
        TerminalInfo(id: "t1", title: "zsh", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24, state: state,
                     creator: creator, client: client, labels: labels, kind: kind, controllerPolicy: policy,
                     attention: TerminalAttention(level: attention))
    }

    static func access(_ permissions: [String] = ["controlOwn", "observeOthers", "observeLocal"]) -> RemoteServerAccess {
        RemoteServerAccess(server: nil, device: DeviceInfo(deviceName: "This Mac", keyHash: me, permissions: permissions), clientName: client)
    }

    // MARK: - Decoding

    @Test func aTerminalListWithUnknownValuesStillDecodes() throws {
        let json = """
        [{"id":"t1","title":"zsh","createdAt":0,"columns":80,"rows":24,"state":{"suspended":{}},
          "creator":{"type":"relay"},"kind":"service","controllerPolicy":"approved","attention":{"level":"blocked"}},
         {"id":"t2","title":"zsh","createdAt":0,"columns":80,"rows":24,"state":{"running":{}}}]
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let list = try decoder.decode([TerminalInfo].self, from: Data(json.utf8))
        #expect(list.map(\.id) == ["t1", "t2"])
        #expect(list[0].state == .unknown("suspended"))
        #expect(list[0].creator == .unknown(type: "relay"))
        #expect(list[0].kind == .unknown("service"))
        #expect(list[0].controllerPolicy == .unknown("approved"))
        #expect(list[0].attention.level == .unknown("blocked"))
    }

    // MARK: - Unknown kind and state: listed, never attached

    @Test func ownKnownTerminalIsOfferedControlAndObserve() {
        let access = Self.access()
        #expect(access.offers(.control, on: Self.terminal()))
        #expect(access.offers(.observe, on: Self.terminal()))
    }

    @Test func unknownKindIsNotOfferedControlOrObserve() {
        let access = Self.access()
        let terminal = Self.terminal(kind: .unknown("service"))
        #expect(!access.offers(.control, on: terminal))
        #expect(!access.offers(.observe, on: terminal))
        #expect(access.offers(.end, on: terminal))
    }

    @Test func unknownStateIsNotOfferedControlOrObserve() {
        let access = Self.access()
        let terminal = Self.terminal(state: .unknown("suspended"))
        #expect(!access.offers(.control, on: terminal))
        #expect(!access.offers(.observe, on: terminal))
        #expect(!terminal.isAttachable)
        #expect(terminal.isLive)
    }

    @MainActor @Test func unknownStateListsAsRunningNotEnded() {
        let terminal = Self.terminal(state: .unknown("suspended"))
        #expect(RemoteTerminalGroups.classify(terminal, mine: true, openHere: false, endedUnseen: true) == .startedHere)
        let entry = RemoteTerminalRegistry.Listed(server: RemoteRegistryFixture.gordon, terminal: terminal, group: .startedHere, isStale: false)
        #expect(entry.place == .running)
    }

    @MainActor @Test func cliReportsAnUnknownStateAndCreatorByTheirRawNames() {
        let (state, exitCode) = AppStateStore.stateFields(.unknown("suspended"))
        #expect(state == "suspended")
        #expect(exitCode == nil)
        let payload = AppStateStore.remoteTerminalPayload(Self.terminal(state: .unknown("suspended"), creator: .unknown(type: "relay")),
                                                          server: RemoteServerRef(pin: "aa", name: "gordon"), controlledHere: false,
                                                          openTabID: nil, myKeyHash: Self.me, myClient: Self.client)
        #expect(payload.creator == "relay")
        #expect(payload.own == nil)
    }

    @Test func probeOfAnUnknownStateStopsWithoutAttaching() async throws {
        let harness = RemoteTerminalBridgeFixtures.Harness(request: .restore(terminalID: "t1", savedRole: .controller))
        harness.channel.reply(RemoteTerminalBridgeFixtures.listing([RemoteTerminalBridgeFixtures.info(state: .unknown("suspended"))]))
        harness.bridge.start()
        harness.bridge.handleResize(RemoteTerminalBridgeFixtures.grid)
        let stopped = await harness.state {
            if case .stopped(.unavailable) = $0 { return true }
            return false
        }
        #expect(stopped != nil)
        #expect(harness.clock.pendingCount == 0)
        #expect(harness.channel.opens.buffered.isEmpty)
    }

    // MARK: - Unknown creator: someone else

    @Test func unknownCreatorIsNeverOwn() {
        let terminal = Self.terminal(creator: .unknown(type: "relay"))
        #expect(!RemoteTerminalOwnership.isOwn(terminal, myKeyHash: Self.me, myClient: Self.client))
        #expect(RemoteControlInfo.of(terminal, myKeyHash: Self.me, myClient: Self.client).creatorIsMine == false)
        #expect(RemoteSlotOrigin.of(terminal.creator) == .server)
    }

    @Test func unknownCreatorIsObservedOnlyWithObserveOthers() {
        let terminal = Self.terminal(creator: .unknown(type: "relay"))
        #expect(Self.access().offers(.observe, on: terminal))
        #expect(!Self.access().offers(.control, on: terminal))
        #expect(!Self.access(["controlOwn", "observeLocal"]).offers(.observe, on: terminal))
    }

    // MARK: - Unknown policy: restrictive

    @Test func unknownPolicyRestrictsControlToTheCreator() {
        let other = Self.terminal(creator: .device(name: "Mac Studio", keyHash: "theirs"), policy: .unknown("approved"))
        #expect(RemoteControlInfo.of(other, myKeyHash: Self.me, myClient: Self.client).creatorOnlyByOther)
        let anyPolicy = Self.terminal(creator: .device(name: "Mac Studio", keyHash: "theirs"), policy: .any)
        #expect(!RemoteControlInfo.of(anyPolicy, myKeyHash: Self.me, myClient: Self.client).creatorOnlyByOther)
        let labels = ["batty.name": "build", "batty.agent": "claude"]
        #expect(RemoteAgentLabels.of(labels: labels, controllerPolicy: .unknown("approved"))?.creatorOnly == true)
        #expect(RemoteAgentLabels.of(labels: labels, controllerPolicy: .any)?.creatorOnly == false)
    }

    // MARK: - Unknown attention level: needs attention

    @MainActor @Test func unknownAttentionLevelNeedsYou() {
        #expect(RemoteTerminalGroups.needsYou(Self.terminal(attention: .unknown("blocked"))))
        #expect(!RemoteTerminalGroups.needsYou(Self.terminal(attention: .none)))
        #expect(RemoteTerminalRegistry.Listed(server: RemoteRegistryFixture.gordon, terminal: Self.terminal(attention: .unknown("blocked")), group: .other, isStale: false).place == .needsYou)
    }

    // MARK: - Unknown limit scope

    @Test func unknownLimitScopeSaysALimitWasReached() {
        let refusal = BelfryLimitRefusal.terminalLimit(limit: 3, active: 3, scope: .unknown("client"), usage: RemoteTerminalErrorFixtures.usage)
        let error = RemoteTerminalError(.belfry(.limit(refusal)), operation: .create, serverName: "gordon")
        #expect(error.kind == .serverTerminalLimit)
        #expect(error.category == .limitReached)
        #expect(error.message.contains("3"))
        #expect(error.message.contains("gordon"))
    }
}
