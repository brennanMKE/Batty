// RemoteRunMemberRestoreTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import HostProtocol
import Testing

/// A Tab of a running Project that comes back from the layout at a launch (#1132).
nonisolated struct RemoteRunMemberRestoreTests {
    typealias Member = RemoteRunMemberTabTests
    typealias Harness = Member.Harness
    typealias Base = RemoteTerminalBridgeTests
    typealias Info = RunMemberControlFixtures

    /// The role the next launch restores the Tab with.
    private func saved(_ harness: Harness) -> TerminalRole? { harness.bridge.persistedRecord?.role }

    /// Live in the role of the first attach, on screen or still unshown.
    private func live(_ harness: Harness, isShown: Bool) async throws -> FakeRemoteChannel.Open {
        if isShown { return try await harness.live() }
        let open = try await harness.listen()
        open.replay("$ ")
        await harness.bridge.pendingControlLookup?.value
        return open
    }

    // MARK: - Who gets control

    @Test func aRelaunchShowsAnotherMacsTerminal() async throws {
        for role in [TerminalRole.controller, .observer] {
            let harness = Harness(Info.info(creator: Member.otherMacs, client: "batty", holder: Info.otherKey), restored: role)
            let open = try await harness.live()
            #expect(open.terminalID == "t1" && open.role == .observer)
            #expect(harness.connection == .live(.observer))
            #expect(harness.offer == .takeControl)
            #expect(!harness.sent(RemoteRunMemberTabFixtures.isWrite))
        }
    }

    @Test(arguments: [true, false])
    func aFreeOneIsControlledAgain(isShown: Bool) async throws {
        for creator in [Member.otherMacs, .device(name: "This Mac", keyHash: Info.myKey), .local(client: "belfry")] {
            let harness = Harness(Info.info(creator: creator, client: "batty-beta"), restored: .controller)
            let open = try await live(harness, isShown: isShown)
            #expect(open.role == .controller && open.ifUncontrolled)
            #expect(harness.connection == .live(.controller))
            #expect(saved(harness) == .controller)
        }
    }

    /// `belfry` has this Mac's key, and an older one doesn't name its stream: a server lets either
    /// take control from the other.
    @Test func theOtherAppOfThisMacKeepsControl() async throws {
        let harness = Harness(Info.info(client: "batty-beta", holder: Info.myKey), restored: .controller)
        let open = try await harness.live()
        #expect(open.role == .observer)
        #expect(harness.offer == .takeControl)
        // It isn't this Tab's own old stream after all.
        await harness.clock.advance(by: .seconds(46))
        #expect(saved(harness) == .observer)
        harness.serve(Info.info(client: "batty-beta"))
        open.events(.frame(.control(.uncontrolled)))
        await harness.bridge.pendingAttach?.value
        #expect(harness.channel.opens.buffered.isEmpty)
        #expect(saved(harness) == .observer)
        #expect(try await harness.reopened(open).role == .observer)
    }

    @Test func theOtherAppKeepsControlFromAnUnshownTabToo() async throws {
        let harness = Harness(Info.info(client: "batty-beta", holder: Info.myKey), restored: .controller)
        #expect(try await live(harness, isShown: false).role == .observer)
        harness.bridge.handleResize(RemoteTerminalBridgeFixtures.grid)
        #expect(try await harness.nextOpen().role == .observer)
        await harness.clock.advance(by: .seconds(46))
        #expect(saved(harness) == .observer)
    }

    @Test func controlTakenByAnotherMacIsNotTakenBack() async throws {
        let harness = Harness(Info.info(holder: Info.otherKey), restored: .controller)
        let open = try await harness.live()
        #expect(open.role == .observer)
        #expect(saved(harness) == .observer)
        harness.serve(Info.info())
        open.events(.frame(.control(.uncontrolled)))
        await harness.bridge.pendingAttach?.value
        #expect(harness.channel.opens.buffered.isEmpty)
        #expect(try await harness.reopened(open).role == .observer)
    }

    /// It took control between the server's list and the attach.
    @Test func anAttachRefusedAsControlledGivesUpTheSavedControl() async throws {
        let harness = Harness(restored: .controller)
        try await harness.start().events(.ended(.controlled, terminal: nil))
        let second = try await harness.nextOpen()
        #expect(second.role == .observer)
        second.replay("$ ")
        #expect(saved(harness) == .observer)
        #expect(try await harness.reopened(second).role == .observer)
    }

    /// Nobody has looked at the Tab, so it asks once more at its first showing.
    @Test(arguments: [true, false])
    func anUnshownTabKeepsItsControlUntilItIsShown(isFree: Bool) async throws {
        let harness = Harness(Info.info(holder: Info.otherKey), restored: .controller)
        #expect(try await live(harness, isShown: false).role == .observer)
        await harness.clock.advance(by: .seconds(600))
        #expect(saved(harness) == .controller)
        if isFree { harness.serve(Info.info()) }
        harness.bridge.handleResize(RemoteTerminalBridgeFixtures.grid)
        let shown = try await harness.nextOpen()
        #expect(shown.role == (isFree ? .controller : .observer))
        shown.replay("$ ")
        #expect(saved(harness) == shown.role)
    }

    /// Only once somebody else has it does a second Tab here stop asking for it.
    @Test func ofTwoTabsHereOneIsSavedWithControl() async throws {
        let controls = RemoteControlRegistry()
        let tabHere = FakeControlHolder(Base.claim("t1"))
        controls.register(tabHere)
        let harness = Harness(controls: controls, restored: .controller)
        #expect(try await harness.live().role == .observer)
        #expect(tabHere.yieldCount == 0)
        #expect(saved(harness) == .observer)
        withExtendedLifetime(tabHere) {}
    }

    @Test(arguments: [true, false])
    func aTabThatWatchedStillWatches(isShown: Bool) async throws {
        let harness = Harness(restored: .observer)
        #expect(saved(harness) == .observer)
        let open = try await live(harness, isShown: isShown)
        #expect(open.role == .observer)
        #expect(harness.offer == .takeControl)
        if !isShown {
            harness.bridge.handleResize(RemoteTerminalBridgeFixtures.grid)
            #expect(try await harness.nextOpen().role == .observer)
        }
        #expect(saved(harness) == .observer)
    }

    @Test(arguments: [true, false])
    func anAgentsTerminalIsOnlyWatched(isShown: Bool) async throws {
        let agent = [RemoteAgentLabels.nameKey: "ios-build", RemoteAgentLabels.agentKey: "claude"]
        for info in [Info.info(parent: "t0"), Info.info(labels: agent), Info.info(policy: .creatorOnly, parent: "t0")] {
            let harness = Harness(info, restored: .controller)
            #expect(try await live(harness, isShown: isShown).role == .observer)
            #expect(saved(harness) == .observer)
        }
    }

    @Test func onceItHasControlItFollowsTheRuleOfEveryRunMember() async throws {
        let demoted = Harness(restored: .controller)
        try await demoted.live().events(.frame(.role(.observer)))
        #expect(saved(demoted) == .observer)
        let released = Harness(restored: .controller)
        try await released.live().events(.ended(Base.detached, terminal: nil))
        #expect(saved(released) == .observer)
        let handedBack = Harness(restored: .controller)
        _ = try await handedBack.live()
        handedBack.bridge.observeOnly()
        let watching = try await handedBack.nextOpen()
        watching.replay("$ ")
        #expect(watching.role == .observer && saved(handedBack) == .observer)
        #expect(try await handedBack.reopened(watching).role == .observer)
    }

    // MARK: - Streams with names (#1306)

    /// Batty crashed, and the server still counts its stream. An unshown Tab needs control for the
    /// requests of programs, so it doesn't wait until it is shown.
    @Test(arguments: [true, false])
    func itsOwnOldStreamIsTakenAtOnce(isShown: Bool) async throws {
        let harness = Harness(Info.info(holder: Info.myKey, stream: Info.ownStream), restored: .controller)
        let open = try await live(harness, isShown: isShown)
        #expect(open.role == .controller && open.ifUncontrolled)
        #expect(harness.connection == .live(.controller) && saved(harness) == .controller)
    }

    @Test(arguments: [true, false])
    func anotherProgramOfThisMacKeepsControl(isShown: Bool) async throws {
        let harness = Harness(Info.info(holder: Info.myKey, stream: Info.otherStream), restored: .controller)
        let open = try await live(harness, isShown: isShown)
        #expect(open.role == .observer)
        // As for another Mac: a Tab that nobody has looked at asks once more.
        #expect(saved(harness) == (isShown ? .observer : .controller))
        harness.serve(Info.info())
        open.events(.frame(.control(.uncontrolled)))
        await harness.bridge.pendingAttach?.value
        #expect(harness.channel.opens.buffered.isEmpty)
    }

    @Test func oneThatWatchedLeavesItsAppsOldStreamAlone() async throws {
        let harness = Harness(Info.info(holder: Info.myKey, stream: Info.ownStream), restored: .observer)
        #expect(try await harness.live().role == .observer)
        #expect(saved(harness) == .observer)
    }

    // MARK: - Its own old stream, without a name

    /// Batty crashed or lost the network, so the server still counts the stream from before.
    @Test func ownOldStreamGetsItsControlBackWhenItIsGone() async throws {
        let harness = Harness(Info.info(holder: Info.myKey), restored: .controller)
        let open = try await harness.live()
        #expect(open.role == .observer)
        // Quit again meanwhile: the next launch asks too.
        #expect(saved(harness) == .controller)
        harness.serve(Info.info())
        open.events(.frame(.control(.uncontrolled)))
        let second = try await harness.nextOpen()
        #expect(second.role == .controller && second.ifUncontrolled)
        second.replay("$ ", start: 2)
        #expect(harness.connection == .live(.controller))
        #expect(saved(harness) == .controller)
    }

    /// The word that nobody has control was lost with the connection.
    @Test func aDropWhileItWaitsForTheOldStreamLosesNothing() async throws {
        let harness = Harness(Info.info(holder: Info.myKey), restored: .controller)
        let open = try await harness.live()
        harness.serve(Info.info())
        let second = try await harness.reopened(open)
        #expect(second.role == .controller && second.ifUncontrolled)
    }

    @Test func aQuestionThatFailsThenLeavesTheControlSaved() async throws {
        let harness = Harness(Info.info(holder: Info.myKey), restored: .controller)
        let open = try await harness.live()
        harness.channel.reply { _ in .failure(RemoteTerminalEndedOutputTests.lost) }
        open.events(.frame(.control(.uncontrolled)))
        await harness.bridge.pendingAttach?.value
        #expect(harness.channel.opens.buffered.isEmpty)
        #expect(harness.connection == .live(.observer))
        await harness.clock.advance(by: .seconds(60))
        #expect(saved(harness) == .controller)
    }

    /// Unshown for minutes, and the server goes away as it is shown.
    @Test func aServerThatGoesAwayAtTheFirstShowingLeavesTheControlSaved() async throws {
        let harness = Harness(Info.info(holder: Info.myKey), restored: .controller)
        _ = try await live(harness, isShown: false)
        await harness.clock.advance(by: .seconds(600))
        harness.channel.reply { _ in .failure(RemoteTerminalEndedOutputTests.lost) }
        harness.bridge.handleResize(RemoteTerminalBridgeFixtures.grid)
        await harness.bridge.pendingAttach?.value
        #expect(harness.channel.opens.buffered.isEmpty)
        #expect(saved(harness) == .controller)
    }

    /// The server says who has control only when that changes, so this isn't the old stream.
    @Test(arguments: [Info.otherKey, Info.myKey, ""])
    func controlTakenWhileItWaitsIsNotTakenBack(key: String) async throws {
        for drops in [false, true] {
            let harness = Harness(Info.info(holder: Info.myKey), restored: .controller)
            let open = try await harness.live()
            open.events(.frame(.control(TerminalControl(controller: "Somebody", controlledBy: key.isEmpty ? nil : .device(name: "Somebody", keyHash: key)))))
            #expect(saved(harness) == .observer)
            harness.serve(Info.info())
            if drops {
                #expect(try await harness.reopened(open).role == .observer)
            } else {
                open.events(.frame(.control(.uncontrolled)))
                await harness.bridge.pendingAttach?.value
                #expect(harness.channel.opens.buffered.isEmpty)
                #expect(harness.connection == .live(.observer))
            }
            #expect(saved(harness) == .observer)
        }
    }

    /// The Tab never heard what became of the stream that had control.
    @Test func aServerThatGoesAwayWhileItWaitsLeavesTheControlSaved() async throws {
        let harness = Harness(Info.info(holder: Info.myKey), restored: .controller)
        let open = try await harness.live()
        harness.channel.reply { _ in .failure(RemoteTerminalEndedOutputTests.lost) }
        open.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        for wait in [1, 2, 4, 8, 16] { try await harness.pass(wait) }
        #expect(await harness.states.next { $0.connection == .unreachable } != nil)
        await harness.clock.advance(by: .seconds(3600))
        #expect(saved(harness) == .controller)
        harness.serve(Info.info())
        #expect(harness.bridge.serverAnswered {})
        let second = try await harness.nextOpen()
        #expect(second.role == .controller && second.ifUncontrolled)
    }

    /// Asleep it hears nothing, so that time doesn't make it another app's control.
    @Test func aSleepWhileItWaitsLeavesTheControlSaved() async throws {
        let harness = Harness(Info.info(holder: Info.myKey), restored: .controller)
        let open = try await harness.live()
        await harness.clock.sleepMac(for: .seconds(3600))
        #expect(saved(harness) == .controller)
        harness.serve(Info.info())
        #expect(try await harness.reopened(open).role == .controller)
    }

    /// A frozen server keeps the connection, and drops the old stream only some time after it goes on.
    @Test(arguments: [true, false])
    func aServerThatStandsStillWhileItWaitsGivesControlBack(isOwnOldStream: Bool) async throws {
        let harness = Harness(Info.info(holder: Info.myKey), restored: .controller)
        let open = try await harness.live()
        await harness.clock.advance(by: .seconds(10))
        open.events(.silence(true))
        await harness.clock.advance(by: .seconds(60))
        #expect(saved(harness) == .controller)
        open.events(.silence(false))
        await harness.clock.advance(by: .seconds(isOwnOldStream ? 30 : 46))
        // Whoever still has it by now is the other app.
        #expect(saved(harness) == (isOwnOldStream ? .controller : .observer))
        harness.serve(Info.info())
        open.events(.frame(.control(.uncontrolled)))
        if isOwnOldStream {
            let second = try await harness.nextOpen()
            #expect(second.role == .controller && second.ifUncontrolled)
        } else {
            await harness.bridge.pendingAttach?.value
            #expect(harness.channel.opens.buffered.isEmpty)
            #expect(harness.connection == .live(.observer))
        }
    }

    /// The helper notices only up to 20 s later that a server stands still, so one that froze
    /// within the 45 s can be said to be silent after them. Later it isn't this Tab's stream.
    @Test(arguments: [(46.0, true), (64, true), (66, false)])
    func aServerThatFrozeInTimeIsNoticedLater(after seconds: Double, waits: Bool) async throws {
        let harness = Harness(Info.info(holder: Info.myKey), restored: .controller)
        let open = try await harness.live()
        await harness.clock.advance(by: .seconds(seconds))
        open.events(.silence(true))
        #expect(saved(harness) == (waits ? .controller : .observer))
        await harness.clock.advance(by: .seconds(60))
        open.events(.silence(false))
        harness.serve(Info.info())
        open.events(.frame(.control(.uncontrolled)))
        if waits {
            let second = try await harness.nextOpen()
            #expect(second.role == .controller && second.ifUncontrolled)
        } else {
            await harness.bridge.pendingAttach?.value
            #expect(harness.channel.opens.buffered.isEmpty)
        }
    }

    /// The silence ends with the connection, long after the 45 s: whose control it was stays unknown.
    @Test func aConnectionLostInTheSilenceLeavesTheControlSaved() async throws {
        let harness = Harness(Info.info(holder: Info.myKey), restored: .controller)
        let open = try await harness.live()
        open.events(.silence(true))
        await harness.clock.advance(by: .seconds(120))
        harness.serve(Info.info())
        open.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        #expect(saved(harness) == .controller)
        try await harness.pass(1)
        let second = try await harness.nextOpen()
        #expect(second.role == .controller && second.ifUncontrolled)
    }

    /// Another Mac's control ends the wait, also right after the server goes on.
    @Test func controlTakenAfterTheServerStoodStillIsNotTakenBack() async throws {
        let harness = Harness(Info.info(holder: Info.myKey), restored: .controller)
        let open = try await harness.live()
        open.events(.silence(true))
        open.events(.frame(.control(TerminalControl(controller: "Somebody", controlledBy: .device(name: "Somebody", keyHash: Info.otherKey)))))
        #expect(saved(harness) == .observer)
        open.events(.silence(false))
        harness.serve(Info.info())
        open.events(.frame(.control(.uncontrolled)))
        await harness.bridge.pendingAttach?.value
        #expect(harness.channel.opens.buffered.isEmpty)
        #expect(saved(harness) == .observer)
    }

    /// A first try to listen found the terminal in use, and the Tab is shown before or after it failed.
    @Test(arguments: [true, false])
    func theOtherAppKeepsControlAfterAFirstTryToListen(fails: Bool) async throws {
        let harness = Harness(Info.info(client: "batty-beta", holder: Info.myKey), restored: .controller)
        let listening = try await harness.listen()
        #expect(listening.role == .observer)
        if fails {
            listening.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
            #expect(await harness.outcomes.next() == .unreachable)
        }
        harness.bridge.handleResize(RemoteTerminalBridgeFixtures.grid)
        let open = try await harness.nextOpen()
        #expect(open.role == .observer)
        open.replay("$ ")
        await harness.bridge.pendingControlLookup?.value
        #expect(saved(harness) == .controller)
        await harness.clock.advance(by: .seconds(46))
        #expect(saved(harness) == .observer)
        harness.serve(Info.info(client: "batty-beta"))
        #expect(try await harness.reopened(open).role == .observer)
    }

    // MARK: - No answer

    enum NoAnswer: CaseIterable {
        case away, signIn, notPaired, noList

        var error: GatewayCallError {
            switch self {
            case .away: RemoteTerminalEndedOutputTests.lost
            case .signIn: .signInRequired(GatewaySignInNeeded(account: RemoteTerminalErrorFixtures.account, serverName: "gordon", recent: false, appUnavailable: false))
            case .notPaired: .notPaired(pin: RemoteTerminalBridgeFixtures.server.pin)
            case .noList: .belfry(.http(status: 403, message: "no"))
            }
        }
    }

    @Test(arguments: NoAnswer.allCases)
    func controlIsStillSavedAfterLaunchesWithTheServerAway(_ why: NoAnswer) async throws {
        for wasController in [true, false] {
            var role: TerminalRole = wasController ? .controller : .observer
            for launch in 0..<4 {
                let harness = Harness(restored: role)
                harness.channel.reply { call in
                    if case .device = call, why == .noList { return .success(.device(Info.device())) }
                    return .failure(why.error)
                }
                harness.bridge.start()
                if launch.isMultiple(of: 2) {
                    harness.bridge.handleResize(RemoteTerminalBridgeFixtures.grid)
                } else {
                    harness.bridge.listen { [outcomes = harness.outcomes] in outcomes.put($0) }
                }
                await harness.bridge.pendingAttach?.value
                // Without the right to list, the server still lets it watch.
                #expect(harness.channel.opens.buffered.allSatisfy { $0.role == .observer } && harness.channel.opens.buffered.isEmpty == (why != .noList))
                #expect(!harness.sent(RemoteRunMemberTabFixtures.isWrite))
                role = try #require(saved(harness))
                harness.bridge.detach()
            }
            #expect(role == (wasController ? .controller : .observer))
            #expect(try await Harness(restored: role).live().role == role)
        }
    }

    @Test func itComesBackWithControlWhenTheServerAnswers() async throws {
        let harness = Harness(restored: .controller)
        harness.channel.reply { _ in .failure(RemoteTerminalEndedOutputTests.lost) }
        harness.bridge.start()
        harness.bridge.handleResize(RemoteTerminalBridgeFixtures.grid)
        for wait in [1, 2, 4, 8, 16] { try await harness.pass(wait) }
        #expect(await harness.states.next { $0.connection == .unreachable } != nil)
        #expect(saved(harness) == .controller)
        harness.serve(Info.info())
        #expect(harness.bridge.serverAnswered {})
        #expect(try await harness.nextOpen().role == .controller)
    }

    // MARK: - Nothing starts, and nothing ends

    @Test func aRestoredOneNeverCreates() async throws {
        for isShown in [true, false] {
            let harness = Harness(nil, restored: .controller)
            harness.bridge.start()
            if !isShown {
                harness.bridge.listen { [outcomes = harness.outcomes] in outcomes.put($0) }
                #expect(await harness.outcomes.next() == .over)
            }
            harness.bridge.handleResize(RemoteTerminalBridgeFixtures.grid)
            #expect(await harness.states.next { $0.connection == .stopped(.gone) } != nil)
            // It keeps its Tab until its end was seen.
            #expect(harness.bridge.persistedRecord?.terminalID == "t1")
            harness.bridge.retryNow()
            harness.bridge.networkAvailable(trigger: .network)
            harness.bridge.close()
            #expect(harness.channel.opens.buffered.isEmpty)
            #expect(!harness.sent(RemoteRunMemberTabFixtures.isWrite))
        }
    }

    @Test func whatRangWhileBattyWasClosedIsTold() async throws {
        let old = "$ make\u{07}"
        for role in [TerminalRole.controller, .observer] {
            let harness = Harness(restored: role, alertsReportedTo: UInt64(old.utf8.count))
            let open = try await harness.listen()
            #expect(harness.reports.buffered.isEmpty)
            open.replay(old + "\u{1B}]9;done\u{07}")
            guard case .answered(let missed?)? = harness.reports.buffered.first else {
                Issue.record("nothing was reported")
                continue
            }
            #expect(missed.notification?.body == "done")
            #expect(missed.bellAt == nil)
            #expect(harness.reports.buffered.count == 1)
            #expect(harness.bridge.takeAlerts().isEmpty)
            // Later ones ring as in any unshown Tab.
            open.events(.frame(.output(Data("\u{07}".utf8))))
            #expect(harness.bridge.takeAlerts() == [.bell])
        }
    }

    /// The launch waits for this answer before it posts its one banner.
    @Test func thatNothingRangIsToldToo() async throws {
        let harness = Harness(restored: .controller, alertsReportedTo: 2)
        try await harness.listen().replay("$ ")
        #expect(harness.reports.buffered == [.answered(nil)])
        let away = Harness(restored: .controller, alertsReportedTo: 2)
        away.channel.reply { _ in .failure(RemoteTerminalEndedOutputTests.lost) }
        away.bridge.start()
        away.bridge.listen { [outcomes = away.outcomes] in outcomes.put($0) }
        #expect(await away.outcomes.next() == .unreachable)
        #expect(away.reports.buffered == [.waits])
    }

    @Test func anEndWhileBattyWasClosedShowsItsCodeAndOutput() async throws {
        let old = "$ make\r\n", text = old + "\u{1B}]9;failed\u{07}"
        let server = RemoteTerminalEndedOutputTests.server(kept: Data(text.utf8), end: UInt64(text.utf8.count))
        let harness = Harness(restored: .controller, alertsReportedTo: UInt64(old.utf8.count))
        harness.channel.reply { call in
            if case .device = call { return .success(.device(Info.device())) }
            return server(call)
        }
        harness.bridge.start()
        harness.bridge.listen { [outcomes = harness.outcomes] in outcomes.put($0) }
        #expect(await harness.outcomes.next() == .over)
        guard case .answered(let missed?)? = harness.reports.buffered.first else {
            Issue.record("nothing was reported")
            return
        }
        #expect(missed.notification?.body == "failed")
        #expect(harness.bridge.persistedRecord?.terminalID == "t1")
        harness.bridge.handleResize(RemoteTerminalBridgeFixtures.grid)
        #expect(await harness.states.next { $0.connection == .ended(exitCode: 1) } != nil)
        await harness.bridge.pendingEndedOutput?.value
        #expect(harness.sink.calls == [.discard, .replay(Data(text.utf8))])
        #expect(harness.bridge.snapshot.endedOutput == .complete)
        // The place in the running Project stays, and so does the server's record.
        harness.bridge.close()
        #expect(harness.bridge.closeForget == nil)
        #expect(!harness.sent(RemoteRunMemberTabFixtures.isWrite))
    }
}

