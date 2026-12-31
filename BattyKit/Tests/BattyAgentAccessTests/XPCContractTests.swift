// XPCContractTests.swift

import Foundation
import Testing
@testable import BattyKit

// MARK: - Off-actor compile-time isolation guards
//
// Every `@Test` below runs on the MainActor — this test target inherits the
// package's `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` swiftSettings
// (`Package.swift`) — so none of them would notice a future edit that drops
// `nonisolated` from `XPCRequest`/`XPCResponse` or a protocol requirement in
// `XPCProtocols.swift`: a MainActor caller compiles fine against
// main-actor-isolated declarations too. These free functions exist purely
// to fail to *compile* if that discipline regresses — merely including them
// in this file is the guard for the protocol call sites; the round-trip
// helpers are additionally exercised by a `@Test` below so the behavior
// (not just the compile) is checked.

private nonisolated func roundTripOffActor(_ request: XPCRequest) throws -> XPCRequest {
    let data = try JSONEncoder().encode(request)
    return try JSONDecoder().decode(XPCRequest.self, from: data)
}

private nonisolated func roundTripOffActor(_ response: XPCResponse) throws -> XPCResponse {
    let data = try JSONEncoder().encode(response)
    return try JSONDecoder().decode(XPCResponse.self, from: data)
}

private nonisolated func roundTripOffActor(_ payload: StatusPayload) throws -> StatusPayload {
    let data = try JSONEncoder().encode(payload)
    return try JSONDecoder().decode(StatusPayload.self, from: data)
}

private nonisolated func callOffActor(_ broker: any BrokerProtocol) {
    broker.brokerPing { _ in }
    // registerAppEndpoint/appEndpoint (#0270's real call sites) were the
    // two BrokerProtocol requirements #0269 flagged as still compiling with
    // `nonisolated` stripped — closing that gap here, not just in the
    // broker's own conformance, since a nonisolated *implementation*
    // legally satisfies an isolated *requirement* and so isn't itself a
    // guard against the requirement regressing.
    broker.registerAppEndpoint(NSXPCListener.anonymous().endpoint)
    broker.appEndpoint { _ in }
}

private nonisolated func callOffActor(_ appService: any AppServiceProtocol) {
    appService.perform(Data()) { _ in }
    // ping (#0271's real call site — AppServiceClient.status's error paths
    // and PingCommand-equivalent use — was the one AppServiceProtocol
    // requirement #0269 flagged as still compiling with `nonisolated`
    // stripped) closes that gap the same way registerAppEndpoint/
    // appEndpoint were closed for BrokerProtocol in #0270.
    appService.ping { _ in }
}

/// No XPC involved — pure round-trip and constant-derivation checks for the
/// shared contract in `BattyXPCCore` (#0269).
struct XPCContractTests {

    // MARK: - XPCRequest / XPCResponse round trips

    @Test func xpcRequestRoundTripsWithoutPayload() throws {
        let request = XPCRequest(verb: "status")
        let data = try JSONEncoder().encode(request)
        let decoded = try JSONDecoder().decode(XPCRequest.self, from: data)
        #expect(decoded == request)
        #expect(decoded.verb == "status")
        #expect(decoded.payload == nil)
    }

    @Test func xpcRequestRoundTripsWithPayload() throws {
        let payload = Data("{\"foo\":1}".utf8)
        let request = XPCRequest(verb: "example", payload: payload)
        let data = try JSONEncoder().encode(request)
        let decoded = try JSONDecoder().decode(XPCRequest.self, from: data)
        #expect(decoded == request)
        #expect(decoded.payload == payload)
    }

    @Test func xpcResponseRoundTripsSuccess() throws {
        let payload = Data("{\"pid\":123}".utf8)
        let response = XPCResponse(ok: true, payload: payload)
        let data = try JSONEncoder().encode(response)
        let decoded = try JSONDecoder().decode(XPCResponse.self, from: data)
        #expect(decoded == response)
        #expect(decoded.ok)
        #expect(decoded.error == nil)
    }

    @Test func xpcResponseRoundTripsFailure() throws {
        let response = XPCResponse(ok: false, error: "app unavailable")
        let data = try JSONEncoder().encode(response)
        let decoded = try JSONDecoder().decode(XPCResponse.self, from: data)
        #expect(decoded == response)
        #expect(!decoded.ok)
        #expect(decoded.payload == nil)
        #expect(decoded.error == "app unavailable")
    }

