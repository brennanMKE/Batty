// AppXPCServicePaneSplitCommandTests.swift

import BattyXPCCore
import Foundation
import Testing
@testable import BattyKit

/// Each test owns its Session on `AppStateStore.shared`, as in
/// `AppXPCServicePaneSplitUniqueTests`.
struct AppXPCServicePaneSplitCommandTests {

    private func performPaneSplit(_ request: PaneSplitRequest) async throws -> XPCResponse {
        let service = AppXPCService()
        let requestData = try JSONEncoder().encode(XPCRequest(verb: XPCVerb.paneSplit, payload: try JSONEncoder().encode(request)))
        let responseData: Data = await withCheckedContinuation { continuation in
            service.perform(requestData) { data in
                continuation.resume(returning: data)
            }
        }
        return try JSONDecoder().decode(XPCResponse.self, from: responseData)
    }

    @Test func performPaneSplitRefusesAMultiLineCommand() async throws {
        let session = AppStateStore.shared.addSession(title: "AppXPCServicePaneSplitCommandTests-multi")!
        let target = session.focusedPaneAnyKind.id
        let beforeCount = session.tree.allPanes.count

        let response = try await performPaneSplit(PaneSplitRequest(paneID: target, direction: .horizontal, command: "echo one\necho two"))

        #expect(response.ok == false)
        #expect(response.error == LaunchCommandRule.newlineError)
        #expect(session.tree.allPanes.count == beforeCount)
    }

    @Test func performPaneSplitAcceptsASingleLineCommand() async throws {
        let session = AppStateStore.shared.addSession(title: "AppXPCServicePaneSplitCommandTests-single")!
        let target = session.focusedPaneAnyKind.id

        let response = try await performPaneSplit(PaneSplitRequest(paneID: target, direction: .horizontal, command: "echo one; echo two"))

        #expect(response.ok == true)
        let reply = try JSONDecoder().decode(PaneSplitReply.self, from: try #require(response.payload))
        #expect(reply.created == true)
    }
}