/// The same through the layout file and `AppStateStore`.
@MainActor
struct RunMemberLayoutTests {
    private typealias Layout = HostLayoutSnapshot
    private typealias Info = RunMemberControlFixtures

    private let testDefaults = TestDefaults()
    private static let pin = RemoteTerminalBridgeFixtures.server.pin
    /// The keys of #1132, part 1, as they stand in the file.
    private static let keys = ["runMember", "\"added\""]

    private final class SpecLog {
        let channel = FakeRemoteChannel()
        var requests: [RemoteTerminalRequest] = []
    }

    /// Four Tabs in one Pane, and a local one, so that something is built without the server.
    private static let members: [Layout.RemoteTab.RunMember?] = [.init(slot: "a"), .init(slot: "x", added: true), .init(), nil]

    private static func layout(_ members: [Layout.RemoteTab.RunMember?] = members) -> Layout {
        let tabs = members.enumerated().map { index, member in
            Layout.Tab(id: UUID(), titleOverride: "T\(index)", remote: Layout.RemoteTab(serverPin: pin, terminalID: "t\(index)", role: index == 1 ? "observer" : "controller", alertsReportedTo: 7, serverName: "gordon", runMember: member))
        }
        func session(_ tabs: [Layout.Tab]) -> Layout.Session {
            Layout.Session(id: UUID(), title: "S", titleOverride: false, colorIndex: 0, colorOverride: false, notificationsMuted: false, isPaneListExpanded: false, focusedPaneID: nil,
                           layout: .pane(Layout.Pane(id: UUID(), isHidden: false, activeTabID: tabs[0].id, tabs: tabs)))
        }
        return Layout(windows: [], windowsWithRemote: [Layout.Window(id: UUID(), sessions: [session(tabs), session([Layout.Tab(id: UUID())])])])
    }

