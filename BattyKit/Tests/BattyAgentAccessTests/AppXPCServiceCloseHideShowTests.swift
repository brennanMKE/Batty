// AppXPCServiceCloseHideShowTests.swift

import Foundation
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

/// Covers `AppXPCService.perform`'s `sessionClose`/`paneHide`/`paneShow`
/// cases (#0382 review round 1, finding B1) — the only tests anywhere in
/// the unit tests that exercise these three verbs through the real
/// `AppXPCService.perform` dispatcher rather than only the `AppStateStore`
/// methods (`closeSessionForXPC`/`hidePaneForXPC`/`showPaneForXPC`) it
/// calls. Round 1 shipped with zero coverage at this layer: a reviewer
/// mutation that collapsed `paneHide`'s `case .hidden, .alreadyHidden:`
/// success branch so `.alreadyHidden` resolved the generic `"unknown pane
/// id"` failure reply — turning idempotent `pane hide` on an
/// already-hidden Pane into exit `4` with the wrong message — passed the
/// entire 1418-test suite, because nothing exercised the verb-string ->
/// `AppStateStore` outcome -> `XPCResponse` mapping, or the *distinctness*
/// of the stderr-facing error strings the issue pins ("distinct stderr
/// messages for each cause so an agent can act on them").
///
/// Each test owns a throwaway store injected into `AppXPCService`.
///
/// **`SessionCloseOutcome.needsConfirmation`** is covered at this layer too
/// (#0398, `performSessionCloseWithABusyTabReturnsNeedsConfirmationFailure`)
/// via `TabRuntime.needsConfirmCloseOverride`, which makes the verb-string ->
/// outcome -> `XPCResponse` mapping (and its error string) testable without a
/// process. It is also reachable for real through a running tracked command
/// (`sessionCloseOfARunningCommandTabRepliesRunningProcess`); a command typed
/// into the shell is not, because the polyfill still stubs the terminal's own
/// `needsConfirmClose` to `false` (`TerminalViewState+Polyfill.swift`).
@MainActor
struct AppXPCServiceCloseHideShowTests {
    private let testDefaults = TestDefaults()
    private let store: AppStateStore

    init() {
        store = AppStateStore(preferences: testDefaults.defaults)
    }

    private func performSessionClose(_ request: SessionCloseRequest) async throws -> XPCResponse {
        try await perform(verb: XPCVerb.sessionClose, payload: try JSONEncoder().encode(request))
    }

    private func performPaneHide(_ request: PaneHideRequest) async throws -> XPCResponse {
        try await perform(verb: XPCVerb.paneHide, payload: try JSONEncoder().encode(request))
    }

    private func performPaneShow(_ request: PaneShowRequest) async throws -> XPCResponse {
        try await perform(verb: XPCVerb.paneShow, payload: try JSONEncoder().encode(request))
    }

    private func perform(verb: String, payload: Data) async throws -> XPCResponse {
        let service = AppXPCService(store: { [store] in store })
        let requestData = try JSONEncoder().encode(XPCRequest(verb: verb, payload: payload))
        let responseData: Data = await withCheckedContinuation { continuation in
            service.perform(requestData) { data in
                continuation.resume(returning: data)
            }
        }
        return try JSONDecoder().decode(XPCResponse.self, from: responseData)
    }

    // MARK: - pane hide: idempotence must resolve `ok: true`, not a failure
    // (the exact case the reviewer's mutation broke)

