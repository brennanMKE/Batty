// TabRuntimeLifetimeTests.swift

import AppKit
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

@MainActor
struct TabRuntimeLifetimeTests {
    private final class Weak {
        weak var tab: TabRuntime?
        weak var controller: AnyObject?
        init(_ tab: TabRuntime) {
            self.tab = tab
            controller = tab.terminal.controller
        }
        var isAlive: Bool { tab != nil || controller != nil }
    }

    /// Holds the window and root view strongly, standing in for AppKit
    /// keeping a closed window alive, so the test does not depend on
    /// whether AppKit happened to let go of it.
    private final class HostRefs {
        var retainedWindow: NSWindow?
        var retainedRoot: NSView?
        weak var store: AppStateStore?
    }

    private func hostAndTearDown(_ host: HostRefs) async -> [Weak] {
        let testDefaults = TestDefaults()
        let fixture = SessionDetailFixture.standard(store: AppStateStore(preferences: testDefaults.defaults))
        _ = await fixture.probe.settle()
        _ = await fixture.probe.settle()
        let refs = fixture.windowRuntime.sessions
            .flatMap { $0.tree.allPanes }
            .flatMap { $0.tabs }
            .map(Weak.init)
        host.retainedWindow = fixture.probe.window
        host.retainedRoot = fixture.probe.root
        host.store = fixture.store
        fixture.tearDown()
        return refs
    }

    /// Bounded main-queue turn pump: rechecks after every real turn and
    /// returns as soon as `condition` holds; `maxTurns` is a hang guard.
    private func pump(until condition: () -> Bool, maxTurns: Int = 200) async {
        for _ in 0..<maxTurns {
            if condition() { return }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
    }

    @Test func aHostedTabDeallocatesAfterTeardown() async {
        let host = HostRefs()
        let refs = await hostAndTearDown(host)
        #expect(refs.count == 8)
        await pump { host.store == nil && refs.allSatisfy { !$0.isAlive } }
        #expect(host.store == nil)
        #expect(refs.filter(\.isAlive).count == 0)
        #expect(host.retainedWindow?.contentView == nil)
    }
}
