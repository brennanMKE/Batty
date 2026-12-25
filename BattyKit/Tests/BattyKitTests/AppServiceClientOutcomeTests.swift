// AppServiceClientOutcomeTests.swift

import ArgumentParser
import BattyXPCCore
import Foundation
import Testing
@testable import batty
@testable import BattyKit

/// An app that takes a request and never answers it, as one from before
/// `XPCRequest.startBy` does while it is frozen.
private nonisolated final class SilentApp: NSObject, AppServiceProtocol, NSXPCListenerDelegate, @unchecked Sendable {
    let hangsUp: Bool

    init(hangsUp: Bool) { self.hangsUp = hangsUp }

    func ping(reply: @escaping @Sendable (String) -> Void) {}
    func watch(_ request: Data, reply: @escaping @Sendable (Data) -> Void) {}

    func perform(_ request: Data, reply: @escaping @Sendable (Data) -> Void) {
        if hangsUp { NSXPCConnection.current()?.invalidate() }
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = XPCInterfaces.appService
        connection.exportedObject = self
        connection.resume()
        return true
    }
}

nonisolated struct AppServiceClientOutcomeTests {
    private func exchange(with app: SilentApp?, timeout: TimeInterval, grace: TimeInterval) -> AppServiceClient.Outcome<XPCResponse> {
        let listener = NSXPCListener.anonymous()
        listener.delegate = app
        listener.resume()
        defer { listener.invalidate() }
        let endpoint = listener.endpoint
        func send() -> AppServiceClient.Outcome<XPCResponse> {
            AppServiceClient.exchange(verb: XPCVerb.paneSplit, requestPayload: nil, endpoint: endpoint, timeout: timeout, grace: grace, logLabel: "test")
        }
        if app == nil {
            // `invalidate` returns before the endpoint is dead. A request sent
            // in between is taken and lost, which is `noAnswer`, and its end
            // says that the endpoint is dead.
            listener.invalidate()
            _ = send()
        }
        return send()
    }

    @Test func noReplyIsNoAnswerNotUnavailable() {
        guard case .noAnswer(XPCVerb.paneSplit) = exchange(with: SilentApp(hangsUp: false), timeout: 0, grace: 0) else {
            Issue.record("a request without an answer was reported as something else")
            return
        }
    }

    @Test func aLostConnectionDuringARequestIsNoAnswer() {
        let outcome = exchange(with: SilentApp(hangsUp: true), timeout: 30, grace: 0)
        guard case .noAnswer = outcome else {
            Issue.record("got \(outcome)")
            return
        }
    }

    @Test func aDeadEndpointIsUnreachable() {
        let outcome = exchange(with: nil, timeout: 30, grace: 0)
        guard case .unreachable = outcome else {
            Issue.record("got \(outcome)")
            return
        }
    }

    @Test func startByIsTheLimitButAtMostTenSeconds() {
        #expect(AppServiceClient.startBy(timeout: 3, now: 5) == 3_000_000_005)
        #expect(AppServiceClient.startBy(timeout: 3600, now: 5) == 10_000_000_005)
        #expect(AppServiceClient.startBy(timeout: -1, now: 5) == 5)
    }

    @Test func aBusyReplyIsNotStarted() {
        let outcome: AppServiceClient.Outcome<StatusPayload> = AppServiceClient.decode(XPCResponse(ok: false, error: XPCNotStartedSignal.busy), logLabel: "test")
        #expect(outcome.failure?.exitCode == 13)
    }

    @Test func failMapsEachOutcomeToItsTextAndCode() throws {
        typealias Outcome = AppServiceClient.Outcome<StatusPayload>
        let expected: [(Outcome, String, Int32)] = [
            (.unreachable, "app unavailable", 3),
            (.requestFailed("no such pane"), "request failed — no such pane", 4),
            (.appTerminated, "app terminated", 5),
            (.noAnswer(verb: XPCVerb.paneSplit), "No answer came back, so it isn't known whether Batty did this. It may have been done: check there before trying again.", 5),
            (.noAnswer(verb: XPCVerb.notify), "No answer came back, so it isn't known whether Batty did this. The notification may have been shown.", 5),
            (.notStarted, "Batty is busy and didn't get to this in time, so nothing was done. Try again.", 13),
        ]
        for (outcome, message, code) in expected {
            #expect(outcome.failure?.message == message)
            #expect(throws: ExitCode(code)) { try outcome.fail() }
        }
    }

    @Test func aReadOnlyVerbDoesNotSayItMayHaveBeenDone() {
        for verb in XPCVerb.readOnly {
            #expect(UnansweredText.noAnswer(verb: verb) == "No answer came back from Batty. Try again.")
        }
    }

    /// A verb path such as `pane state` is `paneState` over XPC.
    @Test @MainActor func readOnlyVerbsMatchTheCapabilitiesHints() throws {
        let verbs = Set(try everyXPCVerb())
        #expect(XPCVerb.readOnly.isSubset(of: verbs))
        for (path, archetype) in CapabilitiesCommand.leafArchetypeByVerbPath {
            let words = path.split(separator: " ")
            let verb = words.enumerated().map { $0.offset == 0 ? String($0.element) : $0.element.capitalized }.joined()
            guard verbs.contains(verb) else { continue }
            #expect(XPCVerb.readOnly.contains(verb) == CapabilitiesCommand.annotationsByArchetype[archetype]?.readOnlyHint, "\(path)")
        }
    }
}