    @Test func performPaneHideOnAnAlreadyHiddenPaneReturnsOK() async throws {
        let session = store.addSession(title: "AppXPCServiceCloseHideShowTests-hide-already-hidden")!
        let paneA = session.tree.allPanes[0]
        let paneB = session.tree.splitFocusedPane(direction: .horizontal)
        store.hidePane(id: paneB.id)
        #expect(paneB.isHidden, "precondition: paneB starts hidden")

        let response = try await performPaneHide(PaneHideRequest(paneID: paneB.id))

        #expect(response.ok == true, "hiding an already-hidden pane must succeed quietly (idempotent), not fail")
        #expect(response.error == nil)
        _ = try JSONDecoder().decode(PaneHideReply.self, from: try #require(response.payload))
        #expect(paneB.isHidden)
        #expect(!paneA.isHidden)
    }

    @Test func performPaneHideHidesAVisiblePane() async throws {
        let session = store.addSession(title: "AppXPCServiceCloseHideShowTests-hide-visible")!
        let paneA = session.tree.allPanes[0]
        let paneB = session.tree.splitFocusedPane(direction: .horizontal)
        #expect(!paneB.isHidden, "precondition: paneB starts visible")

        let response = try await performPaneHide(PaneHideRequest(paneID: paneB.id))

        #expect(response.ok == true)
        #expect(paneB.isHidden, "the actual mutation must have run through this seam, not just returned success")
        #expect(!paneA.isHidden)
    }

    @Test func performPaneHideWithStalePaneIDReturnsUnknownPaneIDFailure() async throws {
        let response = try await performPaneHide(PaneHideRequest(paneID: UUID()))

        #expect(response.ok == false)
        #expect(response.error == "unknown pane id")
    }

    @Test func performPaneHideOnASessionsLastVisiblePaneRefusesWithADistinctMessage() async throws {
        let session = store.addSession(title: "AppXPCServiceCloseHideShowTests-hide-last-visible")!
        let onlyPane = session.tree.allPanes[0]

        let response = try await performPaneHide(PaneHideRequest(paneID: onlyPane.id))

        #expect(response.ok == false)
        #expect(response.error == "refusing to hide the session's last visible pane",
                "must be distinct from the stale-id message above so an agent can tell the two causes apart")
        #expect(!onlyPane.isHidden, "a refused hide must leave the pane visible")
    }

    // MARK: - pane show: idempotence must resolve `ok: true`, not a failure

    @Test func performPaneShowOnAnAlreadyVisiblePaneReturnsOK() async throws {
        let session = store.addSession(title: "AppXPCServiceCloseHideShowTests-show-already-visible")!
        let onlyPane = session.tree.allPanes[0]
        #expect(!onlyPane.isHidden, "precondition: onlyPane starts visible")

        let response = try await performPaneShow(PaneShowRequest(paneID: onlyPane.id))

        #expect(response.ok == true, "showing an already-visible pane must succeed quietly (idempotent), not fail")
        #expect(response.error == nil)
        _ = try JSONDecoder().decode(PaneShowReply.self, from: try #require(response.payload))
        #expect(!onlyPane.isHidden)
    }

    @Test func performPaneShowShowsAHiddenPane() async throws {
        let session = store.addSession(title: "AppXPCServiceCloseHideShowTests-show-hidden")!
        let paneA = session.tree.allPanes[0]
        let paneB = session.tree.splitFocusedPane(direction: .horizontal)
        store.hidePane(id: paneB.id)
        #expect(paneB.isHidden, "precondition: paneB starts hidden")

        let response = try await performPaneShow(PaneShowRequest(paneID: paneB.id))

        #expect(response.ok == true)
        #expect(!paneB.isHidden, "the actual mutation must have run through this seam, not just returned success")
        #expect(!paneA.isHidden)
    }

    @Test func performPaneShowWithStalePaneIDReturnsUnknownPaneIDFailure() async throws {
        let response = try await performPaneShow(PaneShowRequest(paneID: UUID()))

        #expect(response.ok == false)
        #expect(response.error == "unknown pane id")
    }

    // MARK: - session close

    @Test func performSessionCloseClosesANonLastSession() async throws {
        // The store's seeded Session plus the one `addSession` adds here
        // mean this close is never the last-session refusal.
        let session = store.addSession(title: "AppXPCServiceCloseHideShowTests-session-close")!
        #expect(store.windows.contains { window in window.sessions.contains { $0.id == session.id } },
                "precondition: the session exists before the close")
        let tabIDs = session.tree.allPanes.flatMap { $0.tabs.map(\.id) }

        let response = try await performSessionClose(SessionCloseRequest(sessionID: session.id))

        #expect(response.ok == true)
        #expect(response.error == nil)
        let reply = try JSONDecoder().decode(SessionCloseReply.self, from: try #require(response.payload))
        #expect(reply.sessionID == session.id)
        #expect(reply.closedTabIDs == tabIDs)
        #expect(!store.windows.contains { window in window.sessions.contains { $0.id == session.id } },
                "the actual mutation must have run through this seam, not just returned success")
    }

