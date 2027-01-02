// LivePINPairingDiagnosticTests.swift

@testable import BattyGatewayTestSupport
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BattyGatewayCore
import BattyXPCCore
import BelfryIdentity
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// A manual diagnostic, skipped unless `BATTY_LIVE_PAIR_URL` is set: pairs
/// with a real Belfry server through Batty's real pairing path. The address
/// is parsed by `RemoteServerDraft` as Add Server… parses it, the calls go
/// through `GatewayClient` to a real `GatewayService` (with
/// `BelfryClients.livePINPairing`) over a socket pair, exactly the calls
/// `RemoteServerPairingModel` sends. Only the XPC lookup of BattyGateway and
/// the app UI are left out. The PIN the server shows is read from a FIFO the
/// test makes; the operator runs `echo 1234 > <path>`.
///
/// - `BATTY_LIVE_PAIR_URL`: what the user types into Address, for example
///   `yoyo.sawfish-byzantine.ts.net:7652`.
/// - `BATTY_LIVE_PAIR_PORT`: the Port field; the Beta default when unset.
/// - `BATTY_LIVE_PAIR_PIN_FILE`: the FIFO the operator writes the 4-digit PIN to.
/// - `BATTY_LIVE_PAIR_KEY`: `ephemeral` (default, a software key in memory),
///   `se-temp` (a new key in a temporary file, Secure Enclave when available,
///   as the gateway makes its own) or `gateway` (the running variant's Belfry
///   client key, read only, never created).
/// - `BATTY_LIVE_PAIR_DEVICE_NAME`: what the server shows; "Batty diag" by default.
/// - `BATTY_LIVE_PAIR_PIN_WAIT`: the hang guard on the PIN wait, in seconds; 150 by default.
nonisolated struct LivePINPairingDiagnosticTests {
    static let environment = ProcessInfo.processInfo.environment
    static var enabled: Bool { !(environment["BATTY_LIVE_PAIR_URL"] ?? "").isEmpty }

    private static func say(_ line: String) {
        let stamped = "[live-pair \(ISO8601DateFormatter().string(from: Date()))] \(line)"
        FileHandle.standardError.write(Data((stamped + "\n").utf8))
    }

    private static func key(_ mode: String) throws -> GatewayLoadedKey {
        switch mode {
        case "gateway":
            // Built by path rather than `standard(variant:)`, which may move the real store.
            let folder = GatewayPaths.standardApplicationSupport
                .appending(path: ServiceNames.current.belfryVariant.bundleIdentifier + ".client", directoryHint: .isDirectory)
            let url = BelfryClientStore(folder: folder).keyURL
            say("key: the running variant's Belfry client key at \(url.path), read only")
            let loader = GatewayKeyLoader(store: FileDeviceKeyStore(url: url, protection: .preferSecureEnclave), url: url)
            let (status, loaded) = loader.load(createIfMissing: false)
            let identity = loaded.flatMap { try? DeviceIdentity(privateKey: $0.privateKey, name: "Batty") }
            return GatewayLoadedKey(status: status, identity: identity)
        case "se-temp":
            let url = FileManager.default.temporaryDirectory.appending(path: "live-pair-\(UUID().uuidString)/device-key")
            say("key: a new key at \(url.path), Secure Enclave preferred")
            let loader = GatewayKeyLoader(store: FileDeviceKeyStore(url: url, protection: .preferSecureEnclave), url: url)
            let (status, loaded) = loader.load(createIfMissing: true)
            let identity = loaded.flatMap { try? DeviceIdentity(privateKey: $0.privateKey, name: "Batty") }
            return GatewayLoadedKey(status: status, identity: identity)
        default:
            say("key: ephemeral software key")
            let identity = try DeviceIdentity.ephemeral(name: "Batty")
            return GatewayLoadedKey(status: .ready(GatewayKeyInfo(protection: .software, fallbackReason: nil, pin: identity.pin.hex)), identity: identity)
        }
    }

    /// The 4 digits the operator writes into the FIFO at `url`, awaited as a
    /// readability event. `bound` is a hang guard only.
    private static func readPIN(at url: URL, bound: TimeInterval) async -> String? {
        guard let data = await ChildProcessReadiness.readFIFO(at: url.path, bound: bound) else { return nil }
        let digits = String(decoding: data, as: UTF8.self).filter { $0.isASCII && $0.isNumber }
        return digits.count == 4 ? digits : nil
    }

    private static func describe(_ result: Result<GatewayReply, GatewayCallError>) -> String {
        switch result {
        case .success(let reply): "success: \(reply)"
        case .failure(let error): "failure: \(error)"
        }
    }

    @Test(.enabled(if: LivePINPairingDiagnosticTests.enabled, "manual: set BATTY_LIVE_PAIR_URL"))
    func pairsWithALiveServer() async throws {
        let env = Self.environment
        let typedHost = env["BATTY_LIVE_PAIR_URL"] ?? ""
        let typedPort = env["BATTY_LIVE_PAIR_PORT"] ?? String(RemoteServerDefaults.apiPort(for: .beta))
        let deviceName = env["BATTY_LIVE_PAIR_DEVICE_NAME"] ?? "Batty diag"
        let pinWait = TimeInterval(env["BATTY_LIVE_PAIR_PIN_WAIT"] ?? "") ?? 150
        let pinFile = URL(filePath: env["BATTY_LIVE_PAIR_PIN_FILE"] ?? FileManager.default.temporaryDirectory.appending(path: "batty-live-pair-pin").path)

        // Step 1: the sheet's parse.
        let draft = RemoteServerDraft(host: typedHost, port: typedPort, deviceName: deviceName)
        Self.say("step 1 sheet: Address=\(typedHost.debugDescription) Port=\(typedPort.debugDescription)")
        let address: GatewayServerAddress
        switch draft.parsedAddress() {
        case .success(let parsed):
            address = parsed
            Self.say("step 1 sheet: parsed \(parsed); baseURL=\(parsed.baseURL?.absoluteString ?? "nil")")
        case .failure(let error):
            Self.say("step 1 sheet: refused \(error); the sheet's Pair button would be disabled")
            Issue.record("the sheet refuses \(typedHost.debugDescription): \(error)")
            return
        }

        // Step 2: the gateway, as BattyGateway builds it, on a socket pair.
        let loaded = try Self.key(env["BATTY_LIVE_PAIR_KEY"] ?? "ephemeral")
        Self.say("step 2 key: status=\(loaded.status) pin=\(loaded.identity?.pin.hex ?? "nil")")
        let folder = PairedServerFolder()
        let service = GatewayService(loadKey: { loaded }, openStore: { folder.open() }, onIdle: {})
        let opener = GatewaySocketPairOpener()
        service.addClient(fd: opener.peerFD)
        let client = GatewayClient(opener: opener)
        let status = await awaitBoundedValue(bound: 15) { await client.awaitConnected() }
        Self.say("step 2 gateway: \(status.map { "\($0)" } ?? "no status within 15 s")")
        guard case .connected? = status else {
            Issue.record("the gateway didn't connect")
            return
        }
        defer { client.stop() }

        // Step 3: pairStart, as RemoteServerPairingModel.begin sends it.
        Self.say("step 3 pairStart: \(address.baseURL?.absoluteString ?? "nil") deviceName=\(deviceName.debugDescription)")
        let started = Date()
        let startResult = await awaitBoundedValue(bound: 90) { () -> Result<GatewayReply, GatewayCallError> in
            do throws(GatewayCallError) { return .success(try await client.call(.pairStart(GatewayPairStart(address: address, deviceName: deviceName)))) }
            catch { return .failure(error) }
        } ?? .failure(.gatewayUnavailable(reason: "no answer within 90 s"))
        Self.say("step 3 pairStart (\(String(format: "%.1f", Date().timeIntervalSince(started))) s): \(Self.describe(startResult))")
        guard case .success(.pairing(let offer)) = startResult else {
            if case .failure(let error) = startResult {
                let shown = await MainActor.run { RemoteServerPairingModel.startMessage(for: error, address: address) }
                Self.say("step 3 the sheet would show: \(shown)")
            }
            Issue.record("pairStart didn't offer a pairing")
            return
        }
        Self.say("step 3 offer: server=\(offer.serverName) pin=\(offer.serverPin) expires=\(offer.expiresAt) triesLeft=\(offer.triesLeft) alreadyPaired=\(offer.alreadyPaired)")

        // Step 4: the PIN the server shows, from the file.
        try? FileManager.default.removeItem(at: pinFile)
        ChildProcessReadiness.makeFIFO(at: pinFile.path)
        defer { try? FileManager.default.removeItem(at: pinFile) }
        Self.say("step 4 run: echo <the 4-digit PIN the server shows> > \(pinFile.path) (hang guard \(Int(pinWait)) s)")
        guard let pin = await Self.readPIN(at: pinFile, bound: pinWait) else {
            Self.say("step 4 no PIN; cancelling")
            _ = try? await client.call(.pairCancel(handle: offer.handle))
            Issue.record("no PIN within \(Int(pinWait)) s")
            return
        }
        Self.say("step 4 PIN read (\(pin.count) digits)")

        // Step 5: pairSubmitPIN, as RemoteServerPairingModel.submitPIN sends it.
        let submitResult = await awaitBoundedValue(bound: 90) { () -> Result<GatewayReply, GatewayCallError> in
            do throws(GatewayCallError) { return .success(try await client.call(.pairSubmitPIN(handle: offer.handle, pin: pin, shortName: "diag"))) }
            catch { return .failure(error) }
        } ?? .failure(.gatewayUnavailable(reason: "no answer within 90 s"))
        Self.say("step 5 pairSubmitPIN: \(Self.describe(submitResult))")
        guard case .success(.paired(let server)) = submitResult else {
            if case .failure(let error) = submitResult {
                let shown = await MainActor.run { RemoteServerPairingModel.message(for: error, serverName: offer.serverName) }
                Self.say("step 5 the sheet would show: \(shown)")
            }
            _ = try? await client.call(.pairCancel(handle: offer.handle))
            Issue.record("the PIN didn't pair")
            return
        }
        Self.say("step 5 paired: \(server.name) \(server.pin) details=\(server.details.map { "\($0)" } ?? "nil")")

        // Step 6: one call over the paired, pinned connection.
        let info = await awaitBoundedValue(bound: 30) { () -> Result<GatewayReply, GatewayCallError> in
            do throws(GatewayCallError) { return .success(try await client.call(.info(GatewayServerTarget(pin: server.pin)))) }
            catch { return .failure(error) }
        } ?? .failure(.gatewayUnavailable(reason: "no answer within 30 s"))
        Self.say("step 6 info: \(Self.describe(info))")
    }
}