    @Test func xpcRequestRoundTripsOffActor() throws {
        let decoded = try roundTripOffActor(XPCRequest(verb: "status"))
        #expect(decoded.verb == "status")
    }

    @Test func xpcResponseRoundTripsOffActor() throws {
        let decoded = try roundTripOffActor(XPCResponse(ok: true))
        #expect(decoded.ok)
    }

    // MARK: - ServiceNames derivation

    @Test func serviceNamesAgentLabelEqualsBroker() {
        #expect(ServiceNames.agentLabel == ServiceNames.broker)
    }

    @Test func serviceNamesPlistNameIsDerivedFromAgentLabel() {
        // Asserts the actual derivation relationship (plist name = label +
        // ".plist"), not just that the two happen to hold equal literals —
        // recomputing it here from `agentLabel` catches a future edit that
        // reintroduces an independently repeated literal for one of the
        // three constants.
        #expect(ServiceNames.agentPlistName == "\(ServiceNames.agentLabel).plist")
        #expect(ServiceNames.agentPlistName == "\(ServiceNames.broker).plist")
    }

    @Test func serviceNamesAgentBundleProgramIsResourcesBinPath() {
        // The embedding script (#0270) and any Swift call site must agree on
        // this path without repeating the literal.
        #expect(ServiceNames.agentBundleProgram == "Contents/Resources/bin/BattyBroker")
    }

    @Test func serviceNamesAllFourDerivedStringsAreIdentical() {
        // The "four strings" are: plist filename, plist Label, MachServices
        // key, and the connect-time name. The plist filename and Label are
        // represented here by `agentPlistName`/`agentLabel`; the
        // MachServices key and connect-time name are both `broker` itself
        // (the same constant used at both call sites, not two literals).
        let plistFilenameStem = ServiceNames.agentPlistName.replacingOccurrences(of: ".plist", with: "")
        #expect(plistFilenameStem == ServiceNames.agentLabel)
        #expect(ServiceNames.agentLabel == ServiceNames.broker)
    }

    // MARK: - ServiceNames per-variant derivation (#0277)

    @Test func prodDerivedNamesAreByteIdenticalToThePreVariantLiterals() {
        // The no-migration guarantee: existing Prod installs must see
        // exactly these strings, unchanged by variant-awareness landing.
        #expect(ServiceNames.broker(for: .prod) == "co.sstools.Batty.broker")
        #expect(ServiceNames.agentLabel(for: .prod) == "co.sstools.Batty.broker")
        #expect(ServiceNames.agentPlistName(for: .prod) == "co.sstools.Batty.broker.plist")
        #expect(ServiceNames.appBundleIdentifier(for: .prod) == "co.sstools.Batty")
    }

    @Test func betaDerivedNamesAreSuffixedFromBetasBundleIdentifier() {
        #expect(ServiceNames.broker(for: .beta) == "co.sstools.Batty.beta.broker")
        #expect(ServiceNames.agentLabel(for: .beta) == "co.sstools.Batty.beta.broker")
        #expect(ServiceNames.agentPlistName(for: .beta) == "co.sstools.Batty.beta.broker.plist")
        #expect(ServiceNames.appBundleIdentifier(for: .beta) == "co.sstools.Batty.beta")
    }

    @Test(arguments: ServiceNames.Variant.allCases)
    func everyDerivedNameDiffersAcrossVariants(variant: ServiceNames.Variant) {
        let other: ServiceNames.Variant = variant == .prod ? .beta : .prod
        #expect(ServiceNames.broker(for: variant) != ServiceNames.broker(for: other))
        #expect(ServiceNames.agentLabel(for: variant) != ServiceNames.agentLabel(for: other))
        #expect(ServiceNames.agentPlistName(for: variant) != ServiceNames.agentPlistName(for: other))
        #expect(ServiceNames.appBundleIdentifier(for: variant) != ServiceNames.appBundleIdentifier(for: other))
    }

