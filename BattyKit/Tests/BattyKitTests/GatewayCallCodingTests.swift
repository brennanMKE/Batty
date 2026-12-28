// GatewayCallCodingTests.swift

@testable import BattyGatewayCore
@testable import BattyKit
import BelfryClient
import BelfryIdentity
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

nonisolated struct GatewayCallCodingTests {
    static let target = GatewayServerTarget(pin: "aa11", address: GatewayServerAddress(kind: .bonjour, host: "mini.local", port: 7443, serviceName: "mini"))
    static let date = Date(timeIntervalSince1970: 1_800_000_000)
    static let terminal = TerminalInfo(
        id: "t1", title: "zsh", workingDirectory: "/tmp", createdAt: date, columns: 80, rows: 24, state: .exited(code: 1),
        creator: .device(name: "Batty", keyHash: "cc33"), labels: ["batty.project": "p1"], controllerPolicy: .creatorOnly,
        attention: TerminalAttention(level: .question, reason: "waiting"), status: TerminalStatus(schema: "test/1", body: "{}")
    )

    static var agentTerminal: TerminalInfo {
        var info = terminal
        info.purpose = .agent
        return info
    }

    private func roundTrip<T: Codable>(_ value: T) throws -> T {
        try BelfryJSON.decoder().decode(T.self, from: BelfryJSON.encoder().encode(value))
    }

    @Test func everyCallAndReplyRoundTrips() throws {
        let calls: [GatewayCall] = [
            .servers, .info(Self.target), .device(GatewayServerTarget(pin: "aa11")),
            .terminals(Self.target, labels: ["batty.project": "p1"]),
            .create(Self.target, CreateTerminalRequest(workingDirectory: "/tmp", labels: ["k": "v"], kind: .pipe, controllerPolicy: .creatorOnly)),
            .create(Self.target, CreateTerminalRequest(purpose: .agent)),
            .terminate(Self.target, id: "t1"), .forget(Self.target, id: "t1"),
            .terminalStatuses(Self.target, ids: ["t1", "t2"]),
            .updateDescription(Self.target, id: "t1", description: "build"),
            .updateDescription(Self.target, id: "t1", description: nil),
            .updateTags(Self.target, id: "t1", add: ["deploy"], remove: ["old"]),
            .updateTags(Self.target, id: "t1", add: [], remove: []),
            .create(Self.target, CreateTerminalRequest(description: "deploy")),
            .rename(pin: "aa11", shortName: "joe"), .remove(pin: "aa11"),
            .pairStart(GatewayPairStart(address: Self.target.address!, deviceName: "Cameron")),
            .pairSubmitPIN(handle: "h1", pin: "0420", shortName: "mini"), .pairCancel(handle: "h1"),
        ]
        for call in calls { #expect(try roundTrip(call) == call) }
        let replies: [GatewayReply] = [
            .servers([GatewayPairedServer(pin: "aa11", name: "mini", pairedAt: Self.date, lastConnectedAt: Self.date, addresses: [Self.target.address!], lastWorkingAddress: Self.target.address)]),
            .servers([GatewayPairedServer(pin: "aa11", name: "mini", pairedAt: Self.date, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil, shortName: "joe")]),
            .info(ServerInfo(name: "mini", serverVersion: "1", keyHash: "aa11")),
            .device(DeviceInfo(deviceName: "Batty", keyHash: "cc33", permissions: ["controlOwn"])),
            .device(DeviceInfo(deviceName: "Batty", keyHash: "cc33", permissions: ["controlOwn"], usage: GatewayRelayTests.usage)),
            .terminals([Self.terminal]),
            .terminalDescription("build"),
            .terminalDescription(nil),
            .terminalTags(["agent", "deploy"]),
            .terminalStatuses([TerminalRecordStatus(id: "t1", state: .lost, record: TerminalRecord(id: "t1", title: "zsh", createdAt: Self.date, state: .lost, endedAt: Self.date)),
                               .unknown("t2")]),
            .created(Self.agentTerminal, usage: GatewayRelayTests.usage), .created(Self.agentTerminal, usage: nil), .done,
            .pairing(GatewayPairingOffer(handle: "h1", serverName: "mini", serverPin: "aa11", expiresAt: Self.date, alreadyPaired: true, triesLeft: 3)),
            .paired(GatewayPairedServer(pin: "aa11", name: "mini", pairedAt: Self.date, lastConnectedAt: nil, addresses: [Self.target.address!], lastWorkingAddress: nil, shortName: "mini")),
        ]
        for reply in replies { #expect(try roundTrip(reply) == reply) }
    }

    /// The helper decodes the list and writes it again for the app.
    @Test func aListKeepsEndedAt() throws {
        var ended = Self.terminal
        ended.endedAt = Self.date.addingTimeInterval(60)
        guard case .terminals(let list) = try roundTrip(GatewayReply.terminals([ended, Self.terminal])) else {
            Issue.record("not a list")
            return
        }
        #expect(list.map(\.endedAt) == [Self.date.addingTimeInterval(60), nil])
    }

    @Test func terminalStatusesNamesItsKindAndTarget() {
        let call = GatewayCall.terminalStatuses(Self.target, ids: ["t1"])
        #expect(call.kind == "terminalStatuses")
        #expect(call.target == Self.target)
    }

    @Test func rawOutputRoundTrips() throws {
        let call = GatewayCall.rawOutput(Self.target, id: "t1", bytes: 4096)
        #expect(try roundTrip(call) == call)
        #expect(call.kind == "rawOutput")
        #expect(call.target == Self.target)
        // Any byte, also what isn't UTF-8.
        let reply = GatewayReply.rawOutput(GatewayRawOutput(bytes: Data(0 ... 255), truncated: true))
        #expect(try roundTrip(reply) == reply)
    }

    @Test func helloAckWithoutRawOutputDecodes() throws {
        let json = #"{"protocolVersion":12,"gatewayVersion":"1114.1","pid":7,"key":{"failed":{"reason":"locked"}}}"#
        let older = try BelfryJSON.decoder().decode(GatewayHelloAck.self, from: Data(json.utf8))
        #expect(!older.readsRawOutput)
        #expect(!older.passesCreateIDs)
        #expect(!older.takesRunCalls)
        let newer = GatewayHelloAck(protocolVersion: 12, gatewayVersion: "t", pid: 7, key: .failed(reason: "locked"), readsRawOutput: true, passesCreateIDs: true, takesRunCalls: true)
        #expect(try roundTrip(newer) == newer)
    }

    @Test func anAckWithoutTheFlagDropsWhatWasNotTyped() throws {
        let json = #"{"protocolVersion":12,"gatewayVersion":"1306.2","pid":7,"key":{"failed":{"reason":"locked"}},"passesStartIDs":true}"#
        #expect(try !BelfryJSON.decoder().decode(GatewayHelloAck.self, from: Data(json.utf8)).passesInputNotTyped)
        let newer = GatewayHelloAck(protocolVersion: 12, gatewayVersion: "t", pid: 7, key: .failed(reason: "locked"), passesInputNotTyped: true)
        #expect(try roundTrip(newer) == newer)
    }

    @Test func anAckWithoutTheFlagPassesNoStartIDs() throws {
        let json = #"{"protocolVersion":12,"gatewayVersion":"1306.1","pid":7,"key":{"failed":{"reason":"locked"}},"passesCreateIDs":true,"takesRunCalls":true}"#
        #expect(try !BelfryJSON.decoder().decode(GatewayHelloAck.self, from: Data(json.utf8)).passesStartIDs)
        let newer = GatewayHelloAck(protocolVersion: 12, gatewayVersion: "t", pid: 7, key: .failed(reason: "locked"), passesStartIDs: true)
        #expect(try roundTrip(newer) == newer)
    }

    @Test func anAckWithoutTheFlagPassesNoRestartGuards() throws {
        let json = #"{"protocolVersion":12,"gatewayVersion":"1310.1","pid":7,"key":{"failed":{"reason":"locked"}},"passesStartIDs":true,"passesInputNotTyped":true}"#
        #expect(try !BelfryJSON.decoder().decode(GatewayHelloAck.self, from: Data(json.utf8)).passesRestartGuards)
        let newer = GatewayHelloAck(protocolVersion: 12, gatewayVersion: "t", pid: 7, key: .failed(reason: "locked"), passesRestartGuards: true)
        #expect(try roundTrip(newer) == newer)
    }

    @Test func anAckWithoutTheFlagConfirmsNoSends() throws {
        let json = #"{"protocolVersion":12,"gatewayVersion":"1339.1","pid":7,"key":{"failed":{"reason":"locked"}},"passesRestartGuards":true}"#
        #expect(try !BelfryJSON.decoder().decode(GatewayHelloAck.self, from: Data(json.utf8)).confirmsSends)
        let newer = GatewayHelloAck(protocolVersion: 12, gatewayVersion: "t", pid: 7, key: .failed(reason: "locked"), confirmsSends: true)
        #expect(try roundTrip(newer) == newer)
        let call = GatewayCall.streamFlush(streamID: 7)
        #expect(try roundTrip(call) == call)
    }

    @Test func aRestartKeepsItsGuards() throws {
        let call = GatewayCall.runRestartSlot(Self.target, projectID: "p", slot: "a", RunRestartRequest(commandsHash: "h", requestID: "r1", replaces: "t1", client: "batty", columns: 132, rows: 43))
        #expect(try roundTrip(call) == call)
    }

    @Test func aStartKeepsItsID() throws {
        let call = GatewayCall.runStart(Self.target, projectID: "p", RunStartRequest(requestID: "r1"))
        #expect(try roundTrip(call) == call)
    }

    @Test func aCreateKeepsItsID() throws {
        let call = GatewayCall.create(Self.target, CreateTerminalRequest(requestID: "r1"))
        #expect(try roundTrip(call) == call)
    }

    @Test func updateDescriptionNamesItsKindAndTarget() {
        let call = GatewayCall.updateDescription(Self.target, id: "t1", description: "secret plan")
        #expect(call.kind == "updateDescription")
        #expect(call.target == Self.target)
        #expect(!call.kind.contains("secret"))
    }

    @Test func updateTagsNamesItsKindAndTarget() {
        let call = GatewayCall.updateTags(Self.target, id: "t1", add: ["deploy"], remove: [])
        #expect(call.kind == "updateTags")
        #expect(call.target == Self.target)
    }

    @Test func pairSubmitPINRoundTrips() throws {
        for call in [GatewayCall.pairSubmitPIN(handle: "h1", pin: "0420", shortName: "mini"), .pairSubmitPIN(handle: "h1", pin: "0420", shortName: nil)] {
            #expect(try roundTrip(call) == call)
            #expect(call.target == nil)
            #expect(call.kind == "pairSubmitPIN")
        }
    }

    @Test func networkChangedRoundTrips() throws {
        for online in [true, false] {
            let call = GatewayCall.networkChanged(online: online)
            #expect(try roundTrip(call) == call)
            #expect(call.target == nil)
            #expect(call.kind == "networkChanged")
        }
    }

    @Test func discoveryCallsAndRepliesRoundTrip() throws {
        let calls: [GatewayCall] = [.discoveryStart, .discoveryStop, .tailnetCandidates(statusJSON: Data(#"{"a":1}"#.utf8), port: 7632)]
        for call in calls {
            #expect(try roundTrip(call) == call)
            #expect(call.target == nil)
        }
        #expect(calls.map(\.kind) == ["discoveryStart", "discoveryStop", "tailnetCandidates"])
        let server = GatewayDiscoveredServer(id: "tailnet:gordon.ts.net", name: "gordon", host: "gordon.ts.net", port: 7632,
                                             source: .tailnet(login: "me@example.com"), txt: nil, matchedPins: ["aa11"])
        let replies: [GatewayReply] = [.tailnet(.candidates([server])), .tailnet(.candidates([])), .tailnet(.notRunning(state: "Stopped")), .tailnet(.unreadable)]
        for reply in replies { #expect(try roundTrip(reply) == reply) }
    }

    @Test func infoFromAnOlderServerDecodesWithoutPlatformOrCapabilities() throws {
        let json = #"{"name":"mini","serverVersion":"1","protocolMin":1,"protocolMax":1,"keyHash":"aa11"}"#
        let decoded = try BelfryJSON.decoder().decode(ServerInfo.self, from: Data(json.utf8))
        #expect(decoded.platform == nil)
        #expect(decoded.capabilities == nil)
        #expect(decoded.dataCapabilities.isEmpty)
        #expect(try roundTrip(GatewayReply.info(decoded)) == .info(decoded))
    }

    @Test func infoCarriesPlatformAndCapabilitiesThroughTheGateway() throws {
        let info = ServerInfo(
            name: "mini", serverVersion: "1", keyHash: "aa11",
            platform: ServerPlatform(os: .macOS, osVersion: "26.0", architecture: "arm64", hostName: "cameron"),
            capabilities: ["host/1", "logs/1+macos"]
        )
        let decoded = try roundTrip(GatewayReply.info(info))
        #expect(decoded == .info(info))
        guard case .info(let relayed) = decoded else { Issue.record("expected .info"); return }
        #expect(relayed.capabilities == ["host/1", "logs/1+macos"])
    }

    @Test func createCarriesClientAndTagsThroughTheGateway() throws {
        let call = GatewayCall.create(Self.target, CreateTerminalRequest(purpose: .agent, client: "batty", tags: ["agent", "agent.claude"]))
        let decoded = try roundTrip(call)
        #expect(decoded == call)
        guard case .create(_, let body) = decoded else { Issue.record("expected .create"); return }
        #expect(body.client == "batty")
        #expect(body.tags == ["agent", "agent.claude"])
    }

    @Test func createFromAnOlderAppDecodesWithoutClientOrTags() throws {
        let json = #"{"workingDirectory":"/tmp","columns":80,"rows":24}"#
        let body = try BelfryJSON.decoder().decode(CreateTerminalRequest.self, from: Data(json.utf8))
        #expect(body.client == nil)
        #expect(body.tags.isEmpty)
        #expect(try roundTrip(GatewayCall.create(Self.target, body)) == .create(Self.target, body))
    }

    @Test func terminalFromAnOlderServerDecodesWithoutForegroundPid() throws {
        let info = TerminalInfo(id: "t1", title: "zsh", createdAt: Date(timeIntervalSince1970: 1_700_000_000), columns: 80, rows: 24)
        var object = try #require(JSONSerialization.jsonObject(with: BelfryJSON.encoder().encode(info)) as? [String: Any])
        object.removeValue(forKey: "foregroundPid")
        let decoded = try BelfryJSON.decoder().decode(TerminalInfo.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(decoded.foregroundPid == nil)
        #expect(try roundTrip(GatewayReply.terminals([decoded])) == .terminals([decoded]))
    }

    @Test func terminalsCarryForegroundPidThroughTheGateway() throws {
        let info = TerminalInfo(id: "t1", title: "zsh", createdAt: Date(timeIntervalSince1970: 1_700_000_000), columns: 80, rows: 24, foregroundPid: 4242)
        let decoded = try roundTrip(GatewayReply.terminals([info]))
        #expect(decoded == .terminals([info]))
        guard case .terminals(let relayed) = decoded else { Issue.record("expected .terminals"); return }
        #expect(relayed.first?.foregroundPid == 4242)
    }

    @Test func everyBelfryClientErrorCaseSurvivesEncoding() throws {
        for error in GatewayRelayTests.belfryErrors {
            let decoded = try roundTrip(GatewayBelfryError(error))
            #expect(decoded.belfryClientError == error)
            #expect(try roundTrip(GatewayCallError.belfry(decoded)) == GatewayCallError(error))
        }
    }

    @Test func pairingErrorsSurviveEncoding() throws {
        for error in [GatewayPairingError.serverKeyMismatch, .boundToAccount, .wrongPIN(triesLeft: 2), .serverConfirmationFailed] {
            let response = GatewayResponse(id: 4, result: .failure(.pairing(error)))
            #expect(try roundTrip(response) == response)
        }
    }

    @Test func storeErrorsSurviveEncoding() throws {
        for error in [
            GatewayCallError.storeUnreadable(reason: "can't read x"), .storeUnwritable(reason: "can't write x"),
            .nameTaken(name: "gordon"), .invalidName(name: "Gor don"),
        ] {
            let response = GatewayResponse(id: 3, result: .failure(error))
            #expect(try roundTrip(response) == response)
        }
    }

    @Test func setDefaultRoundTrips() throws {
        for call in [GatewayCall.setDefault(pin: "aa11"), .setDefault(pin: nil)] {
            #expect(try roundTrip(call) == call)
            #expect(call.kind == "setDefault")
            #expect(call.target == nil)
        }
        let server = GatewayPairedServer(pin: "aa11", name: "mini", pairedAt: Self.date, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil, shortName: "mini", isDefault: true)
        #expect(try roundTrip(server) == server)
    }

    @Test func pairedServerWithoutIsDefaultDecodes() throws {
        let json = #"{"pin":"aa11","name":"mini","pairedAt":"2027-01-15T08:00:00Z","addresses":[],"shortName":"mini"}"#
        let server = try BelfryJSON.decoder().decode(GatewayPairedServer.self, from: Data(json.utf8))
        #expect(server.isDefault == nil)
    }

    @Test func pairedServerWithoutShortNameDecodes() throws {
        let json = #"{"pin":"aa11","name":"mini","pairedAt":"2027-01-15T08:00:00Z","addresses":[]}"#
        let server = try BelfryJSON.decoder().decode(GatewayPairedServer.self, from: Data(json.utf8))
        #expect(server.shortName == nil)
        #expect(server.name == "mini")
    }

    static let account = AccountRequirements(issuer: "https://id.example.test/tenant", audience: "belfry-test", recentSignInSeconds: 600)

    @Test func tokenRequestRoundTrips() throws {
        for need in [GatewayTokenNeed.signedIn, .recentSignIn(maxAge: nil), .recentSignIn(maxAge: 120)] {
            let request = GatewayTokenRequest(id: 9, account: Self.account, serverName: "mini", need: need)
            #expect(try roundTrip(request) == request)
            guard case .tokenRequest(let decoded) = try GatewayMessage(frame: GatewayMessage.tokenRequest(request).frame()) else {
                Issue.record("not a token request")
                return
            }
            #expect(decoded == request)
        }
    }

    @Test func tokenResponseRoundTrips() throws {
        let token = GatewayBearerToken(value: "abc.def.ghi", expiresAt: Self.date, authTime: Self.date.addingTimeInterval(-60))
        for result in [GatewayTokenResponse.Result.token(token), .signInRequired(recent: false), .signInRequired(recent: true)] {
            let response = GatewayTokenResponse(id: 4, result: result)
            #expect(try roundTrip(response) == response)
            #expect(try GatewayMessage(frame: GatewayMessage.tokenResponse(response).frame()) == .tokenResponse(response))
        }
        let noAuthTime = GatewayTokenResponse(id: 5, result: .token(GatewayBearerToken(value: "x", expiresAt: Self.date, authTime: nil)))
        #expect(try roundTrip(noAuthTime) == noAuthTime)
    }

    /// A helper and an app of different versions understand each other.
    @Test func anUnreachableAccountIsOptionalOnTheWire() throws {
        let temporary = GatewayTokenResponse.Result.signInRequired(recent: true, accountUnreachable: true)
        #expect(try JSONDecoder().decode(GatewayTokenResponse.Result.self, from: JSONEncoder().encode(temporary)) == temporary)
        let old = Data(#"{"signInRequired":{"recent":true}}"#.utf8)
        #expect(try JSONDecoder().decode(GatewayTokenResponse.Result.self, from: old) == .signInRequired(recent: true))
        let needed = GatewaySignInNeeded(account: Self.account, serverName: nil, recent: false, appUnavailable: false)
        let encoded = try JSONEncoder().encode(needed)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("accountUnreachable"))
        #expect(try JSONDecoder().decode(GatewaySignInNeeded.self, from: encoded) == needed)
        #expect(!needed.isTemporary)
    }

    @Test func signInRequiredErrorRoundTrips() throws {
        let error = GatewayCallError.signInRequired(GatewaySignInNeeded(account: Self.account, serverName: nil, recent: true, appUnavailable: false))
        #expect(try roundTrip(GatewayResult.failure(error)) == .failure(error))
        let ended = GatewayDataEnded(subscriptionID: 3, reason: .disconnected(.signInRequired(
            GatewaySignInNeeded(account: Self.account, serverName: "mini", recent: false, appUnavailable: true))))
        #expect(try roundTrip(ended) == ended)
    }

    @Test func serverDetailsWithoutAccountStillDecode() throws {
        let json = #"{"pin":"aa11","name":"mini","pairedAt":"2027-01-15T08:00:00Z","addresses":[],"details":{"serverVersion":"0.9","learnedAt":"2027-01-15T08:00:00Z"}}"#
        let server = try BelfryJSON.decoder().decode(GatewayPairedServer.self, from: Data(json.utf8))
        #expect(server.details?.serverVersion == "0.9")
        #expect(server.details?.account == nil)
    }

    @Test func serverDetailsCarryAccountFromInfo() throws {
        var info = ServerInfo(name: "mini", serverVersion: "1.0", keyHash: "aa11")
        #expect(GatewayServerDetails(info: info, at: Self.date).account == nil)
        info.account = Self.account
        let details = GatewayServerDetails(info: info, at: Self.date)
        #expect(details.account == Self.account)
        #expect(try roundTrip(details) == details)
    }

    @Test func helloWithoutProvidesTokensDecodesFalse() throws {
        let hello = try JSONDecoder().decode(GatewayHello.self, from: Data(#"{"protocolVersion":11,"clientKind":"app"}"#.utf8))
        #expect(hello.providesTokens == false)
        let providing = GatewayHello(protocolVersion: 11, clientKind: "app", providesTokens: true)
        #expect(try JSONDecoder().decode(GatewayHello.self, from: JSONEncoder().encode(providing)) == providing)
    }

    @Test func signOutCallKindHasNoArguments() throws {
        let call = GatewayCall.signOut(issuer: Self.account.issuer, audience: Self.account.audience)
        #expect(call.kind == "signOut")
        #expect(call.target == nil)
        #expect(!call.kind.contains("example"))
        #expect(try roundTrip(call) == call)
    }

    @Test func pairedServerWithoutDetailsDecodes() throws {
        let json = #"{"pin":"aa11","name":"mini","pairedAt":"2027-01-15T08:00:00Z","addresses":[]}"#
        let server = try BelfryJSON.decoder().decode(GatewayPairedServer.self, from: Data(json.utf8))
        #expect(server.details == nil)
    }

    @Test func pairedServerDetailsRoundTrip() throws {
        let details = GatewayServerDetails(
            serverVersion: "0.9.0",
            platform: ServerPlatform(os: .other("freebsd"), osVersion: "14.1", architecture: "amd64", hostName: "bsd"),
            capabilities: ["host/1", "weird"], learnedAt: Self.date
        )
        let server = GatewayPairedServer(pin: "aa11", name: "bsd", pairedAt: Self.date, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil, details: details)
        let decoded = try BelfryJSON.decoder().decode(GatewayPairedServer.self, from: BelfryJSON.encoder().encode(server))
        #expect(decoded == server)
        #expect(decoded.details?.platform?.os == .other("freebsd"))
    }

    @Test func belfryStoreErrorsMapToStoreErrors() {
        #expect(GatewayCallError(FilePairedDeviceStore.Error.unwritable("x")) == .storeUnwritable(reason: "x"))
        #expect(GatewayCallError(FilePairedDeviceStore.Error.unreadable("y")) == .storeUnreadable(reason: "y"))
        let wrapped = GatewayCallError.storeUnwritable(reason: "can't write /a: Permission denied")
        #expect(GatewayCallError(wrapped as any Error) == wrapped)
    }

    @Test func urlErrorsBecomeTransportErrors() {
        for code in [NSURLErrorClientCertificateRequired, NSURLErrorServerCertificateUntrusted, NSURLErrorCannotConnectToHost, NSURLErrorCancelled] {
            guard case .transport(let domain, let mapped, _) = GatewayCallError(URLError(URLError.Code(rawValue: code))) else {
                Issue.record("expected a transport error for \(code)")
                continue
            }
            #expect(domain == NSURLErrorDomain)
            #expect(mapped == code)
        }
    }

    /// A server that refused this Mac's certificate (#1290).
    static func deviceRefused(_ code: URLError.Code = .networkConnectionLost) -> GatewayCallError {
        .deviceRefused(BelfryDeviceRefused(code: code))
    }

    @Test func aRefusedDeviceIsATransportErrorOfItsOwn() {
        let error = Self.deviceRefused()
        guard case .transport(GatewayCallError.deviceRefusedDomain, NSURLErrorNetworkConnectionLost, _) = error else {
            Issue.record("expected a transport error of its own, got \(error)")
            return
        }
        #expect(error.isDeviceRefused)
        #expect(error.isIdentityFailure)
        #expect(!error.isUnpairedClose)
        #expect(!GatewayCallError(URLError(.networkConnectionLost)).isDeviceRefused)
        #expect(!GatewayCallError(URLError(.networkConnectionLost)).isIdentityFailure)
    }

    /// One alone may be a connection that dropped, so only the relay and the hub name it.
    @Test(arguments: [URLError.Code.networkConnectionLost, .secureConnectionFailed, .clientCertificateRejected])
    func aSingleRefusalIsMappedToItsURLError(_ code: URLError.Code) {
        #expect(GatewayCallError(BelfryDeviceRefused(code: code)) == GatewayCallError(URLError(code)))
    }

    /// The request may have gone out on that connection, and only the answer was lost.
    @Test func aRefusedDeviceWithALostConnectionDoesNotProveThatNothingWasSent() {
        #expect(!Self.deviceRefused().provesNothingWasSent)
        #expect(RemoteCreateFailure.of(Self.deviceRefused()) == .unanswered)
    }

    @Test(arguments: [URLError.Code.secureConnectionFailed, .clientCertificateRejected])
    func aRefusedCertificateProvesThatNothingWasSent(_ code: URLError.Code) {
        #expect(Self.deviceRefused(code).provesNothingWasSent)
    }

    @Test func createdTerminalIsRelayedWithoutSecrets() async throws {
        let folder = PairedServerFolder()
        let store = try folder.store()
        try store.save(PairedDevice(pin: RelayHarness.serverPin, name: "mini", pairedAt: Self.date), address: RelayHarness.address)
        let fake = FakeBelfryServer()
        let relay = GatewayRelay(identity: try DeviceIdentity.ephemeral(name: "gateway"), store: store, makeClient: { _, _, _, _ in fake }, reachability: GatewayReachability(clock: TestClock()))
        let result = await relay.perform(.create(RelayHarness.target, CreateTerminalRequest()))
        #expect(result == .success(.created(fake.created.terminal, usage: GatewayRelayTests.usage)))
        let encoded = String(decoding: GatewayMessage.response(GatewayResponse(id: 1, result: result)).encoded(), as: UTF8.self)
        #expect(!encoded.contains(fake.created.secrets.control.value))
        #expect(!encoded.contains(fake.created.secrets.status.value))
        #expect(!encoded.contains("secrets"))
    }

    @Test func requestAndResponseFramesRoundTrip() throws {
        let messages: [GatewayMessage] = [
            .request(GatewayRequest(id: 9, call: .create(Self.target, CreateTerminalRequest(labels: ["a": "b"])))),
            .response(GatewayResponse(id: 9, result: .success(.created(Self.terminal, usage: GatewayRelayTests.usage)))),
            .response(GatewayResponse(id: 10, result: .failure(.transport(domain: NSURLErrorDomain, code: -1206, message: "m")))),
            .response(GatewayResponse(id: 11, result: .failure(.belfry(.unauthorized(GatewayAuthChallenge(error: "invalid_token", description: nil, maxAge: nil)))))),
        ]
        var decoder = GatewayFrameDecoder()
        let frames = try decoder.append(messages.reduce(Data()) { $0 + $1.encoded() })
        #expect(try frames.map { try GatewayMessage(frame: $0) } == messages)
    }

    @Test func belfryStreamEndsBecomeTransportErrorsWithTheirCloseCode() {
        #expect(GatewayCallError(BelfryStreamEnd.permissionsChanged(reason: "p")) == .transport(domain: "BelfryStream", code: 4001, message: "p"))
        #expect(GatewayCallError(BelfryStreamEnd.policy(reason: "u")) == .transport(domain: "BelfryStream", code: 1008, message: "u"))
        #expect(GatewayCallError(BelfryStreamEnd.tryAgainLater(reason: "r")) == .transport(domain: "BelfryStream", code: 1013, message: "r"))
        #expect(GatewayCallError(BelfryStreamEnd.closed(code: 4999, reason: "x")) == .transport(domain: "BelfryStream", code: 4999, message: "x"))
        #expect(GatewayCallError(BelfryStreamEnd.controlled(reason: "c")) == .transport(domain: "BelfryStream", code: 4002, message: "c"))
        #expect(GatewayCallError(BelfryStreamEnd.closed(code: BelfryCloseCode.detached, reason: BelfryCloseReason.detached))
            == .transport(domain: "BelfryStream", code: 4003, message: "detached"))
    }

    @Test func isDisplacedMatchesOnly4004OnTheBelfryStreamDomain() {
        let domain = GatewayCallError.belfryStreamDomain
        #expect(GatewayCallError(BelfryStreamEnd.closed(code: BelfryCloseCode.displaced, reason: BelfryCloseReason.displaced))
            == .transport(domain: domain, code: 4004, message: BelfryCloseReason.displaced))
        #expect(GatewayCallError.transport(domain: domain, code: 4004, message: "x").isDisplaced)
        #expect(!GatewayCallError.transport(domain: "Other", code: 4004, message: "x").isDisplaced)
        #expect(!GatewayCallError.transport(domain: domain, code: 4003, message: "detached").isDisplaced)
        #expect(!GatewayCallError.transport(domain: domain, code: 4004, message: "x").isDetached)
    }

    @Test func isDetachedMatchesOnly4003OnTheBelfryStreamDomain() {
        let domain = GatewayCallError.belfryStreamDomain
        #expect(GatewayCallError.transport(domain: domain, code: 4003, message: "detached").isDetached)
        #expect(!GatewayCallError.transport(domain: "Other", code: 4003, message: "detached").isDetached)
        #expect(!GatewayCallError.transport(domain: domain, code: 1013, message: "r").isDetached)
        #expect(!GatewayCallError.transport(domain: domain, code: 4002, message: "c").isDetached)
    }
}
