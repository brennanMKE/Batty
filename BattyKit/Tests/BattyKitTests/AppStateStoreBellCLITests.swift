// AppStateStoreBellCLITests.swift

import BattyXPCCore
import Foundation
import Testing
@testable import BattyKit

/// `bell list|clear|jump` against a fresh store (#0704).
@MainActor
struct AppStateStoreBellCLITests {
    struct Fixture {
        let store: AppStateStore
        let window: WindowRuntime
        let home: SessionRuntime
        let target: SessionRuntime
        let other: SessionRuntime
        let paneA: PaneRuntime
        let paneB: PaneRuntime
        let a1: UUID
        let a2: UUID
        let b1: UUID
        let o1: UUID

        func row(_ message: String) -> BellFeedEntry? {
            store.bellFeed.entries.first { $0.message == message }
        }
    }

    /// `home` is selected; `target` (Tabs a1, a2 in Pane A, b1 in Pane B, Pane B
    /// focused) and `other` (o1) ring in the background. Oldest to newest:
    /// a1, b1, o1, a2, then the footprint warning.
    static func makeFixture() throws -> Fixture {
        let store = AppStateStore()
        store.isBattyActiveProvider = { false }
        let window = store.windows[0]
        let home = store.sessions[0]
        let target = try #require(store.addSession(title: "Target"))
        let paneA = target.tree.allPanes[0]
        let a1 = paneA.activeTabID
        let a2 = paneA.addTab().id
        paneA.activeTabID = a1
        let paneBID = try #require(store.splitPane(id: paneA.id, direction: .horizontal))
        let paneB = try #require(target.tree.allPanes.first { $0.id == paneBID })
        let b1 = paneB.activeTabID
        target.tree.focusedPaneID = paneB.id
        let other = try #require(store.addSession(title: "Other"))
        let o1 = other.tree.allPanes[0].activeTabID
        window.selectedSessionID = home.id

        store.recordCLINotification(tabID: a1, title: "a1", body: nil, playSound: false)
        store.recordCLINotification(tabID: b1, title: "b1", body: nil, playSound: false)
        store.recordCLINotification(tabID: o1, title: "o1", body: nil, playSound: false)
        store.recordCLINotification(tabID: a2, title: "a2", body: nil, playSound: false)
        store.recordFootprintWarning(footprintBytes: 5_000_000_000, step: 1)
        #expect(store.bellFeed.unseenCount == 5, "precondition")
        return Fixture(store: store, window: window, home: home, target: target, other: other,
                       paneA: paneA, paneB: paneB, a1: a1, a2: a2, b1: b1, o1: o1)
    }

    @Test func recordSitesSetSource() throws {
        let f = try Self.makeFixture()
        f.store.recordBell(forTabID: f.o1, count: 1, at: Date())
        #expect(f.row("a1")?.source == .cli)
        #expect(f.store.bellFeed.entries.first { $0.windowID == BellFeedEntry.systemID }?.source == .system)
        #expect(f.store.bellFeed.entries.first { $0.message == nil }?.source == .bell)
    }

    @Test func listMarksNothingRead() throws {
        let f = try Self.makeFixture()
        let reply = try f.store.bellListForXPC(BellListRequest(sessionID: nil, unreadOnly: false)).get()
        #expect(reply.entries.count == 5)
        #expect(f.store.bellFeed.unseenCount == 5)
    }

    @Test func listEchoesSessionAndUnreadOnly() throws {
        let f = try Self.makeFixture()
        let filtered = try f.store.bellListForXPC(BellListRequest(sessionID: f.other.id, unreadOnly: true)).get()
        #expect(filtered.sessionID == f.other.id)
        #expect(filtered.unreadOnly)
        let unfiltered = try f.store.bellListForXPC(BellListRequest(sessionID: nil, unreadOnly: false)).get()
        #expect(unfiltered.sessionID == nil)
        #expect(!unfiltered.unreadOnly)
    }

    @Test func listUnknownSessionFails() throws {
        let f = try Self.makeFixture()
        #expect(f.store.bellListForXPC(BellListRequest(sessionID: UUID(), unreadOnly: false)) == .failure(.unknownSession))
    }

    @Test func clearSessionMarksOnlyThatSessionsRowsRead() throws {
        let f = try Self.makeFixture()
        #expect(f.target.unseenBellCount == 3, "precondition")
        #expect(f.store.markBellsSeenForXPC(.session(f.target.id)) == .success(3))
        #expect(f.row("a1")?.seen == true)
        #expect(f.row("a2")?.seen == true)
        #expect(f.row("b1")?.seen == true)
        #expect(f.row("o1")?.seen == false)
        #expect(f.store.bellFeed.unseenCount == 2)
        #expect(f.target.unseenBellCount == 0)
        #expect(f.other.unseenBellCount == 1)
    }