    @Test(arguments: ServiceNames.Variant.allCases)
    func allFourDerivedStringsAreMutuallyConsistentWithinAVariant(variant: ServiceNames.Variant) {
        // Same "four strings" invariant as the un-parameterized test above,
        // now checked per variant: plist filename, Label, MachServices key,
        // and connect-time name must all trace to the same variant.
        let plistFilenameStem = ServiceNames.agentPlistName(for: variant).replacingOccurrences(of: ".plist", with: "")
        #expect(plistFilenameStem == ServiceNames.agentLabel(for: variant))
        #expect(ServiceNames.agentLabel(for: variant) == ServiceNames.broker(for: variant))
        #expect(ServiceNames.broker(for: variant) == "\(ServiceNames.appBundleIdentifier(for: variant)).broker")
    }

    @Test func variantInitFromBundleIdentifierRoundTripsBothVariants() {
        #expect(ServiceNames.Variant(bundleIdentifier: "co.sstools.Batty") == .prod)
        #expect(ServiceNames.Variant(bundleIdentifier: "co.sstools.Batty.beta") == .beta)
    }

    @Test func variantInitFromBundleIdentifierFailsClosedForUnknownOrNilIdentifiers() {
        #expect(ServiceNames.Variant(bundleIdentifier: nil) == nil)
        #expect(ServiceNames.Variant(bundleIdentifier: "") == nil)
        #expect(ServiceNames.Variant(bundleIdentifier: "com.example.SomeOtherApp") == nil)
        // A prefix match must not be treated as a suffix match — a naive
        // `hasPrefix` check would wrongly accept this as Prod.
        #expect(ServiceNames.Variant(bundleIdentifier: "co.sstools.Batty.betaExtra") == nil)
    }

    @Test func cliInstallPathsDifferPerVariantAndAvoidThePathCollision() {
        // #0277 "The single-batty-on-PATH problem": both variants used to
        // default to the same /usr/local/bin/batty destination, so
        // installing from Beta silently repointed Prod's PATH command.
        #expect(ServiceNames.Variant.prod.cliCommandName == "batty")
        #expect(ServiceNames.Variant.prod.cliInstallPath == "/usr/local/bin/batty")
        #expect(ServiceNames.Variant.beta.cliCommandName == "batty-beta")
        #expect(ServiceNames.Variant.beta.cliInstallPath == "/usr/local/bin/batty-beta")
        #expect(ServiceNames.Variant.prod.cliInstallPath != ServiceNames.Variant.beta.cliInstallPath)
    }

    // MARK: - XPCExitCode

    @Test func xpcExitCodeVocabulary() {
        #expect(XPCExitCode.brokerUnreachable == 2)
        #expect(XPCExitCode.appUnavailable == 3)
        #expect(XPCExitCode.requestFailed == 4)
        #expect(XPCExitCode.sessionTerminated == 5)
        #expect(XPCExitCode.appRunningUnregistered == 6)
        #expect(XPCExitCode.appBundleUnresolved == 7)
        #expect(XPCExitCode.awaitingUser == 12)
        #expect(XPCExitCode.notStarted == 13)
        #expect(XPCExitCode.partlyDone == 14)
    }

