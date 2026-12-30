// AppServiceClientDecodeTests.swift

import BattyXPCCore
import Foundation
import Testing
@testable import batty

nonisolated struct AppServiceClientDecodeTests {
    private struct Sample: Codable, Sendable, Equatable {
        let name: String
    }

    @Test func projectListEntryDecodesWithoutRemoteKeys() throws {
        let id = UUID()
        let older = Data(#"{"projects":[{"id":"\#(id.uuidString)","name":"A","rootPath":"/tmp","paneCount":1,"isOpen":false}]}"#.utf8)
        let outcome: AppServiceClient.Outcome<ProjectListReply> = AppServiceClient.decode(XPCResponse(ok: true, payload: older), logLabel: "test")
        guard case .success(let reply) = outcome else {
            Issue.record("expected success, got \(outcome)")
            return
        }
        #expect(reply.projects.first?.remote == nil && reply.projects.first?.opensOn == nil)
        let write = Data(#"{"id":"\#(id.uuidString)","name":"A","rootPath":"/tmp","paneCount":1,"tabCount":1,"created":true,"warnings":[],"appliesOnNextOpen":[]}"#.utf8)
        let decoded = try JSONDecoder().decode(ProjectWriteReply.self, from: write)
        #expect(decoded.remote == nil && decoded.opensOn == nil)
    }

    @Test func okWithADecodablePayloadSucceeds() throws {
        let data = try JSONEncoder().encode(Sample(name: "gordon"))
        let outcome: AppServiceClient.Outcome<Sample> = AppServiceClient.decode(XPCResponse(ok: true, payload: data), logLabel: "test")
        guard case .success(let payload) = outcome else {
            Issue.record("expected success, got \(outcome)")
            return
        }
        #expect(payload == Sample(name: "gordon"))
    }

    @Test(arguments: [Data("not json".utf8), nil])
    func okWithAnUndecodableOrMissingPayloadFails(payload: Data?) {
        let outcome: AppServiceClient.Outcome<Sample> = AppServiceClient.decode(XPCResponse(ok: true, payload: payload), logLabel: "test")
        guard case .requestFailed(let message) = outcome else {
            Issue.record("expected requestFailed, got \(outcome)")
            return
        }
        #expect(message == "app reported failure")
    }

    @Test func notOkReportsTheAppsError() throws {
        let data = try JSONEncoder().encode(Sample(name: "ignored"))
        let outcome: AppServiceClient.Outcome<Sample> = AppServiceClient.decode(XPCResponse(ok: false, payload: data, error: "x"), logLabel: "test")
        guard case .requestFailed(let message) = outcome else {
            Issue.record("expected requestFailed, got \(outcome)")
            return
        }
        #expect(message == "x")
    }

    @Test func appTerminatingIsAppTerminated() {
        let outcome: AppServiceClient.Outcome<Sample> = AppServiceClient.decode(XPCResponse(ok: false, error: XPCTerminationSignal.appTerminating), logLabel: "test")
        guard case .appTerminated = outcome else {
            Issue.record("expected appTerminated, got \(outcome)")
            return
        }
    }
}
