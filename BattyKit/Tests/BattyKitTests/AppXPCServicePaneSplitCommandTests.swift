// AppXPCServicePaneSplitCommandTests.swift

import BattyXPCCore
import Foundation
import Testing
@testable import BattyKit

/// Each test owns a throwaway store injected into `AppXPCService`.
@MainActor
struct AppXPCServicePaneSplitCommandTests {

    private func performPaneSplit(_ store: AppStateStore, _ request: PaneSplitRequest) async throws -> XPCResponse {
        let service = AppXPCService(store: { store })
        let requestData = try JSONEncoder().encode(XPCRequest(verb: XPCVerb.paneSplit, payload: try JSONEncoder().encode(request)))
        let responseData: Data = await withCheckedContinuation { continuation in
            service.perform(requestData) { data in
                continuation.resume(returning: data)
            }
        }
        return try JSONDecoder().decode(XPCResponse.self, from: responseData)
    }

    @Test func performPaneSplitRefusesAMultiLineCommand() async throws {
        let testDefaults = TestDefaults()
        let store = AppStateStore(preferences: testDefaults.defaults)
        let session = store.addSession(title: "AppXPCServicePaneSplitCommandTests-multi")!
        let target = session.focusedPaneAnyKind.id
        let beforeCount = session.tree.allPanes.count

        let response = try await performPaneSplit(store, PaneSplitRequest(paneID: target, direction: .horizontal, command: "echo one\necho two"))

        #expect(response.ok == false)
        #expect(response.error == LaunchCommandRule.newlineError)
        #expect(session.tree.allPanes.count == beforeCount)
    }

    @Test func performPaneSplitAcceptsASingleLineCommand() async throws {
        let testDefaults = TestDefaults()
        let store = AppStateStore(preferences: testDefaults.defaults)
        let session = store.addSession(title: "AppXPCServicePaneSplitCommandTests-single")!
        let target = session.focusedPaneAnyKind.id

        let response = try await performPaneSplit(store, PaneSplitRequest(paneID: target, direction: .horizontal, command: "echo one; echo two"))

        #expect(response.ok == true)
        let reply = try JSONDecoder().decode(PaneSplitReply.self, from: try #require(response.payload))
        #expect(reply.created == true)
    }
}