    @Test func performSessionCloseWithStaleSessionIDReturnsUnknownSessionIDFailure() async throws {
        let response = try await performSessionClose(SessionCloseRequest(sessionID: UUID()))

        #expect(response.ok == false)
        #expect(response.error == "unknown session id")
    }

    /// #0398: `.needsConfirmation` is no longer unreachable at this layer
    /// either — `TabRuntime.needsConfirmCloseOverride` forces the signal on
    /// this session's own tab, so the full `verb string -> AppStateStore
    /// outcome -> XPCResponse` mapping this file exists to cover (see the
    /// doc comment above) now includes the refusal path too, error string
    /// included.
    @Test func performSessionCloseWithABusyTabReturnsNeedsConfirmationFailure() async throws {
        let session = store.addSession(title: "AppXPCServiceCloseHideShowTests-session-close-busy")!
        let tab = session.tree.allPanes[0].tabs[0]
        tab.needsConfirmCloseOverride = true
        // A refused close leaves the Session busy; clear the override and
        // close it so its Tabs are freed with the store.
        defer {
            tab.needsConfirmCloseOverride = nil
            _ = store.closeSessionForXPC(id: session.id)
        }

        let response = try await performSessionClose(SessionCloseRequest(sessionID: session.id))

        #expect(response.ok == false)
        #expect(response.error == "session is running a command; pass --force (MCP force: true) to end it and close")
        #expect(store.windows.contains { window in window.sessions.contains { $0.id == session.id } },
                "a refused close must leave the session untouched")
    }

    @Test func paneCloseOfARunningCommandTabRepliesRunningProcess() async throws {
        let session = store.addSession(title: "AppXPCServiceCloseHideShowTests-pane-close-running")!
        let pane = session.tree.allPanes[0]
        _ = session.tree.splitFocusedPane(direction: .horizontal)
        let busy = pane.addTab(command: "make watch")
        busy.startWrappedCommand()
        #expect(busy.commandRun.phase.isRunning)
        defer { _ = store.closeSessionForXPC(id: session.id, force: true) }

        let response = try await perform(verb: XPCVerb.paneClose, payload: try JSONEncoder().encode(PaneCloseRequest(paneID: pane.id)))

        #expect(response.ok == false)
        #expect(response.error == "pane is running make watch; pass --force (MCP force: true) to end it and close")
        #expect(session.tree.allPanes.contains { $0.id == pane.id })
    }

    @Test func sessionCloseOfARunningCommandTabRepliesRunningProcess() async throws {
        let session = store.addSession(title: "AppXPCServiceCloseHideShowTests-session-close-running")!
        let busy = session.tree.allPanes[0].addTab(command: "make watch")
        busy.startWrappedCommand()
        #expect(busy.commandRun.phase.isRunning)
        defer { _ = store.closeSessionForXPC(id: session.id, force: true) }

        let response = try await performSessionClose(SessionCloseRequest(sessionID: session.id))

        #expect(response.ok == false)
        #expect(response.error == "session is running make watch; pass --force (MCP force: true) to end it and close")
    }

    @Test func performSessionCloseOfTheLastSessionRefuses() async throws {
        let sessions = store.windows.flatMap(\.sessions)
        #expect(sessions.count == 1, "precondition: the store holds one Session")
        let only = try #require(sessions.first)

        let response = try await performSessionClose(SessionCloseRequest(sessionID: only.id, force: true))

        #expect(response.ok == false)
        #expect(response.error == "refusing to close the app's last session")
    }
}