    @Test func anOldRequestDecodesWithoutADeadline() throws {
        let old = try JSONDecoder().decode(XPCRequest.self, from: Data(#"{"verb":"status"}"#.utf8))
        #expect(old.startBy == nil)
        let new = try JSONEncoder().encode(XPCRequest(verb: "status", startBy: 42))
        #expect(try JSONDecoder().decode(XPCRequest.self, from: new).startBy == 42)
    }

    @Test func xpcExitCodesAreDistinct() {
        let codes: Set<Int32> = [
            XPCExitCode.brokerUnreachable,
            XPCExitCode.appUnavailable,
            XPCExitCode.requestFailed,
            XPCExitCode.sessionTerminated,
            XPCExitCode.appRunningUnregistered,
            XPCExitCode.appBundleUnresolved,
            XPCExitCode.awaitingConfirmation,
            XPCExitCode.commandFailed,
            XPCExitCode.waitIncomplete,
            XPCExitCode.remoteLimitReached,
            XPCExitCode.awaitingUser,
            XPCExitCode.notStarted,
            XPCExitCode.partlyDone,
        ]
        #expect(codes.count == 13)
    }

    // MARK: - StatusPayload (#0271) round trips

    /// #0508: the app encodes and the CLI decodes, and they are not
    /// guaranteed to be the same build — a stale running app is the exact
    /// case `bundlePath` was added to diagnose, and the envelope carries no
    /// protocol version to negotiate with. A pre-#0361 app's five-field
    /// reply must degrade to an explicit unknown, not throw.
    @Test func statusPayloadDecodesAPreBundlePathReplyWithUnknownFallbacks() throws {
        let legacy = Data(#"{"pid":4242,"uptimeSeconds":12.5,"windowCount":1,"sessionCount":3,"tabCount":5}"#.utf8)
        let decoded = try JSONDecoder().decode(StatusPayload.self, from: legacy)
        #expect(decoded.pid == 4242)
        #expect(decoded.uptimeSeconds == 12.5)
        #expect(decoded.windowCount == 1)
        #expect(decoded.sessionCount == 3)
        #expect(decoded.tabCount == 5)
        #expect(decoded.bundlePath == StatusPayload.unknownField)
        #expect(decoded.appVersion == StatusPayload.unknownField)
    }

    /// The five original fields stay mandatory — an app that cannot supply
    /// those is not a Batty this CLI can talk to, and silently defaulting
    /// them would report invented state.
    @Test func statusPayloadStillRejectsAReplyMissingAnOriginalField() {
        let truncated = Data(#"{"pid":1,"uptimeSeconds":0,"windowCount":0,"sessionCount":0}"#.utf8)
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(StatusPayload.self, from: truncated)
        }
    }


    @Test func statusPayloadRoundTrips() throws {
        let payload = StatusPayload(pid: 4242, uptimeSeconds: 12.5, windowCount: 1, sessionCount: 3, tabCount: 5, bundlePath: "/Applications/Batty.app", appVersion: "1.1.0")
        let data = try JSONEncoder().encode(payload)
        let decoded = try JSONDecoder().decode(StatusPayload.self, from: data)
        #expect(decoded == payload)
        #expect(decoded.pid == 4242)
        #expect(decoded.uptimeSeconds == 12.5)
        #expect(decoded.windowCount == 1)
        #expect(decoded.sessionCount == 3)
        #expect(decoded.tabCount == 5)
        #expect(decoded.bundlePath == "/Applications/Batty.app")
        #expect(decoded.appVersion == "1.1.0")
    }

    @Test func statusPayloadRoundTripsInsideXPCResponsePayload() throws {
        let payload = StatusPayload(pid: 1, uptimeSeconds: 0, windowCount: 0, sessionCount: 0, tabCount: 0, bundlePath: "/Applications/Batty.app", appVersion: "1.0.0")
        let payloadData = try JSONEncoder().encode(payload)
        let response = XPCResponse(ok: true, payload: payloadData)
        let responseData = try JSONEncoder().encode(response)
        let decodedResponse = try JSONDecoder().decode(XPCResponse.self, from: responseData)
        let decodedPayload = try JSONDecoder().decode(StatusPayload.self, from: decodedResponse.payload!)
        #expect(decodedPayload == payload)
    }

    @Test func statusPayloadRoundTripsOffActor() throws {
        let decoded = try roundTripOffActor(StatusPayload(pid: 7, uptimeSeconds: 1, windowCount: 1, sessionCount: 1, tabCount: 1, bundlePath: "/Applications/Batty.app", appVersion: "1.0.0"))
        #expect(decoded.pid == 7)
    }

    @Test func xpcVerbStatusMatchesLiteral() {
        // XPCVerb.status is the single source of truth AppXPCService's
        // dispatch and every CLI call site (AppServiceClient,
        // XPCContractTests's own fixtures) share instead of repeating the
        // string.
        #expect(XPCVerb.status == "status")
    }

    // MARK: - XPCTerminationSignal (#0272 item 4)

    @Test func terminationSentinelRoundTripsInsideXPCResponseError() throws {
        let response = XPCResponse(ok: false, error: XPCTerminationSignal.appTerminating)
        let data = try JSONEncoder().encode(response)
        let decoded = try JSONDecoder().decode(XPCResponse.self, from: data)
        #expect(!decoded.ok)
        #expect(decoded.error == XPCTerminationSignal.appTerminating)
    }

    @Test func terminationSentinelIsDistinctFromAnOrdinaryFailureMessage() {
        // The whole point of the sentinel is that a CLI can tell it apart
        // from any other `ok: false` reason string — this pins the literal
        // so a future edit can't accidentally make it collide with a
        // generic failure message like "app reported failure".
        #expect(XPCTerminationSignal.appTerminating != "app reported failure")
        #expect(XPCTerminationSignal.appTerminating != "")
    }
}