    @Test func clearTabMarksOnlyThatTab() throws {
        let f = try Self.makeFixture()
        #expect(f.store.markBellsSeenForXPC(.tab(f.a2)) == .success(1))
        #expect(f.row("a2")?.seen == true)
        #expect(f.row("a1")?.seen == false)
        #expect(f.target.unseenBellCount == 2)
    }

    @Test func clearAllMatchesMarkAllBellsSeen() throws {
        let f = try Self.makeFixture()
        #expect(f.store.markBellsSeenForXPC(.all) == .success(5))
        #expect(f.store.bellFeed.unseenCount == 0)
        #expect(f.store.bellFeed.entries.allSatisfy { $0.seen })
    }

    @Test func clearSessionLeavesSystemEntryUnread() throws {
        let f = try Self.makeFixture()
        _ = f.store.markBellsSeenForXPC(.session(f.target.id))
        _ = f.store.markBellsSeenForXPC(.session(f.other.id))
        #expect(f.store.bellFeed.entries.first { $0.windowID == BellFeedEntry.systemID }?.seen == false)
    }

    @Test func clearKeepsRowsAndSelection() throws {
        let f = try Self.makeFixture()
        f.window.selectedSessionID = f.other.id
        f.target.tree.focusedPaneID = f.paneA.id
        f.paneA.activeTabID = f.a2
        let rowsBefore = f.store.bellFeed.entries.map(\.id)
        _ = f.store.markBellsSeenForXPC(.session(f.target.id))
        _ = f.store.markBellsSeenForXPC(.all)
        #expect(f.window.selectedSessionID == f.other.id)
        #expect(f.target.tree.focusedPaneID == f.paneA.id)
        #expect(f.paneA.activeTabID == f.a2)
        #expect(f.store.bellFeed.entries.map(\.id) == rowsBefore)
    }

    @Test func clearUnknownSessionFails() throws {
        let f = try Self.makeFixture()
        #expect(f.store.markBellsSeenForXPC(.session(UUID())) == .failure(.unknownSession))
    }

    @Test func clearUnknownTabFails() throws {
        let f = try Self.makeFixture()
        #expect(f.store.markBellsSeenForXPC(.tab(UUID())) == .failure(.unknownTab))
    }

    @Test func clearIsIdempotent() throws {
        let f = try Self.makeFixture()
        #expect(f.store.markBellsSeenForXPC(.session(f.target.id)) == .success(3))
        #expect(f.store.markBellsSeenForXPC(.session(f.target.id)) == .success(0))
    }

    @Test func jumpForXPCFocusesNewestUnreadAndVisitsTab() throws {
        let f = try Self.makeFixture()
        let w2 = f.store.openWindowRuntime(for: WindowID())
        let w2Session = w2.addSession(title: "W2")
        w2.selectedSessionID = w2.sessions[0].id
        let w2Tab = w2Session.tree.allPanes[0].activeTabID
        f.store.recordCLINotification(tabID: w2Tab, title: "w2", body: nil, playSound: false)
        var activated: [WindowID] = []
        f.store.windowActivationObserver = { activated.append($0.id) }

        let entry = try #require(f.store.jumpToLatestUnreadBell())

        #expect(entry.message == "w2")
        #expect(w2.selectedSessionID == w2Session.id)
        #expect(w2Session.tree.focusedPaneID == w2Session.tree.allPanes[0].id)
        #expect(w2Session.tree.allPanes[0].activeTabID == w2Tab)
        #expect(!f.store.bellFeed.entries.contains { $0.tabID == w2Tab })
        #expect(activated == [w2.id])
    }

    @Test func jumpForXPCSkipsDeadEntryAndLandsOnNext() throws {
        let f = try Self.makeFixture()
        let dead = BellFeedEntry(timestamp: Date(), windowID: f.window.id.value, sessionID: f.target.id,
                                 paneID: f.paneA.id, tabID: UUID(), surfaceID: UUID(), message: "dead")
        _ = f.store.bellFeed.record(dead)
        #expect(f.store.bellFeed.latestUnreadEntry?.id == dead.id, "precondition")

        let entry = try #require(f.store.jumpToLatestUnreadBell())

        #expect(entry.message == "a2")
        #expect(f.row("dead")?.seen == true)
    }

    @Test func jumpUnhidesHiddenPane() throws {
        let f = try Self.makeFixture()
        f.paneB.isHidden = true
        _ = f.store.markBellsSeenForXPC(.tab(f.a2))
        _ = f.store.markBellsSeenForXPC(.session(f.other.id))
        let entry = try #require(f.store.jumpToLatestUnreadBell())
        #expect(entry.message == "b1")
        #expect(!f.paneB.isHidden)
        #expect(f.target.tree.focusedPaneID == f.paneB.id)
    }

