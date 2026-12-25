// RemoteServersModelTests.swift

import BattyChannelCore
@testable import BattyKit
import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// Records calls and answers each kind from a script.
nonisolated final class FakeGatewayCalls: GatewayCalling, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [GatewayCall] = []
    private var replies: [String: Result<GatewayReply, GatewayCallError>] = [:]

    var calls: [GatewayCall] { lock.withLock { recorded } }

    func answer(_ kind: String, with result: Result<GatewayReply, GatewayCallError>) {
        lock.withLock { replies[kind] = result }
    }

    func call(_ call: GatewayCall) async throws(GatewayCallError) -> GatewayReply {
        let result = lock.withLock {
            recorded.append(call)
            return replies[call.kind] ?? .success(.done)
        }
        return try result.get()
    }
}

@MainActor
final class FakePairing: RemoteServerPairingStarting {
    var requests: [RemoteServerPairingRequest] = []
    var outcome: RemoteServerPairingOutcome = .paired

    func startPairing(_ request: RemoteServerPairingRequest) async -> RemoteServerPairingOutcome {
        requests.append(request)
        return outcome
    }
}

@MainActor
struct RemoteServersModelTests {
    static let date = Date(timeIntervalSince1970: 1_800_000_000)
    static let gordon = GatewayPairedServer(
        pin: "aa11", name: "Gordon's Mac mini", pairedAt: date, lastConnectedAt: date,
        addresses: [GatewayServerAddress(kind: .manual, host: "gordon.tail1234.ts.net", port: 7622)], lastWorkingAddress: nil, shortName: "gordon"
    )
    static let joe = GatewayPairedServer(
        pin: "bb22", name: "Joe", pairedAt: date.addingTimeInterval(60), lastConnectedAt: nil,
        addresses: [GatewayServerAddress(kind: .manual, host: "::1", port: 7632)], lastWorkingAddress: nil
    )

    static let cameronLocal = GatewayPairedServer(
        pin: "cc33", name: "Cameron's Mac mini", pairedAt: date, lastConnectedAt: date,
        addresses: [GatewayServerAddress(kind: .bonjour, host: "brennan-mac-mini-m4.local", port: 7622)], lastWorkingAddress: nil, shortName: "cameron"
    )

    let calls = FakeGatewayCalls()
    let pairing = FakePairing()
    private let testDefaults = TestDefaults()

    let directory: RemoteServerDirectory

    init() {
        directory = RemoteServerDirectory(calls: FakeGatewayCalls(), awaitConnected: { .disabled }, gateOn: { true }, localHostName: "Cameron",
                                          defaults: testDefaults.defaults)
    }

    private static func marked(_ server: GatewayPairedServer, isDefault: Bool) -> GatewayPairedServer {
        var server = server
        server.isDefault = isDefault
        return server
    }

    private func model(variant: ServiceNames.Variant = .beta) -> RemoteServersModel {
        calls.answer("servers", with: .success(.servers([Self.gordon, Self.joe])))
        return RemoteServersModel(calls: calls, pairing: pairing, variant: variant, localHostName: "Cameron", directory: directory, defaults: testDefaults.defaults)
    }

    private func model(servers: [GatewayPairedServer], tailscaleInstalled: Bool) -> RemoteServersModel {
        calls.answer("servers", with: .success(.servers(servers)))
        return RemoteServersModel(calls: calls, pairing: pairing, variant: .beta, localHostName: "Cameron", directory: directory,
                                  defaults: testDefaults.defaults, tailscaleInstalled: { tailscaleInstalled })
    }

    static let localReason = "Can't reach cameron. Its address, brennan-mac-mini-m4.local, works only on the same local network."
    static let refused = GatewayCallError.transport(domain: NSURLErrorDomain, code: -1004, message: "refused")

    @Test func checkExplainsAServerKnownOnlyByALocalName() async {
        let model = model(servers: [Self.cameronLocal], tailscaleInstalled: false)
        await model.reload()
        calls.answer("info", with: .failure(Self.refused))
        await model.check(pin: "cc33")
        #expect(model.checkResults["cc33"] == .failed(Self.localReason))
    }

