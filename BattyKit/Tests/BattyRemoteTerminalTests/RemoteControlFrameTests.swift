// RemoteControlFrameTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// A server that says when a terminal's controller changes (#1197, #1120).
nonisolated struct RemoteControlFrameTests {
    typealias Base = RemoteTerminalBridgeTests
    static let otherMac = TerminalControl(controller: "MacBook Pro", controlledBy: .device(name: "MacBook Pro", keyHash: "other"))

    private static func thisMacs(_ stream: String?) -> TerminalControl {
        TerminalControl(controller: "This Mac", controlledBy: .device(name: "This Mac", keyHash: RemoteTerminalBridgeFixtures.ackKeyHash), controllerStream: stream)
    }

    private func line(_ harness: RemoteTerminalBridgeFixtures.Harness) -> String {
        let now = harness.bridge.snapshot
        return RemoteTabStatusText.statusLine(now.connection, server: "gordon", control: now.control)
    }

    /// Nothing waits, and only what comes from now on is in the mailboxes.
    private func observing(_ info: TerminalInfo = Base.owned()) async throws -> (RemoteTerminalBridgeFixtures.Harness, FakeRemoteChannel.Open) {
        let (harness, open) = try await Base.liveObserver(listing: [info])
        while !harness.states.buffered.isEmpty { _ = await harness.states.next() }
        while !harness.channel.calls.buffered.isEmpty { _ = await harness.channel.calls.next() }
        return (harness, open)
    }

    // MARK: - The name

    @Test func aNewControllerIsNamed() async throws {
        let (harness, open) = try await observing()
        #expect(line(harness) == "Observing · no one in control")
        open.events(.frame(.control(Self.otherMac)))
        #expect(await harness.states.next()?.control?.controllerName == "MacBook Pro")
        #expect(line(harness) == "Observing · MacBook Pro in control")
    }

    @Test func aControllerThatLetGoIsNotNamed() async throws {
        let (harness, open) = try await observing(Base.owned(controller: "MacBook Pro", controlledByKey: "other"))
        #expect(line(harness) == "Observing · MacBook Pro in control")
        open.events(.frame(.control(.uncontrolled)))
        #expect(await harness.states.next()?.control?.controllerName == nil)
        #expect(line(harness) == "Observing · no one in control")
    }

    /// By the key and the stream's name, never by the shown name.
    @Test func whoItIsComesFromTheKey() async throws {
        let (harness, open) = try await observing()
        for (control, expected) in [
            (Self.thisMacs(RunMemberControlFixtures.ownStream), "Observing · another Tab here in control"),
            (Self.thisMacs(nil), "Observing · another Tab here in control"),
            (Self.thisMacs(RunMemberControlFixtures.otherStream), "Observing · another program on this Mac in control"),
            (TerminalControl(controller: "This Mac", controlledBy: .device(name: "This Mac", keyHash: "other"), controllerStream: RunMemberControlFixtures.ownStream), "Observing · This Mac in control"),
            (TerminalControl(controller: "This Mac"), "Observing · This Mac in control"),
        ] {
            open.events(.frame(.control(control)))
            #expect(line(harness) == expected)
        }
    }

    /// The name is another client's word.
    @Test(arguments: [
        ("Mac\u{1B}[31m\nBook\u{202E}", "Mac[31m Book"), ("", "Another client"), ("\u{200B}\u{7}", "Another client"), (nil, "Another client"),
    ])
    func aNameIsMadeSafe(name: String?, shown: String) async throws {
        let key = TerminalCreator.device(name: "x", keyHash: "other")
        let (harness, open) = try await observing(RemoteTerminalBridgeFixtures.info(controller: name, controlledBy: key))
        #expect(harness.bridge.snapshot.control?.controllerName == shown, "from the list")
        open.events(.frame(.control(.uncontrolled)))
        open.events(.frame(.control(TerminalControl(controller: name, controlledBy: key))))
        #expect(harness.bridge.snapshot.control?.controllerName == shown)
    }

    @Test func aLongNameIsCut() async throws {
        let (harness, open) = try await observing()
        for name in [String(repeating: "m", count: 100_000), "m" + String(repeating: "\u{301}", count: 100_000)] {
            open.events(.frame(.control(TerminalControl(controller: name, controlledBy: .device(name: "x", keyHash: "other")))))
            #expect(harness.bridge.snapshot.control?.controllerName?.utf8.count ?? .max <= TerminalDescription.maxBytes)
        }
    }

    // MARK: - What stays

    @Test func noRequestIsSent() async throws {
        let (harness, open) = try await observing()
        for frame in [Self.otherMac, .uncontrolled, Self.thisMacs(nil), .uncontrolled] { open.events(.frame(.control(frame))) }
        // One that a frame started would be under way now.
        await harness.bridge.pendingControlLookup?.value
        await harness.bridge.pendingAttach?.value
        #expect(harness.channel.calls.buffered.isEmpty)
        #expect(harness.channel.opens.buffered.isEmpty)
    }

    @Test func anEqualFrameSendsNoSnapshot() async throws {
        let (harness, open) = try await observing(Base.owned(controller: "MacBook Pro", controlledByKey: "other"))
        open.events(.frame(.control(Self.otherMac)))
        #expect(harness.states.buffered.isEmpty)
        open.events(.frame(.control(.uncontrolled)))
        open.events(.frame(.control(.uncontrolled)))
        #expect(harness.states.buffered.count == 1)
    }

    /// Who made the terminal and who may control it isn't in the frame.
    @Test func takeControlIsOfferedAsBefore() async throws {
        let creatorOnly = TerminalInfo(id: "t1", title: "zsh", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24,
                                       creator: .device(name: "Other", keyHash: "other"), client: "batty", controllerPolicy: .creatorOnly)
        for (info, isOffered) in [(Base.owned(), true), (Base.owned(creatorKey: "other"), false), (Base.owned(creatorKey: nil), true), (creatorOnly, false)] {
            let (harness, open) = try await observing(info)
            let before = try #require(harness.bridge.snapshot.control)
            for frame in [Self.otherMac, Self.thisMacs(RunMemberControlFixtures.otherStream), .uncontrolled] {
                open.events(.frame(.control(frame)))
                let control = try #require(harness.bridge.snapshot.control)
                #expect(control.withHolder(of: before) == before)
                let action = RemoteTabControl.available(connection: harness.bridge.snapshot.connection, observedSlot: nil, control: control, gateOpen: true, canControlOnServer: true)
                #expect((action == .takeControl) == isOffered)
            }
        }
    }

    /// The controller's Tab knows it by its role, and a stream that is over knows nothing.
    @Test func onlyTheObservedStreamCounts() async throws {
        let (harness, open) = try await Base.liveController()
        open.events(.frame(.control(Self.otherMac)))
        #expect(harness.bridge.snapshot.control == nil)
        harness.bridge.observeOnly()
        let observer = try await harness.nextOpen()
        observer.events(.frame(.replayEnd))
        await harness.bridge.pendingControlLookup?.value
        open.events(.frame(.control(Self.otherMac)))
        #expect(line(harness) == "Observing · no one in control")
    }

    // MARK: - The lookup

    /// The list was made before the frame, and its answer comes after it.
    @Test(arguments: [true, false])
    func anOlderLookupDoesNotWin(isTaken: Bool) async throws {
        let harness = RemoteTerminalBridgeFixtures.Harness(request: .attach(terminalID: "t1", role: .observer))
        let old = isTaken ? Base.owned() : Base.owned(controller: "belfry attach", controlledByKey: "third")
        let open = try await harness.start()
        harness.channel.reply { call in
            if case .terminals = call { open.events(.frame(.control(isTaken ? Self.otherMac : .uncontrolled))) }
            return RemoteTerminalBridgeFixtures.listing([old])(call)
        }
        open.events(.frame(.replayEnd))
        await harness.bridge.pendingControlLookup?.value
        let control = try #require(harness.bridge.snapshot.control)
        #expect(control.controllerName == (isTaken ? "MacBook Pro" : nil))
        #expect(control.creatorIsMine == true, "the rest is the list's")
    }

    /// Frames missed while the connection was away: the list after it counts.
    @Test func aLookupAfterAReconnectCounts() async throws {
        let (harness, open) = try await observing()
        open.events(.frame(.control(Self.otherMac)))
        open.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        let second = try await harness.nextOpen()
        second.events(.frame(.replayEnd))
        await harness.bridge.pendingControlLookup?.value
        #expect(line(harness) == "Observing · no one in control")
    }

    // MARK: - Losing control

    @Test func aDemotionIsNamedOnce() async throws {
        let (harness, open) = try await Base.liveController()
        // Even if the list can't be had, or is from before.
        harness.channel.reply { call in
            if case .terminals = call { open.events(.frame(.control(Self.otherMac))) }
            return .failure(.belfry(.http(status: 403, message: "not permitted")))
        }
        open.events(.frame(.role(.observer)))
        await harness.bridge.pendingControlLookup?.value
        #expect(harness.bridge.snapshot.demotion == RemoteDemotion(sequence: 1, controllerName: "MacBook Pro"))
        #expect(line(harness) == "Observing · MacBook Pro in control")
        open.events(.frame(.control(.uncontrolled)))
        open.events(.frame(.control(Self.otherMac)))
        #expect(harness.bridge.snapshot.demotion?.sequence == 1)
    }

    @Test func aDemotionByAnotherProgramHereSaysSo() async throws {
        let (harness, open) = try await Base.liveController()
        open.events(.frame(.role(.observer)))
        open.events(.frame(.control(Self.thisMacs(RunMemberControlFixtures.otherStream))))
        await harness.bridge.pendingControlLookup?.value
        #expect(harness.bridge.snapshot.demotion?.sequence == 1)
        #expect(line(harness) == "Observing · another program on this Mac in control")
    }

    /// Taken and let go before the Tab heard who it was: the lookup says what it can.
    @Test func letGoAtOnceIsStillADemotion() async throws {
        let (harness, open) = try await Base.liveController()
        open.events(.frame(.role(.observer)))
        open.events(.frame(.control(.uncontrolled)))
        await harness.bridge.pendingControlLookup?.value
        #expect(harness.bridge.snapshot.demotion == RemoteDemotion(sequence: 1, controllerName: nil))
    }
}