    private func launch(_ layout: Layout, projectRuns: Bool = true, optIn: Bool = true, log: SpecLog) throws -> AppStateStore {
        let defaults = testDefaults.defaults
        defaults.set(optIn, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        let read = try #require(Layout.decode(try layout.encoded()))
        let store = AppStateStore(preferences: defaults, featureFlags: FeatureFlags(sharedProjectImages: false, remoteTerminals: true, projectRuns: projectRuns), layoutSnapshot: read, remoteRestoreSpec: { server, request in
            log.requests.append(request)
            return RemoteTabSpec(server: server, request: request, channel: log.channel, clock: TestClock())
        })
        store.isBattyActiveProvider = { false }
        return store
    }

    private func written(_ store: AppStateStore) throws -> (layout: Layout, text: String) {
        let layout = Layout.capture(windows: store.windows, frame: { _ in nil }, held: store.heldRemoteLayout)
        return (layout, String(decoding: try layout.encoded(), as: UTF8.self))
    }

    private func remotes(_ layout: Layout) -> [Layout.RemoteTab] {
        layout.restorable.flatMap(\.sessions).flatMap(\.layout.panes).flatMap(\.tabs).compactMap(\.remote)
    }

    // MARK: - The launch

    @Test func aRelaunchKeepsWhatATabIsInTheRunningProject() throws {
        defer { testDefaults.tearDown() }
        var layout = Self.layout()
        let first = remotes(layout)
        // Nothing connects, over any number of launches.
        for _ in 0..<3 {
            let log = SpecLog()
            let store = try launch(layout, log: log)
            let tabs = store.remoteTabs()
            #expect(tabs.map { $0.remoteBridge?.isRunMember } == [true, true, true, false])
            #expect(tabs.map(\.runSlot) == ["a", "x", nil, nil])
            #expect(tabs.map(\.isAddedToRun) == [false, true, false, false])
            #expect(tabs.map { $0.remote?.terminalID } == ["t0", "t1", "t2", "t3"])
            #expect(tabs.map { $0.remoteBridge?.persistedRecord?.role } == [.controller, .observer, .controller, .controller])
            #expect(log.channel.calls.buffered.isEmpty && log.channel.opens.buffered.isEmpty)
            layout = try written(store).layout
            #expect(remotes(layout) == first)
        }
    }

    /// One opened with ⌘T in the running Project made its terminal itself.
    @Test func aTabThatMadeItsTerminalInTheRunComesBackAsItsMember() async throws {
        defer { testDefaults.tearDown() }
        let log = SpecLog()
        let store = try launch(Self.layout([.init(slot: "a")]), log: log)
        let pane = try #require(store.windows.first?.sessions.first?.tree.allPanes.first)
        let attach = RemoteTerminalRequest.attach(terminalID: "t9", role: .controller)
        let made = try #require(pane.addRemoteTab(RemoteTabSpec(server: RemoteTerminalBridgeFixtures.server, request: attach, channel: log.channel, clock: TestClock())))
        #expect(remotes(try written(store).layout).last?.runMember == nil)
        made.runSlot = "new"
        made.isAddedToRun = true
        let layout = try written(store).layout
        #expect(remotes(layout).last?.runMember == .init(slot: "new", added: true))
        let again = try #require(try launch(layout, log: SpecLog()).remoteTabs().last)
        #expect(again.remoteBridge?.isRunMember == true && again.runSlot == "new" && again.isAddedToRun)
        #expect(again.remoteBridge?.persistedRecord?.role == .controller)
    }

    /// Batty Beta has control of one Tab's terminal, another Mac of the next, and the third is free.
    @Test func unshownTabsListenAfterARelaunchAndTakeNothing() async throws {
        defer { testDefaults.tearDown() }
        let log = SpecLog()
        let all = try [Info.info(client: "batty-beta", holder: Info.myKey), Info.info(creator: RemoteRunMemberTabTests.otherMacs, holder: Info.otherKey), Info.info(creator: RemoteRunMemberTabTests.otherMacs)]
            .enumerated().map { index, info in
                // `id` can't be set.
                let coded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(info)) as! [String: Any]
                return try JSONDecoder().decode(TerminalInfo.self, from: JSONSerialization.data(withJSONObject: coded.merging(["id": "t\(index)"]) { $1 }))
            }
        let serving = RemoteTerminalBridgeFixtures.serving(all, capabilities: RemoteTerminalBridgeFixtures.offered)
        log.channel.reply { call in
            if case .device = call { return .success(.device(Info.device())) }
            return serving(call)
        }
        let store = try launch(Self.layout([.init(slot: "a"), .init(slot: "b"), .init(slot: "c")]), log: log)
        let directory = RemoteServerDirectory(calls: FakeGatewayCalls(), awaitConnected: { .unavailable("test") }, gateOn: { true }, localHostName: "Cameron", defaults: TestDefaults().defaults, clock: TestClock())
        store.remoteServerDirectory = directory
        store.remoteCalls = FakeGatewayCalls()
        store.startRemoteTerminalRegistry()
        defer { store.remoteTerminalRegistry.stop() }
        directory.replace(with: [GatewayPairedServer(pin: Self.pin, name: "gordon", pairedAt: .distantPast, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil, shortName: "gordon")])
        var roles: [String: TerminalRole] = [:]
        for _ in 0..<3 {
            let open = try #require(await log.channel.opens.next())
            open.replay("$ ")
            roles[open.terminalID] = open.role
        }
        #expect(roles == ["t0": .observer, "t1": .observer, "t2": .controller])
        #expect(store.remoteTabs().allSatisfy { !TerminalHostStore.shared.hasTerminalView(forTabID: $0.id) })
        #expect(!log.channel.calls.buffered.contains(where: RemoteRunMemberTabFixtures.isWrite))
    }

