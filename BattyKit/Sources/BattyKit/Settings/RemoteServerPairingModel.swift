// RemoteServerPairingModel.swift

import Foundation
import GatewayProtocol
import Observation

/// Pairing with a server from Add Server…: the gateway starts it, the sheet
/// shows the code, and the user confirms or cancels. `startPairing` returns
/// once the pairing has ended, however it ended.
///
/// Every write comes from a user action (a button, the sheet closing) or from
/// the completion of a call this model started.
@MainActor
@Observable
final class RemoteServerPairingModel: RemoteServerPairingStarting {
    enum Phase: Equatable {
        case idle
        case starting
        case showingCode(GatewayPairingOffer)
        case confirming(GatewayPairingOffer)
    }

    private(set) var phase: Phase = .idle
    /// Editable while the code shows; saved on confirm.
    var shortName = "" {
        didSet { message = nil }
    }
    /// Shown under the code: a name the gateway refused, or the like.
    private(set) var message: String?

    @ObservationIgnored private let calls: any GatewayCalling
    @ObservationIgnored private let clock: any SchedulingClock
    @ObservationIgnored private var request: RemoteServerPairingRequest?
    @ObservationIgnored private var outcome: CheckedContinuation<RemoteServerPairingOutcome, Never>?
    @ObservationIgnored private var expiry: Task<Void, Never>?
    @ObservationIgnored private var cancelledWhileStarting = false

    init(calls: any GatewayCalling = GatewayClient.shared, clock: any SchedulingClock = SystemClock()) {
        self.calls = calls
        self.clock = clock
    }

    var offer: GatewayPairingOffer? {
        switch phase {
        case .showingCode(let offer), .confirming(let offer): offer
        case .idle, .starting: nil
        }
    }

    /// Nil when `shortName` can be confirmed.
    var shortNameProblem: String? {
        guard let request, let offer else { return nil }
        let name = shortName.trimmingCharacters(in: .whitespaces)
        guard ServerShortName.isValid(name) else { return RemoteServersModel.invalidNameMessage }
        let taken = request.knownNames.contains { pin, other in pin != offer.serverPin && other.lowercased() == name }
        return taken ? RemoteServersModel.takenMessage(name) : nil
    }

    func startPairing(_ request: RemoteServerPairingRequest) async -> RemoteServerPairingOutcome {
        guard phase == .idle else { return .failed("Another pairing is in progress.") }
        self.request = request
        message = nil
        cancelledWhileStarting = false
        phase = .starting
        let reply: GatewayReply
        do {
            reply = try await calls.call(.pairStart(GatewayPairStart(address: request.address, deviceName: request.deviceName)))
        } catch {
            reset()
            return cancelledWhileStarting ? .cancelled : .failed(Self.startMessage(for: error, address: request.address))
        }
        guard case .pairing(let offer) = reply else {
            reset()
            return .failed("The background helper sent an unexpected reply.")
        }
        if cancelledWhileStarting {
            _ = try? await calls.call(.pairCancel(handle: offer.handle))
            reset()
            return .cancelled
        }
        shortName = request.shortName
            ?? request.knownNames[offer.serverPin]
            ?? ServerShortName.suggested(serverName: offer.serverName, taken: request.knownNames.filter { $0.key != offer.serverPin }.values)
        phase = .showingCode(offer)
        scheduleExpiry(offer)
        return await withCheckedContinuation { outcome = $0 }
    }

    /// The user checked that the server shows the same code.
    func codesMatch() {
        guard case .showingCode(let offer) = phase, shortNameProblem == nil else { return }
        let name = shortName.trimmingCharacters(in: .whitespaces)
        message = nil
        // The server ends a confirm that outlasts the window itself.
        expiry?.cancel()
        expiry = nil
        phase = .confirming(offer)
        Task {
            let result: Result<GatewayReply, GatewayCallError>
            do throws(GatewayCallError) {
                result = .success(try await calls.call(.pairConfirm(handle: offer.handle, shortName: name)))
            } catch {
                result = .failure(error)
            }
            confirmed(offer, result)
        }
    }

    private func confirmed(_ offer: GatewayPairingOffer, _ result: Result<GatewayReply, GatewayCallError>) {
        guard phase == .confirming(offer) else { return }
        switch result {
        case .success(.paired):
            finish(.paired)
        case .success:
            finish(.failed("The background helper sent an unexpected reply."))
        case .failure(let error):
            switch error {
            case .nameTaken, .invalidName:
                // Refused before the server was told: the pairing is still open.
                message = Self.message(for: error, serverName: offer.serverName)
                phase = .showingCode(offer)
                scheduleExpiry(offer)
            default:
                finish(.failed(Self.message(for: error, serverName: offer.serverName)))
            }
        }
    }

    /// The user cancelled, or the sheet closed. A no-op when nothing is pairing.
    func cancel() {
        switch phase {
        case .idle:
            return
        case .starting:
            cancelledWhileStarting = true
        case .showingCode(let offer), .confirming(let offer):
            send(.pairCancel(handle: offer.handle))
            finish(.cancelled)
        }
    }

    private func scheduleExpiry(_ offer: GatewayPairingOffer) {
        expiry?.cancel()
        let clock = clock
        let delay = max(offer.expiresAt.timeIntervalSince(clock.now), 0)
        expiry = Task { [weak self] in
            await clock.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.expired(offer)
        }
    }

    private func expired(_ offer: GatewayPairingOffer) {
        guard phase == .showingCode(offer) else { return }
        send(.pairCancel(handle: offer.handle))
        finish(.failed("The pairing window closed. Open pairing on the server again, then try again."))
    }

    private func send(_ call: GatewayCall) {
        let calls = calls
        Task { _ = try? await calls.call(call) }
    }

    private func finish(_ result: RemoteServerPairingOutcome) {
        let waiting = outcome
        reset()
        waiting?.resume(returning: result)
    }

    private func reset() {
        expiry?.cancel()
        expiry = nil
        outcome = nil
        request = nil
        phase = .idle
        message = nil
    }

    // MARK: - Messages

    static func message(for error: GatewayCallError, serverName: String) -> String {
        RemoteTerminalError(error, operation: .pair, serverName: serverName).message
    }

    /// Before the server answers, a failed TLS handshake usually means its
    /// pairing window is closed: it admits unpaired keys only while open.
    static func startMessage(for error: GatewayCallError, address: GatewayServerAddress) -> String {
        let hostLine = RemoteServersModel.hostLine(address)
        let mapped = RemoteTerminalError(error, operation: .pair, serverName: hostLine)
        switch mapped.kind {
        case .unreachable:
            return "\(mapped.message) Check the address, and that Belfry is running there."
        case .serverIdentity, .connectionFailed:
            let example = address.port == RemoteServerDefaults.betaAPIPort ? " (for example, run belfry-beta pair there)" : ""
            return "Couldn't start pairing with \(hostLine). Open pairing on the server first\(example), then try again."
        default:
            return mapped.message
        }
    }
}
