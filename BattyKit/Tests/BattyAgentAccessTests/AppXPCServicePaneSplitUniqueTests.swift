// AppXPCServicePaneSplitUniqueTests.swift

import Foundation
import Testing
@testable import BattyKit

/// Covers `AppXPCService.perform`'s `paneSplit` case (#0383 review). Each test owns a throwaway store injected into `AppXPCService`.
@MainActor
struct AppXPCServicePaneSplitUniqueTests {
    private let testDefaults = TestDefaults()
    private let store: AppStateStore

    init() {
        store = AppStateStore(preferences: testDefaults.defaults)
    }

    private func performPaneSplit(_ request: PaneSplitRequest) async throws -> XPCResponse {
        let service = AppXPCService(store: { [store] in store })
        let requestData = try JSONEncoder().encode(XPCRequest(verb: XPCVerb.paneSplit, payload: try JSONEncoder().encode(request)))
        let responseData: Data = await withCheckedContinuation { continuation in
            service.perform(requestData) { data in
                continuation.resume(returning: data)
            }
        }
        return try JSONDecoder().decode(XPCResponse.self, from: responseData)
    }

    @Test func performPaneSplitWithUniqueMatchReturnsTheExistingPaneAndCreatesNothing() async throws {
        let session = store.addSession(title: "AppXPCServicePaneSplitUniqueTests-match")!
        let target = session.focusedPaneAnyKind.id
        let existing = store.splitPane(id: target, direction: .horizontal, kind: .gitStatus, contentFactory: { _ in nil })
        let beforeCount = session.tree.allPanes.count
        session.tree.focusedPaneID = target

        let response = try await performPaneSplit(PaneSplitRequest(paneID: target, direction: .horizontal, kind: .gitStatus, unique: true))

        #expect(response.ok == true)
        let reply = try JSONDecoder().decode(PaneSplitReply.self, from: try #require(response.payload))
        #expect(reply.paneID == existing)
        #expect(reply.created == false)
        #expect(session.tree.allPanes.count == beforeCount,
                "a matched --unique must not create a new pane")
        #expect(session.tree.focusedPaneID == target, "a matched --unique must not move focus")
    }

