// AppXPCServiceTargetTests.swift

import BattyXPCCore
import Foundation
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

/// Which Session, Pane or Tab a verb acts on: the one that is named, the
/// focused one, or none.
@MainActor
struct AppXPCServiceTargetTests {
    private let testDefaults: TestDefaults
    private let store: AppStateStore

    init() {
        testDefaults = TestDefaults()
        store = AppStateStore(notifier: SpyBellNotifier(), preferences: testDefaults.defaults)
        store.isBattyActiveProvider = { true }
    }

    private func send(_ verb: String, _ payload: some Encodable) async throws -> XPCResponse {
        let service = AppXPCService(store: { [store] in store })
        let request = try JSONEncoder().encode(XPCRequest(verb: verb, payload: try JSONEncoder().encode(payload)))
        let reply: Data = await withCheckedContinuation { continuation in
            service.perform(request, connectionID: nil) { continuation.resume(returning: $0) }
        }
        return try JSONDecoder().decode(XPCResponse.self, from: reply)
    }

    private func reply<T: Decodable>(_ type: T.Type, _ verb: String, _ payload: some Encodable) async throws -> T {
        let response = try await send(verb, payload)
        return try JSONDecoder().decode(type, from: try #require(response.payload, "\(response.error ?? "")"))
    }

    /// The Window, Sessions, Panes, Tabs and what is selected.
    private func layout() -> TopologyPayload { store.topologyPayload() }

    @Test func everyVerbRefusesAnUnknownIDAndChangesNothing() async throws {
        defer { testDefaults.tearDown() }
        store.addSession(title: "Other")
        let session = store.sessions[0]
        session.tree.splitFocusedPane(direction: .horizontal)
        store.selectedSessionID = session.id
        let before = layout(), id = UUID()
        let refusals: [(String, XPCResponse)] = [
            ("unknown pane id", try await send(XPCVerb.paneSplit, PaneSplitRequest(paneID: id, direction: .horizontal))),
            ("unknown pane id", try await send(XPCVerb.paneClose, PaneCloseRequest(paneID: id))),
            ("unknown pane id", try await send(XPCVerb.paneFocus, PaneFocusRequest(paneID: id))),
            ("unknown pane id", try await send(XPCVerb.paneHide, PaneHideRequest(paneID: id))),
            ("unknown pane id", try await send(XPCVerb.paneShow, PaneShowRequest(paneID: id))),
            ("unknown pane id", try await send(XPCVerb.tabNew, TabNewRequest(paneID: id, sourceTabID: nil, command: nil, workingDirectory: nil, background: nil))),
            ("unknown tab id", try await send(XPCVerb.tabFocus, TabFocusRequest(tabID: id))),
            ("unknown session id", try await send(XPCVerb.sessionFocus, SessionFocusRequest(sessionID: id))),
            ("unknown session id", try await send(XPCVerb.sessionClose, SessionCloseRequest(sessionID: id))),
            ("session not found", try await send(XPCVerb.sessionInfo, SessionInfoRequest(sessionID: id))),
            ("unknown tab id", try await send(XPCVerb.notify, NotifyRequest(tabID: id, title: "ghost", body: nil, sound: false))),
        ]
        for (index, (error, response)) in refusals.enumerated() {
            #expect(!response.ok, "request \(index)")
            #expect(response.error == error, "request \(index)")
        }
        #expect(layout() == before)
        #expect(store.bellFeed.entries.isEmpty)
    }

    @Test func sessionInfoWithoutAnIDIsTheSelectedSessionAsInTheList() async throws {
        defer { testDefaults.tearDown() }
        let first = store.sessions[0], second = try #require(store.addSession(title: "Second"))
        second.tree.splitFocusedPane(direction: .vertical)
        for target in [first, second, first] {
            _ = try await reply(SessionFocusReply.self, XPCVerb.sessionFocus, SessionFocusRequest(sessionID: target.id))
            let info = try await reply(TopologySessionPayload.self, XPCVerb.sessionInfo, SessionInfoRequest(sessionID: nil))
            #expect(info.id == target.id)
            #expect(info.isActive)
            let list = try await reply(TopologyPayload.self, XPCVerb.list, ListRequest())
            let sessions = list.windows.flatMap(\.sessions)
            #expect(sessions.map(\.id) == [first.id, second.id])
            for session in sessions {
                #expect(try await reply(TopologySessionPayload.self, XPCVerb.sessionInfo, SessionInfoRequest(sessionID: session.id)) == session)
            }
        }
    }

    @Test func aSplitWithoutAPaneSplitsTheFocusedOne() async throws {
        defer { testDefaults.tearDown() }
        let session = store.sessions[0]
        let first = session.tree.allPanes[0]
        let second = session.tree.splitFocusedPane(direction: .horizontal)
        session.tree.splitFocusedPane(direction: .horizontal)
        #expect(store.focusPaneForXPC(id: second.id) == .focused)
        let split = try await reply(PaneSplitReply.self, XPCVerb.paneSplit, PaneSplitRequest(paneID: nil, direction: .vertical))
        #expect(session.tree.allPanes.map(\.id)[0 ... 2] == [first.id, second.id, split.paneID])
        guard case .split(_, .horizontal, _, .leaf(let left), .split(_, .horizontal, _, .split(_, .vertical, _, .leaf(let top), .leaf(let bottom)), _)) = session.tree.root else {
            Issue.record("the new Pane isn't under the focused one: \(session.tree.root)")
            return
        }
        #expect([left.id, top.id, bottom.id] == [first.id, second.id, split.paneID])
    }

    @Test func splitAndCloseInABackgroundSessionLeaveTheSelection() async throws {
        defer { testDefaults.tearDown() }
        let selected = store.sessions[0], background = try #require(store.addSession(title: "Background"))
        store.selectedSessionID = selected.id
        let pane = background.tree.focusedPaneID
        let split = try await reply(PaneSplitReply.self, XPCVerb.paneSplit, PaneSplitRequest(paneID: pane, direction: .horizontal))
        #expect(background.tree.allPanes.map(\.id) == [pane, split.paneID])
        #expect(selected.tree.allPanes.count == 1)
        #expect(store.selectedSessionID == selected.id)
        let closed = try await reply(PaneCloseReply.self, XPCVerb.paneClose, PaneCloseRequest(paneID: split.paneID))
        #expect(closed.sessionID == background.id)
        #expect(background.tree.allPanes.map(\.id) == [pane])
        #expect(store.selectedSessionID == selected.id)
    }

    @Test func notifyWithoutATabGoesToTheTerminalInFrontOfTheUser() async throws {
        defer { testDefaults.tearDown() }
        let session = store.sessions[0]
        let terminal = session.tree.splitFocusedPane(direction: .horizontal)
        let request = NotifyRequest(tabID: nil, title: "Done", body: nil, sound: false)
        let looking = try await reply(NotifyReply.self, XPCVerb.notify, request)
        #expect(looking.result == .dropped)
        #expect(looking.dropReason == .focused)
        #expect(looking.tabID == terminal.activeTabID)
        #expect(store.bellFeed.entries.isEmpty)

        let view = session.tree.splitPane(id: terminal.id, direction: .vertical, kind: .gitStatus, contentFactory: { _ in nil }, isSessionSelected: true)
        #expect(view != nil && session.tree.focusedPaneID == view?.id, "precondition")
        let besideAView = try await reply(NotifyReply.self, XPCVerb.notify, request)
        #expect(besideAView.result == .recorded)
        #expect(besideAView.tabID == terminal.activeTabID)
        #expect(store.bellFeed.entries.map(\.tabID) == [terminal.activeTabID])
    }
}