    // MARK: - Files

    @Test(arguments: [#"7"#, "null", #""x""#, "[]", "{}", #"{"slot":7,"added":"yes"}"#, #"{"slot":null,"future":{"a":1}}"#])
    func aDamagedMarkIsStillAMember(value: String) throws {
        let json = Data(#"{"serverPin":"\#(Self.pin)","terminalID":"t7","role":"controller","runMember":\#(value)}"#.utf8)
        let tab = try JSONDecoder().decode(Layout.RemoteTab.self, from: json)
        #expect(tab.record == .init(pin: Self.pin, terminalID: "t7", role: .controller))
        #expect(tab.runMember == .init())
        // It costs nothing else, so the file isn't set aside.
        let text = String(decoding: try Self.layout([.init(slot: "a")]).encoded(), as: UTF8.self)
        let damaged = text.replacingOccurrences(of: #""runMember":{"slot":"a"}"#, with: #""runMember":\#(value)"#)
        #expect(damaged != text || value == #"{"slot":"a"}"#)
        guard case .loaded(let layout, losses: 0) = Layout.load(Data(damaged.utf8)) else {
            Issue.record("the layout counts as damaged")
            return
        }
        #expect(remotes(layout).map(\.runMember) == [.init()])
    }

    /// The record as Batty 1.6.7 and earlier read it.
    private struct OlderRemoteTab: Codable, Equatable {
        var serverPin: String?, terminalID: String?, role: String?, modes: SavedTerminalModes?, alertsReportedTo: UInt64?, serverName: String?, agreed: Bool?, agreedToControl: Bool?
    }

    @Test func anOlderBattyReadsTheTabAsBefore() throws {
        var tab = Layout.RemoteTab(serverPin: Self.pin, terminalID: "t7", role: "controller", alertsReportedTo: 7, serverName: "gordon", runMember: .init(slot: "a", added: true))
        let older = try JSONDecoder().decode(OlderRemoteTab.self, from: JSONEncoder().encode(tab))
        #expect(older == OlderRemoteTab(serverPin: Self.pin, terminalID: "t7", role: "controller", alertsReportedTo: 7, serverName: "gordon"))
        // And writes it back without the mark, as this version writes any other Tab.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        tab.runMember = nil
        #expect(try encoder.encode(tab) == encoder.encode(older))
    }

    // MARK: - Off

    /// Prod: a file with the keys is read and written as one without them, to the byte.
    @Test(arguments: [true, false])
    func withTheFlagOffTheLayoutIsReadAndWrittenAsBefore(optIn: Bool) throws {
        defer { testDefaults.tearDown() }
        // The file as Batty without the keys writes it.
        let plain = try written(try launch(Self.layout([nil, nil, nil, nil]), projectRuns: false, optIn: optIn, log: SpecLog())).layout
        var marked = plain
        let place = try #require(plain.restorable[0].sessions.firstIndex { $0.layout.panes[0].tabs.count == 4 })
        let paneID = plain.restorable[0].sessions[place].layout.panes[0].id
        marked.windowsWithRemote?[0].sessions[place].layout.updatePane(id: paneID) { pane in
            for index in pane.tabs.indices { pane.tabs[index].remote?.runMember = Self.members[index] }
        }
        let markedText = String(decoding: try marked.encoded(), as: UTF8.self)
        #expect(Self.keys.allSatisfy(markedText.contains))
        let plainText = String(decoding: try plain.encoded(), as: UTF8.self)
        for layout in [marked, plain] {
            let log = SpecLog()
            let store = try launch(layout, projectRuns: false, optIn: optIn, log: log)
            let bridges = store.remoteTabs().compactMap(\.remoteBridge)
            #expect(bridges.count == (optIn ? 4 : 0))
            #expect(bridges.allSatisfy { !$0.isRunMember })
            #expect(log.requests == (optIn ? [.restore(terminalID: "t0", savedRole: .controller), .restore(terminalID: "t1", savedRole: .observer),
                                              .restore(terminalID: "t2", savedRole: .controller), .restore(terminalID: "t3", savedRole: .controller)] : []))
            #expect(store.remoteTabs().allSatisfy { $0.runSlot == nil && !$0.isAddedToRun })
            #expect(log.channel.calls.buffered.isEmpty && log.channel.opens.buffered.isEmpty)
            let (layout, text) = try written(store)
            #expect(remotes(layout).count == 4)
            for key in Self.keys { #expect(!text.contains(key)) }
            #expect(text == plainText)
        }
    }

    /// Remote Terminals was off for a launch: the Tabs weren't built, and nothing of them is lost.
    @Test func remoteTerminalsOffKeepsTheMarksInTheFile() throws {
        defer { testDefaults.tearDown() }
        let store = try launch(Self.layout(), optIn: false, log: SpecLog())
        #expect(store.remoteTabs().isEmpty)
        #expect(remotes(try written(store).layout).map(\.runMember) == Self.members)
    }
}