    @Test func repeatedJumpsWalkNewestToOldest() throws {
        let f = try Self.makeFixture()
        var visited: [String?] = []
        while let entry = f.store.jumpToLatestUnreadBell() {
            visited.append(entry.message)
        }
        #expect(visited == ["a2", "o1", "b1", "a1"])
    }

    @Test func jumpForXPCWithNothingUnreadReportsNotJumpedAndWritesNothing() throws {
        let f = try Self.makeFixture()
        _ = f.store.markBellsSeenForXPC(.all)
        f.window.selectedSessionID = f.other.id
        var activations = 0
        f.store.windowActivationObserver = { _ in activations += 1 }
        let rowsBefore = f.store.bellFeed.entries

        #expect(f.store.jumpToLatestUnreadBell() == nil)
        #expect(f.store.bellFeed.entries == rowsBefore)
        #expect(f.window.selectedSessionID == f.other.id)
        #expect(activations == 0)
    }

    @Test func pathLabelMatchesFeedFormat() throws {
        let f = try Self.makeFixture()
        let live = try #require(f.row("a1"))
        #expect(f.store.bellFeedPathLabel(for: live).hasPrefix("Target › Pane 1 › "))
        var closed = live
        closed.tabID = UUID()
        #expect(f.store.bellFeedPathLabel(for: closed) == "(closed)")
        let system = try #require(f.store.bellFeed.entries.first { $0.windowID == BellFeedEntry.systemID })
        #expect(f.store.bellFeedPathLabel(for: system) == "Batty")
    }

    @Test func pathLabelStripsTabStatusGlyph() throws {
        let f = try Self.makeFixture()
        let tab = try #require(f.paneA.tabs.first { $0.id == f.a1 })
        tab.titleOverride = "✳ Claude Code"
        let live = try #require(f.row("a1"))
        #expect(f.store.bellFeedPathLabel(for: live) == "Target › Pane 1 › Claude Code")
    }
}

@MainActor
struct AppStateStoreSessionMuteTests {
    @Test func muteSetsNotificationsMutedAndIsIdempotent() throws {
        let f = try AppStateStoreBellCLITests.makeFixture()
        #expect(f.store.setSessionMutedForXPC(sessionID: f.target.id, muted: true) == .success(SessionMuteReply(sessionID: f.target.id, muted: true)))
        #expect(f.target.notificationsMuted)
        #expect(f.store.setSessionMutedForXPC(sessionID: f.target.id, muted: true) == .success(SessionMuteReply(sessionID: f.target.id, muted: true)))
        #expect(f.target.notificationsMuted)
    }

    @Test func unmuteClearsIt() throws {
        let f = try AppStateStoreBellCLITests.makeFixture()
        _ = f.store.setSessionMutedForXPC(sessionID: f.target.id, muted: true)
        _ = f.store.setSessionMutedForXPC(sessionID: f.target.id, muted: false)
        #expect(!f.target.notificationsMuted)
    }

    @Test func muteKeepsExistingRows() throws {
        let f = try AppStateStoreBellCLITests.makeFixture()
        let before = f.store.bellFeed.entries
        _ = f.store.setSessionMutedForXPC(sessionID: f.target.id, muted: true)
        #expect(f.store.bellFeed.entries == before)
    }

    @Test func mutedSessionsNextBellAddsNoRow() throws {
        let f = try AppStateStoreBellCLITests.makeFixture()
        _ = f.store.setSessionMutedForXPC(sessionID: f.other.id, muted: true)
        let count = f.store.bellFeed.entries.count
        f.store.recordCLINotification(tabID: f.o1, title: "muted", body: nil, playSound: false)
        #expect(f.store.bellFeed.entries.count == count)
    }

    @Test func muteUnknownSessionFails() throws {
        let f = try AppStateStoreBellCLITests.makeFixture()
        #expect(f.store.setSessionMutedForXPC(sessionID: UUID(), muted: true) == .failure(.unknownSession))
    }

    @Test func topologyReportsMutedOnlyWhenTrue() throws {
        let f = try AppStateStoreBellCLITests.makeFixture()
        _ = f.store.setSessionMutedForXPC(sessionID: f.target.id, muted: true)
        #expect(f.store.sessionInfoPayload(sessionID: f.target.id)?.muted == true)
        _ = f.store.setSessionMutedForXPC(sessionID: f.target.id, muted: false)
        #expect(f.store.sessionInfoPayload(sessionID: f.target.id)?.muted == nil)
    }
}

