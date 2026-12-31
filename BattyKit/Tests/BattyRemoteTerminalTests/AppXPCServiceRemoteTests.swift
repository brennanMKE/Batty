// AppXPCServiceRemoteTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BattyXPCCore
import Foundation
import Testing

@MainActor
struct AppXPCServiceRemoteTests {
    private func perform(_ store: AppStateStore, verb: String, payload: Data?) async throws -> XPCResponse {
        let service = AppXPCService(store: { store }, clock: TestClock(), resolvedShell: { "/bin/zsh" })
        let requestData = try JSONEncoder().encode(XPCRequest(verb: verb, payload: payload))
        let data: Data = await withCheckedContinuation { continuation in
            service.perform(requestData, connectionID: nil) { continuation.resume(returning: $0) }
        }
        return try JSONDecoder().decode(XPCResponse.self, from: data)
    }

    @Test func failureReplyCarriesRemoteErrorPayload() async throws {
        let f = RemoteCLIFixture(optIn: false)
        defer { f.tearDown() }
        let response = try await perform(f.store, verb: XPCVerb.remoteList, payload: try JSONEncoder().encode(RemoteListRequest()))
        #expect(!response.ok)
        let error = try JSONDecoder().decode(RemoteErrorPayload.self, from: try #require(response.payload))
        #expect(error.kind == RemoteErrorPayload.featureOffKind)
        #expect(response.error == error.message)
    }

    @Test func malformedRequestIsRefused() async throws {
        let f = RemoteCLIFixture()
        defer { f.tearDown() }
        let response = try await perform(f.store, verb: XPCVerb.remoteOutput, payload: Data("{}".utf8))
        #expect(!response.ok)
        #expect(response.payload == nil)
        #expect(response.error == "malformed remoteOutput request")
    }

    @Test func eachVerbRoutesToItsHandler() async throws {
        let f = RemoteCLIFixture(optIn: false)
        defer { f.tearDown() }
        let encoder = JSONEncoder()
        let payloads: [String: Data?] = [
            XPCVerb.remoteServers: nil,
            XPCVerb.remoteList: try encoder.encode(RemoteListRequest()),
            XPCVerb.remoteOutput: try encoder.encode(RemoteOutputRequest(terminalID: "t1")),
            XPCVerb.remoteUsage: try encoder.encode(RemoteUsageRequest()),
            XPCVerb.remoteOpen: try encoder.encode(RemoteOpenRequest()),
            XPCVerb.remoteAttach: try encoder.encode(RemoteAttachRequest(terminalID: "t1", observe: true)),
            XPCVerb.remoteTerminate: try encoder.encode(RemoteTerminateRequest(terminalID: "t1")),
            XPCVerb.remoteSet: try encoder.encode(RemoteSetRequest(terminalID: "t1", addTags: ["a"])),
        ]
        #expect(Set(payloads.keys) == Set(XPCVerb.remoteVerbs))
        for verb in XPCVerb.remoteVerbs {
            let response = try await perform(f.store, verb: verb, payload: payloads[verb] ?? nil)
            let error = try JSONDecoder().decode(RemoteErrorPayload.self, from: try #require(response.payload, "\(verb)"))
            #expect(error.kind == RemoteErrorPayload.featureOffKind, "\(verb)")
        }
    }
}
