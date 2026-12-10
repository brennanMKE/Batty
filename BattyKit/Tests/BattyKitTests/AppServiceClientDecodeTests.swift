// AppServiceClientDecodeTests.swift

import BattyXPCCore
import Foundation
import Testing
@testable import batty

nonisolated struct AppServiceClientDecodeTests {
    private struct Sample: Codable, Sendable, Equatable {
        let name: String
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
