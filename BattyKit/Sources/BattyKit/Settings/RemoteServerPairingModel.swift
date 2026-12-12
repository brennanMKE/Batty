// RemoteServerPairingModel.swift

import Foundation
import GatewayProtocol
import Observation

/// Pairing with a server from Add Server…: the gateway starts it, the sheet
/// asks for the PIN the server shows, and the user pairs or cancels.
/// `startPairing` returns once the pairing has ended, however it ended.
///
/// Every write comes from a user action (a button, a field, the sheet
/// closing) or from the completion of a call this model started.
@MainActor
@Observable
final class RemoteServerPairingModel: RemoteServerPairingStarting {
    enum Phase: Equatable {
        case idle
        case starting
        case enteringPIN(GatewayPairingOffer)
        case submittingPIN(GatewayPairingOffer)
        /// The pairing ended without pairing; the sheet offers Try Again.
        case pinEnded(GatewayPairingOffer, message: String)
    }

    private(set) var phase: Phase = .idle
    /// Editable while the PIN is asked for; saved when the server accepts it.
    var shortName = "" {
        didSet { message = nil }
    }
    /// The PIN as typed: digits only, at most 4. Edits count only while the
    /// sheet asks for the PIN.
    var pin: String {
        get { pinDigits }
        set {
            guard case .enteringPIN = phase else { return }
            pinDigits = String(newValue.filter { $0.isASCII && $0.isNumber }.prefix(4))
            message = nil
        }
    }
    private var pinDigits = ""
    /// Shown under the PIN: a wrong PIN, a name the gateway refused, or the like.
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
        case .enteringPIN(let offer), .submittingPIN(let offer), .pinEnded(let offer, _): offer
        case .idle, .starting: nil
        }
    }

    /// Nil when `shortName` can be saved.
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
        if let failure = await begin(request) { return failure }
        return await withCheckedContinuation { outcome = $0 }
    }

    /// Starts a pairing and asks for its PIN; the outcome when it ended before
    /// that. Call in `.starting`.
    private func begin(_ request: RemoteServerPairingRequest, keepingName kept: String? = nil) async -> RemoteServerPairingOutcome? {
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
        shortName = kept
            ?? request.shortName
            ?? request.knownNames[offer.serverPin]
            ?? ServerShortName.suggested(serverName: offer.serverName, taken: request.knownNames.filter { $0.key != offer.serverPin }.values)
        pinDigits = ""
        phase = .enteringPIN(offer)
        scheduleExpiry(offer)
        return nil
    }

    /// From the end of a pairing: starts a new one on the same sheet, keeping
    /// the name the user typed.
    func tryAgain() {
        guard case .pinEnded = phase, let request else { return }
        let name = shortName
        // `begin` resets the model when the start fails, so the waiting caller is held here.
        let waiting = outcome
        message = nil
        cancelledWhileStarting = false
        phase = .starting
        Task {
            if let failure = await begin(request, keepingName: name) {
                waiting?.resume(returning: failure)
            }
        }
    }

    /// The user typed the PIN the server shows and clicked Pair.
    func submitPIN() {
        guard case .enteringPIN(let offer) = phase, pinDigits.count == 4, shortNameProblem == nil else { return }
        let name = shortName.trimmingCharacters(in: .whitespaces)
        let pin = pinDigits
        message = nil
        // The server ends a submit that outlasts the window itself.
        expiry?.cancel()
        expiry = nil
        phase = .submittingPIN(offer)
        Task {
            let result: Result<GatewayReply, GatewayCallError>
            do throws(GatewayCallError) {
                result = .success(try await calls.call(.pairSubmitPIN(handle: offer.handle, pin: pin, shortName: name)))
            } catch {
                result = .failure(error)
            }
            submitted(offer, result)
        }
    }

    private func submitted(_ offer: GatewayPairingOffer, _ result: Result<GatewayReply, GatewayCallError>) {
        guard phase == .submittingPIN(offer) else { return }
        switch result {
        case .success(.paired):
            finish(.paired)
        case .success:
            phase = .pinEnded(offer, message: "The background helper sent an unexpected reply.")
        case .failure(let error):
            let text = Self.message(for: error, serverName: offer.serverName)
            switch error {
            case .pairing(.wrongPIN), .pairing(.newPIN):
                pinDigits = ""
                backToPIN(offer, message: text)
            case .nameTaken, .invalidName:
                // Refused before the server was told: the PIN is kept.
                backToPIN(offer, message: text)
            default:
                phase = .pinEnded(offer, message: text)
            }
        }
    }

    private func backToPIN(_ offer: GatewayPairingOffer, message text: String) {
        phase = .enteringPIN(offer)
        message = text
        scheduleExpiry(offer)
    }

    /// The user cancelled, or the sheet closed. A no-op when nothing is pairing.
    func cancel() {
        switch phase {
        case .idle:
            return
        case .starting:
            cancelledWhileStarting = true
        case .enteringPIN(let offer), .submittingPIN(let offer):
            send(.pairCancel(handle: offer.handle))
            finish(.cancelled)
        case .pinEnded:
            // The gateway already ended it.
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
        guard phase == .enteringPIN(offer) else { return }
        send(.pairCancel(handle: offer.handle))
        expiry = nil
        phase = .pinEnded(offer, message: Self.message(for: .pairing(.windowClosed), serverName: offer.serverName))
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
        pinDigits = ""
    }

    // MARK: - Messages

    static func message(for error: GatewayCallError, serverName: String) -> String {
        RemoteTerminalError(error, operation: .pair, serverName: serverName).message
    }

    /// One short line per failure class. Only a refusal after this Mac's
    /// certificate was sent arrives as `.pairing(.notOpen)`; a TLS failure
    /// before that is a `.transport` error, shown as a certificate or
    /// connection problem.
    static func startMessage(for error: GatewayCallError, address: GatewayServerAddress) -> String {
        let hostLine = RemoteServersModel.hostLine(address)
        let mapped = RemoteTerminalError(error, operation: .pair, serverName: hostLine)
        switch mapped.kind {
        case .unreachable:
            return String(localized: "Can't reach \(hostLine). Check the address, and that Belfry is running there.",
                          comment: "Pairing: the server's address couldn't be reached")
        case .pairingNotOpen where address.port == RemoteServerDefaults.betaAPIPort:
            return String(localized: "Pairing isn't open on \(hostLine). Run belfry pair --instance beta there, then try again.",
                          comment: "Pairing: a beta Belfry server refused this Mac's key because its pairing window is closed")
        default:
            return mapped.message
        }
    }
}