    @Test func performPaneSplitWithUniqueTrueAndTerminalKindFallsThroughToCreating() async throws {
        let session = store.addSession(title: "AppXPCServicePaneSplitUniqueTests-terminal")!
        let target = session.focusedPaneAnyKind.id
        let beforeCount = session.tree.allPanes.count

        // `kind` omitted (nil) means terminal, matching the CLI's own
        // default-to-terminal encoding — `findUniquePane` guards `kind !=
        // .terminal`, so this must fall through to an ordinary create
        // rather than matching the target pane itself.
        let response = try await performPaneSplit(PaneSplitRequest(paneID: target, direction: .horizontal, unique: true))

        #expect(response.ok == true)
        let reply = try JSONDecoder().decode(PaneSplitReply.self, from: try #require(response.payload))
        #expect(reply.paneID != target, "must actually split, not return the caller's own pane id")
        #expect(reply.created == true)
        #expect(session.tree.allPanes.count == beforeCount + 1)
    }

    /// Tidiness item from #0383's own Notes: "an existing test asserting
    /// that omitting `--view` keeps every split a terminal split must
    /// still pass, and a `--view` split without `--unique` must still
    /// produce a second Pane." The model-layer tests
    /// (`AppStateStorePaneSplitTests`) and the fall-through case above
    /// cover this implicitly; this is the explicit XPC-layer version with
    /// `unique` left `nil` altogether (not merely `false`), matching what
    /// the CLI actually sends when `--unique` is omitted.
    @Test func performPaneSplitWithUniqueNilAlwaysCreates() async throws {
        let session = store.addSession(title: "AppXPCServicePaneSplitUniqueTests-nil")!
        let target = session.focusedPaneAnyKind.id
        let beforeCount = session.tree.allPanes.count

        let response = try await performPaneSplit(PaneSplitRequest(paneID: target, direction: .horizontal, kind: .gitStatus))

        #expect(response.ok == true)
        let reply = try JSONDecoder().decode(PaneSplitReply.self, from: try #require(response.payload))
        #expect(reply.paneID != target)
        #expect(reply.created == true)
        #expect(session.tree.allPanes.count == beforeCount + 1)

        // Running the identical request again must create a *second* new
        // pane, not find-or-create it — `unique: nil` never dedupes.
        let secondResponse = try await performPaneSplit(PaneSplitRequest(paneID: target, direction: .horizontal, kind: .gitStatus))
        let secondReply = try JSONDecoder().decode(PaneSplitReply.self, from: try #require(secondResponse.payload))
        #expect(secondReply.paneID != reply.paneID)
        #expect(secondReply.created == true)
        #expect(session.tree.allPanes.count == beforeCount + 2)
    }

    @Test(arguments: [false, true])
    func paneSplitRefusesTheUnavailableKind(unique: Bool) async throws {
        let session = store.addSession(title: "AppXPCServicePaneSplitUniqueTests-unavailable")!
        let target = session.focusedPaneAnyKind.id
        let beforeCount = session.tree.allPanes.count

        let response = try await performPaneSplit(PaneSplitRequest(paneID: target, direction: .horizontal, kind: .unavailable, unique: unique))

        #expect(response.ok == false)
        #expect(response.error == #"unknown view kind "unavailable""#)
        #expect(session.tree.allPanes.count == beforeCount)
        #expect(!session.tree.allPanes.contains { $0.kind == .unavailable })
    }

    // MARK: - The view's own option

    /// `--pid` and `--path` as they reach the new Pane's content. The Session isn't the
    /// selected one, so nothing is sampled or scanned.
    private func content(splitting kind: PaneContentKind, options: [String: String]) async throws -> any PaneContentLifecycle {
        let session = store.sessions[0]
        store.addSession(title: "AppXPCServicePaneSplitUniqueTests-selected")
        try #require(store.windows[0].selectedSessionID != session.id)
        let response = try await performPaneSplit(PaneSplitRequest(paneID: session.focusedPaneAnyKind.id, direction: .horizontal, kind: kind, viewOptions: options))
        let reply = try JSONDecoder().decode(PaneSplitReply.self, from: try #require(response.payload))
        let content = try #require(session.tree.allPanes.first { $0.id == reply.paneID }?.content)
        #expect(content.lifecyclePhase == .suspended)
        return content
    }

    @Test func aPidPinsTheNewPaneToThatProcess() async throws {
        let content = try await content(splitting: .processStatus, options: ["pid": "4242"])
        #expect((content as? ProcessStatusPaneContent)?.target == .pinned(4242))
        content.tearDown()
    }

    @Test func aPathIsTheFolderOfTheNewPane() async throws {
        let content = try await content(splitting: .gitStatus, options: ["path": "/nonexistent/repo"])
        #expect((content as? GitStatusPaneContent)?.directoryPath == "/nonexistent/repo")
        content.tearDown()
    }

    // MARK: - focus (#0744)

    @Test func performPaneSplitWithAViewKeepsFocusOnTheTargetPane() async throws {
        let session = store.addSession(title: "AppXPCServicePaneSplitUniqueTests-view-focus")!
        let target = session.tree.focusedPaneID

        let response = try await performPaneSplit(PaneSplitRequest(paneID: target, direction: .horizontal, kind: .gitStatus))

        #expect(response.ok == true)
        let reply = try JSONDecoder().decode(PaneSplitReply.self, from: try #require(response.payload))
        #expect(reply.paneID != target)
        #expect(session.tree.focusedPaneID == target)
    }

    @Test func performPaneSplitOfATerminalStillMovesFocus() async throws {
        let session = store.addSession(title: "AppXPCServicePaneSplitUniqueTests-terminal-focus")!
        let target = session.tree.focusedPaneID

        let response = try await performPaneSplit(PaneSplitRequest(paneID: target, direction: .horizontal))

        #expect(response.ok == true)
        let reply = try JSONDecoder().decode(PaneSplitReply.self, from: try #require(response.payload))
        #expect(session.tree.focusedPaneID == reply.paneID)
    }
}
