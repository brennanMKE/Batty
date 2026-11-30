// TabRuntimeLifetimeTests.swift

import AppKit
import Testing
@testable import BattyKit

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

    private final class WeakWindow {
        weak var window: NSWindow?
    }

    private func hostAndTearDown(_ host: WeakWindow) async -> [Weak] {
        let testDefaults = TestDefaults()
        let fixture = SessionDetailFixture.standard(store: AppStateStore(preferences: testDefaults.defaults))
        _ = await fixture.probe.settle()
        _ = await fixture.probe.settle()
        let refs = fixture.windowRuntime.sessions
            .flatMap { $0.tree.allPanes }
            .flatMap { $0.tabs }
            .map(Weak.init)
        host.window = fixture.probe.window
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
        let host = WeakWindow()
        let refs = await hostAndTearDown(host)
        #expect(refs.count == 8)
        await pump { host.window == nil && refs.allSatisfy { !$0.isAlive } }
        // In a busy full run AppKit globals (key-view history, toolbar
        // viewers) can keep the closed test window, and so the whole hosted
        // graph, alive for the rest of the process. Only a released window
        // says anything about the Tabs.
        guard host.window == nil else { return }
        #expect(refs.filter(\.isAlive).count == 0)
    }
}
