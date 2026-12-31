// RemoteTerminalOwnershipTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

nonisolated struct RemoteTerminalOwnershipTests {
    static let myKey = "k1"
    static let otherKey = "ff"

    private func info(
        creator: TerminalCreator?, client: String?, controller: String? = nil, controlledBy: TerminalCreator? = nil, state: TerminalState = .running,
        parent: String? = nil, labels: [String: String] = [:]
    ) -> TerminalInfo {
        TerminalInfo(
            id: "t", title: "zsh", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24,
            controller: controller, controlledBy: controlledBy, state: state, creator: creator, client: client, labels: labels, parent: parent)
    }

    private func isOwn(_ info: TerminalInfo, myKeyHash: String? = myKey, myClient: String = "batty") -> Bool {
        RemoteTerminalOwnership.isOwn(info, myKeyHash: myKeyHash, myClient: myClient)
    }

    @Test func ownKeyAndOwnClientIsOwn() {
        #expect(isOwn(info(creator: .device(name: "Mac", keyHash: Self.myKey), client: "batty")))
        #expect(isOwn(info(creator: .device(name: "Mac", keyHash: Self.myKey), client: "batty-beta"), myClient: "batty-beta"))
    }

    @Test func ownKeyAndNilClientIsOwn() {
        #expect(isOwn(info(creator: .device(name: "Mac", keyHash: Self.myKey), client: nil)))
    }

    @Test func ownKeyAndOtherClientIsNotOwn() {
        #expect(!isOwn(info(creator: .device(name: "Mac", keyHash: Self.myKey), client: "agora")))
        #expect(!isOwn(info(creator: .device(name: "Mac", keyHash: Self.myKey), client: "batty-beta"), myClient: "batty"))
    }

    @Test func otherKeyWithOwnClientIsNotOwn() {
        #expect(!isOwn(info(creator: .device(name: "Mac", keyHash: Self.otherKey), client: "batty")))
        #expect(!isOwn(info(creator: .device(name: "Mac", keyHash: Self.otherKey), client: nil)))
    }

    /// Any program on the server can take the name.
    @Test(arguments: ["batty", "batty-beta"], [myKey, nil])
    func aLocalClientWithThisAppsNameIsNotOwn(name: String, key: String?) {
        let local = info(creator: .local(client: name), client: name)
        #expect(!isOwn(local, myKeyHash: key, myClient: name))
        #expect(!RemoteTerminalOwnership.isReconnectable(local, myKeyHash: key, myClient: name))
        #expect(!RemoteTerminalOwnership.listsAsDisconnected(local, myKeyHash: key, myClient: name, shownHere: false))
        #expect(!RemoteTerminalOwnership.mayControl(local, myKeyHash: key, myClient: name, agreed: true))
        #expect(RemoteControlInfo.of(local, myKeyHash: key, myClient: name).creatorIsMine == false)
    }

    @Test func localCreatorWithOtherClientIsNotOwn() {
        #expect(!isOwn(info(creator: .local(client: "kolo"), client: "kolo")))
        #expect(!isOwn(info(creator: .local(client: "batty-beta"), client: "batty-beta"), myClient: "batty"))
    }

    @Test func nilCreatorOrNilKeyHashIsNotOwn() {
        #expect(!isOwn(info(creator: nil, client: "batty")))
        #expect(!isOwn(info(creator: nil, client: nil)))
        #expect(!isOwn(info(creator: .device(name: "Mac", keyHash: Self.myKey), client: "batty"), myKeyHash: nil))
    }

    // MARK: - Made in another terminal (#1234)

    static let slotLabels = [ProjectSlotRequest.projectLabel: "p1", ProjectSlotRequest.slotLabel: "0.0"]

    @Test(arguments: ["batty", nil, "belfry"], [[:], slotLabels])
    func aTerminalWithAParentIsNeverOwn(client: String?, labels: [String: String]) {
        for creator in [TerminalCreator.device(name: "Mac", keyHash: Self.myKey), .local(client: "batty")] {
            let child = info(creator: creator, client: client, parent: "t0", labels: labels)
            #expect(!isOwn(child))
            #expect(!RemoteTerminalOwnership.isReconnectable(child, myKeyHash: Self.myKey, myClient: "batty"))
            #expect(!listsAsDisconnected(child))
            #expect(ObservedSlot.of(child, myKeyHash: Self.myKey, myClient: "batty") == nil)
            #expect(RemoteControlInfo.of(child, myKeyHash: Self.myKey, myClient: "batty").mayControl == false)
        }
        // The user's own Allow still counts.
        let mine = info(creator: .device(name: "Mac", keyHash: Self.myKey), client: client, parent: "t0", labels: labels)
        #expect(mayControl(mine, agreed: true))
        #expect(RemoteControlInfo.of(mine, myKeyHash: Self.myKey, myClient: "batty", agreed: true).mayControl == true)
    }

    /// A server from before Belfry 0208 leaves `parent` out, and everything is as it was.
    @Test func aServerWithoutParentsDecodes() throws {
        let sent = info(creator: .device(name: "Mac", keyHash: Self.myKey), client: nil, labels: Self.slotLabels)
        let json = try BelfryJSON.encoder().encode(sent)
        #expect(!String(decoding: json, as: UTF8.self).contains("parent"))
        let read = try BelfryJSON.decoder().decode(TerminalInfo.self, from: json)
        #expect(read.parent == nil && read.placementLabels == Self.slotLabels)
        #expect(isOwn(read))
    }

    @Test func aTerminalWithAParentHasNoPlaceInAProject() {
        let labels = Self.slotLabels.merging(["role": "agent"]) { $1 }
        for creator in [TerminalCreator.device(name: "Mac", keyHash: Self.myKey), .local(client: "belfry")] {
            #expect(info(creator: creator, client: nil, parent: "t0", labels: labels).placementLabels == ["role": "agent"])
        }
    }

    /// The server checks a device's key; anything else is only a claim.
    @Test func onlyADevicesTerminalHasAPlaceInAProject() {
        let labels = Self.slotLabels.merging(["role": "agent", "belfry.project": "p", "belfry.slot": "s"]) { $1 }
        for key in [Self.myKey, Self.otherKey] {
            #expect(info(creator: .device(name: "Mac", keyHash: key), client: "batty", labels: labels).placementLabels == labels)
        }
        for creator in [TerminalCreator.local(client: "batty"), .local(client: "belfry"), .unknown(type: "relay"), nil] {
            #expect(info(creator: creator, client: "batty", labels: labels).placementLabels == ["role": "agent"])
        }
    }

    // MARK: - Agreed (#1234)

    @Test func startedFromMineNeedsAParentAndThisKey() {
        func started(_ creator: TerminalCreator?, parent: String? = "t0", key: String? = Self.myKey) -> Bool {
            RemoteTerminalOwnership.isStartedFromMine(info(creator: creator, client: "belfry", parent: parent, labels: Self.slotLabels), myKeyHash: key)
        }
        let mine = TerminalCreator.device(name: "Mac", keyHash: Self.myKey)
        #expect(started(mine))
        #expect(!started(mine, parent: nil))
        #expect(!started(mine, key: nil))
        #expect(!started(.device(name: "Mac", keyHash: "ffee")))
        #expect(!started(.local(client: "batty")))
        #expect(!started(.unknown(type: "robot")))
        #expect(!started(nil))
        #expect(!started(nil, key: nil))
    }

    private func mayControl(_ info: TerminalInfo, myKeyHash: String? = myKey, agreed: Bool) -> Bool {
        RemoteTerminalOwnership.mayControl(info, myKeyHash: myKeyHash, myClient: "batty", agreed: agreed)
    }

    @Test func anAgreedTerminalOfThisKeyMayBeControlledButIsNotOwn() {
        let others = info(creator: .device(name: "Mac", keyHash: Self.myKey), client: "belfry")
        #expect(mayControl(others, agreed: true))
        #expect(!mayControl(others, agreed: false))
        #expect(!isOwn(others))
        let own = info(creator: .device(name: "Mac", keyHash: Self.myKey), client: "batty")
        #expect(mayControl(own, agreed: false))
        #expect(mayControl(own, agreed: true))
    }

    @Test func agreeingDoesNotReachAnotherKeysTerminal() {
        #expect(!mayControl(info(creator: .device(name: "Mac", keyHash: Self.otherKey), client: "batty"), agreed: true))
        #expect(!mayControl(info(creator: .local(client: "belfry"), client: "belfry"), agreed: true))
        #expect(!mayControl(info(creator: nil, client: "batty"), agreed: true))
        #expect(!mayControl(info(creator: .device(name: "Mac", keyHash: Self.myKey), client: "belfry"), myKeyHash: nil, agreed: true))
    }

    @Test func anAgreedTerminalIsNeverListedAsDisconnected() {
        let others = candidate(client: "belfry")
        #expect(mayControl(others, agreed: true))
        #expect(!listsAsDisconnected(others))
        #expect(!RemoteTerminalOwnership.isReconnectable(others, myKeyHash: Self.myKey, myClient: "batty"))
    }

    @Test func disconnectedWhenNoControllerOrControlledByOwnKey() {
        let free = info(creator: .device(name: "Mac", keyHash: Self.myKey), client: "batty")
        #expect(RemoteTerminalOwnership.isDisconnected(free, myKeyHash: Self.myKey, myClient: "batty"))
        #expect(RemoteTerminalOwnership.isDisconnected(free, myKeyHash: nil, myClient: "batty"))
        let stale = info(
            creator: .device(name: "Mac", keyHash: Self.myKey), client: "batty",
            controller: "This Mac", controlledBy: .device(name: "This Mac", keyHash: Self.myKey))
        #expect(RemoteTerminalOwnership.isDisconnected(stale, myKeyHash: Self.myKey, myClient: "batty"))
    }

    @Test func notDisconnectedWhenAnotherClientControls() {
        let byOtherDevice = info(
            creator: .device(name: "Mac", keyHash: Self.myKey), client: "batty",
            controller: "MacBook Pro", controlledBy: .device(name: "MacBook Pro", keyHash: Self.otherKey))
        #expect(!RemoteTerminalOwnership.isDisconnected(byOtherDevice, myKeyHash: Self.myKey, myClient: "batty"))
        let byServerUser = info(creator: .device(name: "Mac", keyHash: Self.myKey), client: "batty", controller: "belfry attach")
        #expect(!RemoteTerminalOwnership.isDisconnected(byServerUser, myKeyHash: Self.myKey, myClient: "batty"))
        let staleWithoutKey = info(
            creator: .device(name: "Mac", keyHash: Self.myKey), client: "batty",
            controller: "This Mac", controlledBy: .device(name: "This Mac", keyHash: Self.myKey))
        #expect(!RemoteTerminalOwnership.isDisconnected(staleWithoutKey, myKeyHash: nil, myClient: "batty"))
    }

    @Test func reconnectableNeedsOwnAndRunning() {
        let mine = TerminalCreator.device(name: "Mac", keyHash: Self.myKey)
        #expect(RemoteTerminalOwnership.isReconnectable(info(creator: mine, client: "batty"), myKeyHash: Self.myKey, myClient: "batty"))
        #expect(!RemoteTerminalOwnership.isReconnectable(info(creator: mine, client: "batty", state: .exited(code: 0)), myKeyHash: Self.myKey, myClient: "batty"))
        #expect(!RemoteTerminalOwnership.isReconnectable(info(creator: mine, client: "agora"), myKeyHash: Self.myKey, myClient: "batty"))
        #expect(!RemoteTerminalOwnership.isReconnectable(
            info(creator: .device(name: "MBP", keyHash: Self.otherKey), client: "batty"), myKeyHash: Self.myKey, myClient: "batty"))
    }

    @Test func slotOriginFromCreator() {
        #expect(RemoteSlotOrigin.of(.device(name: "MacBook Pro", keyHash: Self.otherKey)) == .device(name: "MacBook Pro"))
        #expect(RemoteSlotOrigin.of(.local(client: "kolo")) == .server)
        #expect(RemoteSlotOrigin.of(nil) == .server)
    }

    // MARK: - Disconnected (#0947)

    private func candidate(
        _ id: String = "t", creator: TerminalCreator? = .device(name: "Mac", keyHash: myKey), client: String? = "batty", controller: String? = nil,
        controlledBy: TerminalCreator? = nil, stream: String? = nil, state: TerminalState = .running, purpose: TerminalPurpose = .interactive,
        createdAt: Date = Date(timeIntervalSince1970: 0), lastOutputAt: Date? = nil, lastInputAt: Date? = nil
    ) -> TerminalInfo {
        TerminalInfo(
            id: id, title: "zsh", createdAt: createdAt, lastOutputAt: lastOutputAt, columns: 80, rows: 24, controller: controller,
            controlledBy: controlledBy, state: state, creator: creator, client: client, purpose: purpose, lastInputAt: lastInputAt, controllerStream: stream)
    }

    private func listsAsDisconnected(_ info: TerminalInfo, shownHere: Bool = false) -> Bool {
        RemoteTerminalOwnership.listsAsDisconnected(info, myKeyHash: Self.myKey, myClient: "batty", shownHere: shownHere)
    }

    @Test func listsAsDisconnectedNeedsInteractiveOwnRunningUncontrolledUnshown() {
        #expect(listsAsDisconnected(candidate()))
        #expect(listsAsDisconnected(candidate(controller: "Mac", controlledBy: .device(name: "Mac", keyHash: Self.myKey))))
        let held = { candidate(controller: "Mac", controlledBy: .device(name: "Mac", keyHash: Self.myKey), stream: $0) }
        #expect(listsAsDisconnected(held(ControllerStreamName.of(GatewayStreamName.of(terminalID: "t", client: "batty")))))
        // `belfry control` has it.
        #expect(!listsAsDisconnected(held(RunMemberControlFixtures.otherStream)))
        #expect(!listsAsDisconnected(candidate(), shownHere: true))
        #expect(!listsAsDisconnected(candidate(purpose: .agent)))
        #expect(!listsAsDisconnected(candidate(state: .exited(code: 0))))
        #expect(!listsAsDisconnected(candidate(controller: "Joe", controlledBy: .device(name: "Joe", keyHash: Self.otherKey))))
        #expect(!listsAsDisconnected(candidate(creator: .device(name: "Joe", keyHash: Self.otherKey))))
        #expect(!listsAsDisconnected(candidate(client: "agora")))
    }

    @Test func newestDisconnectedPrefersInputThenOutputThenCreated() {
        let t0 = Date(timeIntervalSince1970: 1000)
        let pick = { (list: [TerminalInfo]) in RemoteTerminalOwnership.newestDisconnected(list) { $0 }?.id }
        #expect(pick([]) == nil)
        #expect(pick([
            candidate("output", lastOutputAt: t0.addingTimeInterval(50)),
            candidate("input", lastOutputAt: t0.addingTimeInterval(500), lastInputAt: t0.addingTimeInterval(60)),
        ]) == "input")
        #expect(pick([
            candidate("created", createdAt: t0.addingTimeInterval(10)),
            candidate("output", lastOutputAt: t0.addingTimeInterval(5)),
        ]) == "created")
        #expect(pick([candidate("b", createdAt: t0), candidate("a", createdAt: t0)]) == "a")
    }

    @Test func newestFirstMatchesNewestDisconnected() {
        let t0 = Date(timeIntervalSince1970: 1000)
        let list = [
            candidate("created", createdAt: t0.addingTimeInterval(10)),
            candidate("b", createdAt: t0),
            candidate("input", lastOutputAt: t0.addingTimeInterval(500), lastInputAt: t0.addingTimeInterval(60)),
            candidate("output", lastOutputAt: t0.addingTimeInterval(50)),
            candidate("a", createdAt: t0),
        ]
        let sorted = RemoteTerminalOwnership.newestFirst(list) { $0 }.map(\.id)
        #expect(sorted == ["input", "output", "created", "a", "b"])
        #expect(sorted.first == RemoteTerminalOwnership.newestDisconnected(list) { $0 }?.id)
        #expect(RemoteTerminalOwnership.newestFirst([TerminalInfo]()) { $0 }.isEmpty)
    }
}