@MainActor
struct AppXPCServiceBellTests {
    private func respond(_ verb: String, _ payload: Data?, _ store: AppStateStore) -> XPCResponse {
        AppXPCService.bellResponse(verb: verb, payload: payload, store: store)
    }

    @Test func bellListRoundTrip() throws {
        let f = try AppStateStoreBellCLITests.makeFixture()
        let response = respond(XPCVerb.bellList, try JSONEncoder().encode(BellListRequest(sessionID: f.other.id, unreadOnly: true)), f.store)
        #expect(response.ok)
        let reply = try JSONDecoder().decode(BellListReply.self, from: try #require(response.payload))
        #expect(reply.entries.map(\.title) == ["o1"])
        #expect(reply.entries.first?.source == .cli)
    }

    private func clearReply(_ target: BellClearTarget, _ store: AppStateStore) throws -> BellClearReply {
        let response = respond(XPCVerb.bellClear, try JSONEncoder().encode(BellClearRequest(target: target)), store)
        #expect(response.ok)
        return try JSONDecoder().decode(BellClearReply.self, from: try #require(response.payload))
    }

    @Test func clearReplyNamesTheSessionTarget() throws {
        let f = try AppStateStoreBellCLITests.makeFixture()
        let reply = try clearReply(.session(f.target.id), f.store)
        #expect(reply == BellClearReply(marked: reply.marked, target: .session(f.target.id)))
        #expect(reply.sessionID == f.target.id && reply.tabID == nil && reply.all == nil)
    }

    @Test func clearReplyNamesTheTabTarget() throws {
        let f = try AppStateStoreBellCLITests.makeFixture()
        let reply = try clearReply(.tab(f.a1), f.store)
        #expect(reply.tabID == f.a1 && reply.sessionID == nil && reply.all == nil)
        #expect(reply.marked == 1)
    }

    @Test func clearReplyNamesAllTarget() throws {
        let f = try AppStateStoreBellCLITests.makeFixture()
        let reply = try clearReply(.all, f.store)
        #expect(reply.all == true && reply.sessionID == nil && reply.tabID == nil)
    }

    @Test func bellClearReplyOmitsUnsetTargetKeys() throws {
        let data = try JSONEncoder().encode(BellClearReply(marked: 2, target: .tab(UUID())))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(object.keys) == ["marked", "tabID"])
    }

    @Test func bellListMalformedPayloadFails() {
        let response = respond(XPCVerb.bellList, Data("{}".utf8), AppStateStore())
        #expect(!response.ok)
        #expect(response.error == "malformed bell list request")
    }

    @Test func bellClearMalformedPayloadFails() {
        let response = respond(XPCVerb.bellClear, nil, AppStateStore())
        #expect(!response.ok)
        #expect(response.error == "malformed bell clear request")
    }

    @Test func bellClearUnknownTabFailsWithUnknownTabID() throws {
        let response = respond(XPCVerb.bellClear, try JSONEncoder().encode(BellClearRequest(target: .tab(UUID()))), AppStateStore())
        #expect(!response.ok)
        #expect(response.error == "unknown tab id")
    }

    @Test func bellJumpReplyReportsJumpedFalseWhenEmpty() throws {
        let response = respond(XPCVerb.bellJump, nil, AppStateStore())
        #expect(response.ok)
        let reply = try JSONDecoder().decode(BellJumpReply.self, from: try #require(response.payload))
        #expect(reply == BellJumpReply(jumped: false))
    }

    @Test func bellJumpReplyCarriesVisitedIDs() throws {
        let f = try AppStateStoreBellCLITests.makeFixture()
        let a2Row = try #require(f.row("a2"))
        let response = respond(XPCVerb.bellJump, nil, f.store)
        let reply = try JSONDecoder().decode(BellJumpReply.self, from: try #require(response.payload))
        #expect(reply == BellJumpReply(jumped: true, id: a2Row.id, sessionID: f.target.id, paneID: f.paneA.id, tabID: f.a2))
    }

    @Test func sessionMuteUnknownSessionFails() throws {
        let response = respond(XPCVerb.sessionMute, try JSONEncoder().encode(SessionMuteRequest(sessionID: UUID(), muted: true)), AppStateStore())
        #expect(!response.ok)
        #expect(response.error == "unknown session id")
    }

    @Test func sessionMuteRoundTrip() throws {
        let f = try AppStateStoreBellCLITests.makeFixture()
        let response = respond(XPCVerb.sessionMute, try JSONEncoder().encode(SessionMuteRequest(sessionID: f.target.id, muted: true)), f.store)
        let reply = try JSONDecoder().decode(SessionMuteReply.self, from: try #require(response.payload))
        #expect(reply == SessionMuteReply(sessionID: f.target.id, muted: true))
        #expect(f.target.notificationsMuted)
    }
}