    @Test func checkSuggestsTailscaleWhenItIsInstalled() async {
        let model = model(servers: [Self.cameronLocal], tailscaleInstalled: true)
        await model.reload()
        calls.answer("info", with: .failure(Self.refused))
        await model.check(pin: "cc33")
        #expect(model.checkResults["cc33"] == .failed(
            "\(Self.localReason) If both Macs use Tailscale, pair again using its Tailscale name in Settings \u{203A} Remote Terminals."))
    }

    @Test func checkOfAServerWithATailnetAddressKeepsCantReach() async {
        let model = model(servers: [Self.gordon], tailscaleInstalled: true)
        await model.reload()
        calls.answer("info", with: .failure(Self.refused))
        await model.check(pin: "aa11")
        #expect(model.checkResults["aa11"] == .failed("Can't reach gordon."))
    }

    @Test func loadAccessFailureExplainsALocalOnlyAddress() async {
        let model = model(servers: [Self.cameronLocal], tailscaleInstalled: false)
        await model.reload()
        calls.answer("device", with: .failure(Self.refused))
        await model.loadAccess()
        #expect(model.accessLine(pin: "cc33") == Self.localReason)
    }

    @Test func reloadListsServersWithShortNamesAndAddresses() async {
        let model = model()
        await model.reload()
        #expect(model.servers == [
            .init(pin: "aa11", shortName: "gordon", hostLine: "gordon.tail1234.ts.net:7622", lastConnectedAt: Self.date, advertisedName: "Gordon's Mac mini"),
            .init(pin: "bb22", shortName: "cameron-beta", hostLine: "[::1]:7632", lastConnectedAt: nil, advertisedName: "Joe"),
        ])
        #expect(model.loadError == nil)
    }

    @Test func theCaptionInvitesToPairOnlyAfterLoading() async {
        let model = model(servers: [], tailscaleInstalled: false)
        #expect(!model.hasLoaded)
        #expect(model.emptyCaption == "Paired servers appear here once the background helper is connected.")
        calls.answer("servers", with: .failure(.storeUnreadable(reason: "bad")))
        await model.reload()
        #expect(!model.hasLoaded)
        #expect(model.emptyCaption == nil)
        calls.answer("servers", with: .success(.servers([])))
        await model.reload()
        #expect(model.hasLoaded)
        #expect(model.emptyCaption == "No paired servers. Add one with its address; it must have pairing open.")
        calls.answer("servers", with: .success(.servers([Self.gordon])))
        await model.reload()
        #expect(model.emptyCaption == nil)
    }

    @Test func reloadErrorKeepsRowsAndShowsMessage() async {
        let model = model()
        await model.reload()
        calls.answer("servers", with: .failure(.gatewayUnavailable(reason: "closed")))
        await model.reload()
        #expect(model.servers.count == 2)
        #expect(model.loadError == "Batty's background helper isn't available: closed.")
    }

    @Test func renameSendsNormalizedName() async {
        let model = model()
        await model.reload()
        #expect(await model.rename(pin: "bb22", to: " Joe ") == nil)
        #expect(calls.calls.contains(.rename(pin: "bb22", shortName: "joe")))
        #expect(calls.calls.last == .servers)
    }

    @Test func renameRefusesDuplicateLocallyWithoutACall() async {
        let model = model()
        await model.reload()
        #expect(await model.rename(pin: "bb22", to: "Gordon") == "Another server is already called gordon.")
        #expect(calls.calls == [.servers])
    }

    @Test func renameGatewayNameTakenShowsSameWording() async {
        let model = model()
        await model.reload()
        calls.answer("rename", with: .failure(.nameTaken(name: "mini")))
        #expect(await model.rename(pin: "bb22", to: "mini") == "Another server is already called mini.")
    }

    @Test func removingAServerForgetsItsPolicy() async {
        let d = testDefaults.defaults
        RemoteHostRequestPolicyStore.setPolicy(.never, kind: .openLink, pin: "bb22", defaults: d)
        RemoteHostRequestPolicyStore.setPolicy(.ask, kind: .openLink, pin: "aa11", defaults: d)
        let model = model()
        await model.reload()
        model.setProgramPolicy(.never, pin: "bb22")
        model.setProgramPolicy(.never, pin: "aa11")
        await model.remove(pin: "bb22")
        #expect(RemoteHostRequestPolicyStore.policy(.openLink, pin: "bb22", defaults: d) == .default)
        #expect(RemoteHostRequestPolicyStore.policy(.openLink, pin: "aa11", defaults: d) == .ask)
        #expect(RemoteHostRequestPolicyStore.programPolicy(pin: "bb22", defaults: d) == .ask)
        #expect(model.programPolicy(pin: "bb22") == .ask)
        #expect(RemoteHostRequestPolicyStore.programPolicy(pin: "aa11", defaults: d) == .never)
        #expect(model.programPolicy(pin: "aa11") == .never)
    }

    private static func row(capabilities: [String]?) -> RemoteServersModel.Row {
        RemoteServersModel.Row(pin: "aa11", shortName: "gordon", advertisedName: "gordon",
                               details: capabilities.map { GatewayServerDetails(serverVersion: "0.3.0", platform: nil, capabilities: $0, learnedAt: date) })
    }

    @Test func programRequestsRowNeedsClientRequestsAndBatty1() {
        let both = ["open/1", ChannelLimits.token]
        let passesOn = ["open/1", ServerCapability.clientRequests]
        #expect(RemoteServersModel.offersProgramRequests(Self.row(capabilities: passesOn), accepted: both))
        #expect(!RemoteServersModel.offersProgramRequests(Self.row(capabilities: passesOn), accepted: ["open/1"]))
        #expect(!RemoteServersModel.offersProgramRequests(Self.row(capabilities: ["open/1"]), accepted: both))
        // Belfry never lists it, so a server that does proves nothing.
        #expect(!RemoteServersModel.offersProgramRequests(Self.row(capabilities: both), accepted: both))
        #expect(!RemoteServersModel.offersProgramRequests(Self.row(capabilities: nil), accepted: both))
    }

    /// This Batty takes no requests, so no server has the setting.
    @Test func programRequestsRowIsHiddenInThisBuild() {
        #expect(!RemoteServersModel.offersProgramRequests(Self.row(capabilities: ["open/1", ServerCapability.clientRequests])))
        #expect(!RemoteServersModel.offersProgramRequests(Self.row(capabilities: ["open/1"])))
    }

    @Test func setProgramPolicyStoresForThatPin() {
        let model = model()
        model.setProgramPolicy(.never, pin: "aa11")
        #expect(model.programPolicy(pin: "aa11") == .never)
        #expect(RemoteHostRequestPolicyStore.programPolicy(pin: "aa11", defaults: testDefaults.defaults) == .never)
        #expect(model.programPolicy(pin: "bb22") == .ask)
    }

    @Test func setProgramPolicyReportsTheChange() {
        var changes: [String] = []
        let model = RemoteServersModel(calls: calls, pairing: pairing, variant: .beta, localHostName: "Cameron", directory: directory,
                                       defaults: testDefaults.defaults, onProgramPolicyChange: { changes.append("\($0) \($1)") })
        model.setProgramPolicy(.never, pin: "aa11")
        model.setProgramPolicy(.ask, pin: "bb22")
        #expect(changes == ["aa11 never", "bb22 ask"])
        #expect(model.programPolicy(pin: "aa11") == .never)
    }

    @Test func linkPolicyPickerOnlyForAServerListingOpen1() {
        func row(_ capabilities: [String]?) -> RemoteServersModel.Row {
            RemoteServersModel.Row(pin: "aa11", shortName: "gordon", advertisedName: "gordon",
                                   details: capabilities.map { GatewayServerDetails(serverVersion: "0.3.0", platform: nil, capabilities: $0, learnedAt: Date()) })
        }
        #expect(RemoteServersModel.offersLinkRequests(row(["open/1"])))
        #expect(!RemoteServersModel.offersLinkRequests(row(["stream.ifUncontrolled"])))
        #expect(!RemoteServersModel.offersLinkRequests(row(nil)))
    }

    @Test func setLinkPolicyStoresForThatPin() {
        let model = model()
        model.setLinkPolicy(.never, pin: "aa11")
        model.setLinkPolicy(.ask, pin: "bb22")
        #expect(model.linkPolicy(pin: "aa11") == .never)
        #expect(model.linkPolicy(pin: "bb22") == .ask)
        #expect(RemoteHostRequestPolicyStore.policy(.openLink, pin: "aa11", defaults: testDefaults.defaults) == .never)
        #expect(model.linkPolicy(pin: "cc33") == .default)
    }

    @Test func removeSendsRemoveAndReloads() async {
        let model = model()
        await model.reload()
        calls.answer("servers", with: .success(.servers([Self.gordon])))
        await model.remove(pin: "bb22")
        #expect(calls.calls == [.servers, .remove(pin: "bb22"), .servers])
        #expect(model.servers.map(\.pin) == ["aa11"])
    }

    @Test func initReadsTheStoredDefault() {
        RemoteCreateMemory.setDefaultServerPin("aa11", defaults: testDefaults.defaults)
        #expect(model().defaultPin == "aa11")
    }

    @Test func makeDefaultCallsTheGatewayAndMirrorsTheReply() async {
        let model = model()
        await model.reload()
        calls.answer("servers", with: .success(.servers([Self.marked(Self.gordon, isDefault: false), Self.marked(Self.joe, isDefault: true)])))
        await model.setDefault(pin: "bb22")
        #expect(calls.calls == [.servers, .setDefault(pin: "bb22"), .servers])
        #expect(model.defaultPin == "bb22")
        #expect(RemoteCreateMemory.defaultServerPin(testDefaults.defaults) == "bb22")
        #expect(model.loadError == nil)
    }

    @Test func clearDefaultCallsTheGateway() async {
        RemoteCreateMemory.setDefaultServerPin("bb22", defaults: testDefaults.defaults)
        let model = model()
        await model.reload()
        calls.answer("servers", with: .success(.servers([Self.marked(Self.gordon, isDefault: false), Self.marked(Self.joe, isDefault: false)])))
        await model.setDefault(pin: nil)
        #expect(calls.calls == [.servers, .setDefault(pin: nil), .servers])
        #expect(model.defaultPin == nil)
        #expect(testDefaults.defaults.object(forKey: RemoteCreateMemory.defaultServerPinKey) == nil)
    }

    @Test func failedSetDefaultKeepsTheMirror() async {
        RemoteCreateMemory.setDefaultServerPin("aa11", defaults: testDefaults.defaults)
        let model = model()
        await model.reload()
        calls.answer("setDefault", with: .failure(.gatewayUnavailable(reason: "closed")))
        await model.setDefault(pin: "bb22")
        #expect(calls.calls == [.servers, .setDefault(pin: "bb22")])
        #expect(model.defaultPin == "aa11")
        #expect(RemoteCreateMemory.defaultServerPin(testDefaults.defaults) == "aa11")
        #expect(model.loadError != nil)
    }

    @Test func reloadFromAGatewayThatDoesNotSayLeavesTheMirror() async {
        RemoteCreateMemory.setDefaultServerPin("bb22", defaults: testDefaults.defaults)
        let model = model()
        await model.reload()
        #expect(model.defaultPin == "bb22")
        #expect(RemoteCreateMemory.defaultServerPin(testDefaults.defaults) == "bb22")
    }

    @Test func removingTheDefaultServerMirrorsTheStoresNewDefault() async {
        RemoteCreateMemory.setDefaultServerPin("bb22", defaults: testDefaults.defaults)
        let model = model()
        await model.reload()
        calls.answer("servers", with: .success(.servers([Self.marked(Self.gordon, isDefault: true)])))
        await model.remove(pin: "bb22")
        #expect(calls.calls == [.servers, .remove(pin: "bb22"), .servers])
        #expect(model.defaultPin == "aa11")
        #expect(RemoteCreateMemory.defaultServerPin(testDefaults.defaults) == "aa11")
    }

    @Test func removingAnotherServerKeepsTheDefault() async {
        RemoteCreateMemory.setDefaultServerPin("aa11", defaults: testDefaults.defaults)
        let model = model()
        await model.reload()
        calls.answer("servers", with: .success(.servers([Self.marked(Self.gordon, isDefault: true)])))
        await model.remove(pin: "bb22")
        #expect(model.defaultPin == "aa11")
        #expect(RemoteCreateMemory.defaultServerPin(testDefaults.defaults) == "aa11")
    }

    @Test func failedRemoveKeepsTheDefault() async {
        RemoteCreateMemory.setDefaultServerPin("bb22", defaults: testDefaults.defaults)
        let model = model()
        await model.reload()
        calls.answer("remove", with: .failure(.gatewayUnavailable(reason: "closed")))
        await model.remove(pin: "bb22")
        #expect(model.defaultPin == "bb22")
        #expect(RemoteCreateMemory.defaultServerPin(testDefaults.defaults) == "bb22")
    }

    @Test func noDefaultControlsWithOneServer() {
        #expect(RemoteServersModel.defaultControls(rowPin: "aa11", defaultPin: "aa11", serverCount: 1) == .none)
        #expect(RemoteServersModel.defaultControls(rowPin: "aa11", defaultPin: nil, serverCount: 1) == .none)
    }

    @Test func makeVersusClearDefault() {
        #expect(RemoteServersModel.defaultControls(rowPin: "aa11", defaultPin: "aa11", serverCount: 2) == .clearDefault)
        #expect(RemoteServersModel.defaultControls(rowPin: "bb22", defaultPin: "aa11", serverCount: 2) == .makeDefault)
        #expect(RemoteServersModel.defaultControls(rowPin: "bb22", defaultPin: nil, serverCount: 3) == .makeDefault)
    }

    @Test func checkShowsServerNameOrError() async {
        let model = model()
        calls.answer("info", with: .success(.info(ServerInfo(name: "gordon", serverVersion: "0.9", keyHash: "aa11"))))
        await model.check(pin: "aa11")
        #expect(model.checkResults["aa11"] == .ok("Reachable: gordon, Belfry 0.9"))
        #expect(calls.calls == [.info(GatewayServerTarget(pin: "aa11")), .servers])
        calls.answer("info", with: .failure(.transport(domain: NSURLErrorDomain, code: -1004, message: "refused")))
        await model.check(pin: "aa11")
        let expected = RemoteTerminalError(.transport(domain: NSURLErrorDomain, code: -1004, message: "refused"), operation: .info, serverName: "gordon").message
        #expect(expected.contains("gordon"))
        #expect(model.checkResults["aa11"] == .failed(expected))
        #expect(calls.calls == [.info(GatewayServerTarget(pin: "aa11")), .servers, .info(GatewayServerTarget(pin: "aa11"))])
    }

    @Test func loadAccessStoresPermissionsAndUsage() async {
        let model = model()
        await model.reload()
        calls.answer("device", with: .success(.device(DeviceInfo(deviceName: "Cameron", keyHash: "cc33", permissions: ["controlOwn"], usage: GatewayRelayTests.usage))))
        await model.loadAccess()
        #expect(model.access["aa11"]?.permissions == [.controlOwn])
        #expect(model.usage["aa11"] == GatewayRelayTests.usage)
        #expect(model.accessLine(pin: "aa11") == "Can create terminals")
        #expect(calls.calls.filter { $0.kind == "device" }.compactMap(\.target?.pin).sorted() == ["aa11", "bb22"])
    }

    @Test func loadAccessFailureShowsMappedMessage() async {
        let model = model()
        await model.reload()
        let error = GatewayCallError.notPaired(pin: "aa11")
        calls.answer("device", with: .failure(error))
        await model.loadAccess()
        #expect(model.access["aa11"] == nil)
        #expect(model.usage["aa11"] == nil)
        #expect(model.accessLine(pin: "aa11") == RemoteTerminalError(error, operation: .device, serverName: "gordon").message)
        #expect(model.accessLine(pin: "bb22") == RemoteTerminalError(error, operation: .device, serverName: "cameron-beta").message)
    }

    @Test func usageLineWording() {
        #expect(RemoteServersModel.usageLine(name: "gordon", usage: GatewayRelayTests.usage) == "gordon: 2 of 16 agent terminals, 3 of 32 total")
    }

    static let details = GatewayServerDetails(
        serverVersion: "0.9",
        platform: ServerPlatform(os: .macOS, osVersion: "26.1.0", architecture: "arm64", hostName: "gordon"),
        capabilities: ["host/1"], learnedAt: date
    )

    @Test func reloadCarriesDetailsIntoRows() async {
        let model = model()
        var gordon = Self.gordon
        gordon.details = Self.details
        calls.answer("servers", with: .success(.servers([gordon, Self.joe])))
        await model.reload()
        #expect(model.servers.map(\.details) == [Self.details, nil])
    }

    @Test func checkRefreshesTheRowFromTheGateway() async {
        let model = model()
        await model.reload()
        #expect(model.servers.first?.details == nil)
        var gordon = Self.gordon
        gordon.details = Self.details
        calls.answer("servers", with: .success(.servers([gordon, Self.joe])))
        calls.answer("info", with: .success(.info(ServerInfo(name: "gordon", serverVersion: "0.9", keyHash: "aa11"))))
        await model.check(pin: "aa11")
        #expect(model.servers.first?.details == Self.details)
    }

    @Test func addServerHandsOffToPairingWithAddressAndName() async {
        let model = model()
        var draft = RemoteServerDraft(host: "localhost", port: String(model.defaultPort))
        draft.refreshSuggestedName(localHostName: model.localHostName, betaPort: RemoteServerDefaults.betaAPIPort, taken: model.takenNames)
        #expect(await model.addServer(draft) == nil)
        #expect(pairing.requests == [RemoteServerPairingRequest(shortName: "cameron-beta", address: GatewayServerAddress(kind: .manual, host: "localhost", port: 7632), deviceName: "Cameron")])
        #expect(calls.calls == [.servers])
    }

    @Test func addServerSendsTheTypedDeviceNameAndKnownNames() async {
        let model = model()
        await model.reload()
        var draft = RemoteServerDraft(host: "10.0.0.5", port: "7622")
        draft.deviceName = "  Studio Mac "
        #expect(await model.addServer(draft) == nil)
        #expect(pairing.requests.first?.deviceName == "Studio Mac")
        #expect(pairing.requests.first?.shortName == nil)
        #expect(pairing.requests.first?.knownNames == ["aa11": "gordon", "bb22": "cameron-beta"])
    }

    @Test func overlongDeviceNameNeverStartsPairing() async {
        let model = model()
        var draft = RemoteServerDraft(host: "localhost", port: "7632")
        draft.deviceName = String(repeating: "m", count: 65)
        #expect(await model.addServer(draft) == "This Mac's name must be 1 to 64 characters.")
        #expect(pairing.requests.isEmpty)
    }

    @Test func addServerCleansTheDeviceNameBeforePairing() async {
        let model = model()
        var draft = RemoteServerDraft(host: "10.0.0.5", port: "7622")
        draft.deviceName = "Studio\u{202E}Mac"
        #expect(await model.addServer(draft) == nil)
        #expect(pairing.requests.first?.deviceName == "Studio Mac")
        calls.answer("servers", with: .success(.servers([Self.gordon, Self.joe])))
        let hosted = RemoteServersModel(calls: calls, pairing: pairing, variant: .beta, localHostName: "Cam\u{200B}eron", directory: directory, defaults: testDefaults.defaults)
        #expect(await hosted.addServer(RemoteServerDraft(host: "10.0.0.6", port: "7622")) == nil)
        #expect(pairing.requests.last?.deviceName == "Cam eron")
    }

    @Test func deviceNameWithNothingShowableFailsLocally() async {
        let model = model()
        var draft = RemoteServerDraft(host: "localhost", port: "7632")
        draft.deviceName = "\u{202E}\u{200B}"
        #expect(await model.addServer(draft) == RemoteServersModel.unshowableDeviceNameMessage)
        #expect(pairing.requests.isEmpty)
    }

    @Test func addServerWithInvalidAddressNeverStartsPairing() async {
        let model = model()
        #expect(await model.addServer(RemoteServerDraft(host: "my mac", port: "7632")) == "That address isn't valid.")
        #expect(await model.addServer(RemoteServerDraft(host: "localhost", port: "0")) == "Enter a port from 1 to 65535.")
        #expect(pairing.requests.isEmpty)
    }

    @Test func unavailablePairingShowsMessage() async {
        let model = RemoteServersModel(calls: calls, variant: .beta, localHostName: "Cameron")
        #expect(await model.addServer(RemoteServerDraft(host: "localhost", port: "7632")) == "Pairing with a server isn't available in this build yet.")
        #expect(calls.calls.isEmpty)
    }

    @Test func defaultPortFollowsVariant() {
        #expect(model(variant: .beta).defaultPort == 7632)
        #expect(model(variant: .prod).defaultPort == 7622)
    }

    @Test func reloadPushesServersToTheDirectory() async {
        await model().reload()
        #expect(directory.servers == [RemoteServerRef(pin: "bb22", name: "cameron-beta"), RemoteServerRef(pin: "aa11", name: "gordon")])
    }

    // MARK: - Bound servers (#0835)

    private func boundModel(_ kit: SignInKit) -> RemoteServersModel {
        var bound = Self.gordon
        bound.details = GatewayServerDetails(serverVersion: "1.0", platform: nil, capabilities: nil, learnedAt: Self.date, account: FakeOIDCServer.account)
        calls.answer("servers", with: .success(.servers([bound, Self.joe])))
        return RemoteServersModel(calls: calls, pairing: pairing, variant: .beta, localHostName: "Cameron", directory: directory,
                                  defaults: testDefaults.defaults, signIn: kit.store)
    }

    @Test func boundServerRowOffersSignIn() async {
        let kit = SignInKit()
        let model = boundModel(kit)
        await model.reload()
        #expect(model.signInControls(pin: "aa11") == .signIn)
        #expect(model.signInLine(pin: "aa11") == "Sign-in required")
        await model.signIn(pin: "aa11")
        #expect(kit.presenter.urls.count == 1)
        #expect(kit.presenter.query("client_id") == FakeOIDCServer.audience)
    }

    @Test func unboundServerRowHasNoSignInControls() async {
        let kit = SignInKit()
        let model = boundModel(kit)
        await model.reload()
        #expect(model.signInControls(pin: "bb22") == .none)
        #expect(model.signInLine(pin: "bb22") == nil)
        await model.signIn(pin: "bb22")
        await model.signOut(pin: "bb22")
        #expect(kit.presenter.urls.isEmpty)
        #expect(kit.gateway.calls.isEmpty)
    }

    @Test func signedInRowShowsAccountAndSignOut() async {
        let kit = SignInKit()
        let model = boundModel(kit)
        await model.reload()
        await model.signIn(pin: "aa11")
        #expect(model.signInControls(pin: "aa11") == .signedIn(displayName: "Owner Name"))
        #expect(model.signInLine(pin: "aa11") == "Signed in as Owner Name")
        await model.signOut(pin: "aa11")
        #expect(model.signInControls(pin: "aa11") == .signIn)
        #expect(kit.gateway.calls.last == .signOut(issuer: FakeOIDCServer.issuer, audience: FakeOIDCServer.audience))
    }

    @Test func signInRequiredLineHiddenWhileSignedIn() async {
        let kit = SignInKit()
        let model = boundModel(kit)
        await model.reload()
        await model.signIn(pin: "aa11")
        #expect(model.signInLine(pin: "aa11") != "Sign-in required")
        #expect(model.accessLine(pin: "aa11")?.contains("Sign-in required") != true)
    }
}
