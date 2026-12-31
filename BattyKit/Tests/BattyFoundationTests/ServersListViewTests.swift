// ServersListViewTests.swift

@testable import BattyHostTestSupport
import AppKit
import SwiftUI
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

/// The rows of the Servers list, their menus, which are never opened, and the
/// toolbar button that opens it.
@MainActor
struct ServersListViewTests {
    private let base = ServerStoreFixture()
    private var store: AppStateStore { base.store }
    private let tailnetURL = "https://host.tailnet.ts.net:3000/"

    /// A server on port 3000 that Batty didn't start, once Tailscale was asked.
    private func sharedServer() async throws -> ServerEntry {
        base.scanner.listener = FakeProcessTable.listener
        let entry = try await base.share(port: 3000, processView: false).entry
        await store.tailnet.refreshStatusIfStale()?.value
        return entry
    }

    private func menu(_ entry: ServerEntry) -> NSMenu {
        let menu = NSHostingMenu(rootView: ServerRowMenuItems(store: store, entry: entry))
        menu.update()
        return menu
    }

    private func list() async -> HeaderSnapshot {
        let snapshot = HeaderSnapshot(ServersListView(store: store, windowID: store.windows[0].id), size: CGSize(width: 460, height: 200))
        await snapshot.probe.settleConverged()
        return snapshot
    }

    @Test func onlyAServerOnTheTailnetHasItsURLInTheMenu() async throws {
        defer { base.testDefaults.tearDown() }
        let entry = try await sharedServer()
        #expect(menu(entry).titles == ["Open in Browser", "Share on Tailnet", "Remove from List"])

        _ = try await store.tailnet.share(entry: entry).value.get()
        let shared = menu(entry)
        #expect(shared.titles == ["Open in Browser", "Copy Tailnet URL", "Open Tailnet URL in Browser", "Stop Sharing on Tailnet", "Remove from List"])
        try shared.choose("Copy Tailnet URL")
        #expect(base.copied == [tailnetURL])
        #expect(base.opened.isEmpty)
    }

    @Test func withoutTailscaleTheMenuOffersNoSharing() async throws {
        defer { base.testDefaults.tearDown() }
        store.tailnet.locate = { nil }
        let entry = try await sharedServer()
        #expect(menu(entry).titles == ["Open in Browser", "Remove from List"])
        guard case .failure(let error) = await store.tailnet.share(entry: entry).value else {
            Issue.record("shared without Tailscale")
            return
        }
        #expect(error.message.contains("isn't installed"))
    }

    @Test func aRowShowsItsTailnetAddressWithACopyButtonOnceShared() async throws {
        defer { base.testDefaults.tearDown() }
        let entry = try await sharedServer()
        let snapshot = await list()
        defer { snapshot.probe.tearDown() }
        await snapshot.wait(until: { snapshot.text("127.0.0.1:3000") != nil })
        #expect(snapshot.text(tailnetURL) == nil)
        #expect(snapshot.text("host.tailnet.ts.net:3000") == nil)
        let before = snapshot.buttons.count

        _ = try await store.tailnet.share(entry: entry).value.get()
        await snapshot.wait(until: { snapshot.buttons.count == before + 1 })
        let address = try #require(ServerEntryDisplay.tailnetAddress(entry.tailnetURL))
        let line = try #require(snapshot.text(address), "\(snapshot.texts)")
        let copy = try #require(snapshot.buttons.first { $0.frame.minX >= line.frame.maxX && abs($0.frame.midY - line.frame.midY) < 6 }, "\(snapshot.buttons)")
        await snapshot.press(copy.control)
        #expect(base.copied == [tailnetURL])
    }

    @Test func theToolbarButtonIsThereOnlyWhileAServerRuns() async throws {
        defer { base.testDefaults.tearDown() }
        let snapshot = HeaderSnapshot(ServersToolbarItem(store: store, windowID: store.windows[0].id).defaultAppStorage(base.defaults), size: CGSize(width: 200, height: 60))
        defer { snapshot.probe.tearDown() }
        await snapshot.probe.settleConverged()
        #expect(snapshot.texts.isEmpty)
        let entry = try await sharedServer()
        await snapshot.wait(until: { !snapshot.texts.isEmpty })
        #expect(snapshot.text("Servers") != nil, "\(snapshot.texts)")
        store.unshareServer(entry)
        await snapshot.wait(until: { snapshot.texts.isEmpty })
    }
}
