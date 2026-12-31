// RemoteControlRegistryTests.swift

@testable import BattyKit
@testable import BattyKitTestSupport
import Foundation
import Testing

nonisolated final class FakeControlHolder: RemoteControlHolder, @unchecked Sendable {
    private let lock = NSLock()
    private var claim: RemoteControlClaim?

    init(_ claim: RemoteControlClaim? = nil) { self.claim = claim }

    private var yields = 0
    var yieldCount: Int { lock.withLock { yields } }

    var controlClaim: RemoteControlClaim? {
        get { lock.withLock { claim } }
        set { lock.withLock { claim = newValue } }
    }

    func yieldControl() {
        lock.withLock {
            yields += 1
            claim = nil
        }
    }
}

nonisolated struct RemoteControlRegistryTests {
    static let pin = "aa11bb22cc33"

    static func claim(_ terminalID: String = "t1", pin: String = pin, restoring: Bool = false) -> RemoteControlClaim {
        RemoteControlClaim(pin: pin, terminalID: terminalID, restoring: restoring)
    }

    private func heldHere(_ registry: RemoteControlRegistry, for holder: any RemoteControlHolder, terminalID: String = "t1", pin: String = pin) -> Bool {
        registry.deciding(pin: pin, terminalID: terminalID, for: holder) { $0 }
    }

    @Test func anotherClaimOnTheSameTerminalIsHeldHere() {
        let registry = RemoteControlRegistry()
        let other = FakeControlHolder(Self.claim())
        let asking = FakeControlHolder()
        registry.register(other)
        registry.register(asking)
        #expect(heldHere(registry, for: asking))
        #expect(!heldHere(registry, for: asking, terminalID: "t2"))
        withExtendedLifetime(other) {}
    }

    @Test func yieldDemotesOnlyOtherHoldersOfThatTerminal() {
        let registry = RemoteControlRegistry()
        let same = FakeControlHolder(Self.claim())
        let otherTerminal = FakeControlHolder(Self.claim("t2"))
        let otherServer = FakeControlHolder(Self.claim(pin: "ffee"))
        let taker = FakeControlHolder()
        for holder in [same, otherTerminal, otherServer, taker] { registry.register(holder) }
        registry.yield(pin: Self.pin, terminalID: "t1", to: taker)
        #expect(same.yieldCount == 1)
        #expect(otherTerminal.yieldCount == 0)
        #expect(otherServer.yieldCount == 0)
        withExtendedLifetime([same, otherTerminal, otherServer]) {}
    }

    @Test func yieldSkipsTheTaker() {
        let registry = RemoteControlRegistry()
        let taker = FakeControlHolder(Self.claim())
        registry.register(taker)
        registry.yield(pin: Self.pin, terminalID: "t1", to: taker)
        #expect(taker.yieldCount == 0)
        #expect(taker.controlClaim != nil)
    }

    @Test func aHolderNeverCountsItself() {
        let registry = RemoteControlRegistry()
        let asking = FakeControlHolder(Self.claim())
        registry.register(asking)
        #expect(!heldHere(registry, for: asking))
    }

    @Test func sameTerminalIDOnAnotherServerIsNotHeldHere() {
        let registry = RemoteControlRegistry()
        let other = FakeControlHolder(Self.claim(pin: "ffee"))
        let asking = FakeControlHolder()
        registry.register(other)
        registry.register(asking)
        #expect(!heldHere(registry, for: asking))
        withExtendedLifetime(other) {}
    }

    @Test func noClaimMeansNotHeldHere() async throws {
        let registry = RemoteControlRegistry()
        let asking = FakeControlHolder()
        let idle = FakeControlHolder()
        registry.register(idle)
        registry.register(asking)
        #expect(!heldHere(registry, for: asking))

        // Real bridges: unbegun, observer, and stopped ones claim nothing.
        let unbegun = RemoteTerminalBridgeFixtures.Harness(request: .restore(terminalID: "t1", savedRole: .controller), controls: registry)
        #expect(unbegun.bridge.controlClaim == nil)
        let observer = RemoteTerminalBridgeFixtures.Harness(request: .attach(terminalID: "t1", role: .observer), controls: registry)
        _ = try await observer.start()
        #expect(observer.bridge.controlClaim == nil)
        let stopped = RemoteTerminalBridgeFixtures.Harness(request: .attach(terminalID: "t1", role: .controller), controls: registry)
        let open = try await stopped.start()
        #expect(stopped.bridge.controlClaim == Self.claim())
        open.events(.ended(.gone, terminal: nil))
        #expect(stopped.bridge.controlClaim == nil)
        #expect(!heldHere(registry, for: asking))
        withExtendedLifetime(idle) {}
    }

    @Test func aLaterRestoringClaimDoesNotCountForAnEarlierHolder() {
        let registry = RemoteControlRegistry()
        let asking = FakeControlHolder()
        let later = FakeControlHolder(Self.claim(restoring: true))
        registry.register(asking)
        registry.register(later)
        #expect(!heldHere(registry, for: asking))
        withExtendedLifetime(later) {}
    }

    @Test func anEarlierRestoringClaimCountsForALaterHolder() {
        let registry = RemoteControlRegistry()
        let earlier = FakeControlHolder(Self.claim(restoring: true))
        registry.register(earlier)
        let asking = FakeControlHolder()
        registry.register(asking)
        #expect(heldHere(registry, for: asking))
        // A holder never registered counts as registered last.
        #expect(heldHere(registry, for: FakeControlHolder()))
        withExtendedLifetime(earlier) {}
    }

    @Test func aLaterClaimThatIsNotRestoringCounts() {
        let registry = RemoteControlRegistry()
        let asking = FakeControlHolder()
        let later = FakeControlHolder(Self.claim())
        registry.register(asking)
        registry.register(later)
        #expect(heldHere(registry, for: asking))
        withExtendedLifetime(later) {}
    }

    @Test func releasedHoldersAreForgotten() {
        let registry = RemoteControlRegistry()
        let asking = FakeControlHolder()
        registry.register(asking)
        do {
            let released = FakeControlHolder(Self.claim())
            registry.register(released)
            #expect(registry.holdersForTesting.count == 2)
        }
        #expect(!heldHere(registry, for: asking))
        registry.register(FakeControlHolder())
        #expect(registry.holdersForTesting.count == 1)
        withExtendedLifetime(asking) {}
    }
}
