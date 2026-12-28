// GatewayCalls.swift

import BelfryProtocol
import Foundation

/// Where a paired server was reached. Belfry's `PairedDevice` has no address,
/// so the gateway keeps these in its own file.
public nonisolated struct GatewayServerAddress: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable {
        case manual
        case bonjour
        case tailnet
    }

    public var kind: Kind
    public var host: String
    public var port: UInt16
    /// The Bonjour service name, for a `.bonjour` entry.
    public var serviceName: String?

    public init(kind: Kind, host: String, port: UInt16, serviceName: String? = nil) {
        self.kind = kind
        self.host = host
        self.port = port
        self.serviceName = serviceName
    }

    /// Parses `host:port` or `[v6]:port` as a manual address.
    public init?(hostPort text: String, kind: Kind = .manual) {
        let host: Substring
        let portText: Substring
        if text.hasPrefix("[") {
            guard let close = text.firstIndex(of: "]") else { return nil }
            host = text[text.index(after: text.startIndex)..<close]
            let rest = text[text.index(after: close)...]
            guard rest.hasPrefix(":") else { return nil }
            portText = rest.dropFirst()
        } else {
            guard let colon = text.lastIndex(of: ":") else { return nil }
            host = text[..<colon]
            guard !host.contains(":") else { return nil }
            portText = text[text.index(after: colon)...]
        }
        guard !host.isEmpty, let port = UInt16(portText), port > 0 else { return nil }
        self.init(kind: kind, host: String(host), port: port)
    }

    public var baseURL: URL? {
        let literal = host.contains(":") ? "[\(host)]" : host
        return URL(string: "https://\(literal):\(port)")
    }
}

public nonisolated struct GatewayServerTarget: Codable, Sendable, Equatable {
    /// Hex `KeyPin` of the server.
    public var pin: String
    /// Nil uses the address that worked last, else the first one recorded.
    public var address: GatewayServerAddress?

    public init(pin: String, address: GatewayServerAddress? = nil) {
        self.pin = pin
        self.address = address
    }
}

/// The app's view of a server this Mac paired with.
public nonisolated struct GatewayPairedServer: Codable, Sendable, Equatable {
    public var pin: String
    public var name: String
    public var pairedAt: Date
    public var lastConnectedAt: Date?
    public var addresses: [GatewayServerAddress]
    public var lastWorkingAddress: GatewayServerAddress?
    /// The user's name for the server, kept by the gateway and never sent to it.
    public var shortName: String?
    /// What the gateway last learned from the server's `ServerInfo`; nil when it never has.
    public var details: GatewayServerDetails?
    /// Whether it is this Mac's default server in the shared Belfry client store; nil from a
    /// gateway that doesn't say.
    public var isDefault: Bool?

    /// The app's `UserDefaults` key that mirrors the default server's pin. The gateway reads
    /// it, read only, for the one-time import of a variant's pairings.
    public static let defaultServerPinKey = "co.sstools.Batty.remoteTerminals.defaultServerPin"

    public init(pin: String, name: String, pairedAt: Date, lastConnectedAt: Date?, addresses: [GatewayServerAddress], lastWorkingAddress: GatewayServerAddress?, shortName: String? = nil, details: GatewayServerDetails? = nil, isDefault: Bool? = nil) {
        self.pin = pin
        self.name = name
        self.pairedAt = pairedAt
        self.lastConnectedAt = lastConnectedAt
        self.addresses = addresses
        self.lastWorkingAddress = lastWorkingAddress
        self.shortName = shortName
        self.details = details
        self.isDefault = isDefault
    }
}

/// A paired server's version, platform and capabilities from its `ServerInfo`, as last
/// learned. `capabilities` is kept as sent, including entries Batty can't parse.
public nonisolated struct GatewayServerDetails: Codable, Sendable, Equatable {
    public var serverVersion: String
    public var platform: ServerPlatform?
    public var capabilities: [String]?
    public var learnedAt: Date
    /// The account the server is bound to; nil for a server that isn't.
    public var account: AccountRequirements?

    public init(serverVersion: String, platform: ServerPlatform?, capabilities: [String]?, learnedAt: Date,
                account: AccountRequirements? = nil) {
        self.serverVersion = serverVersion
        self.platform = platform
        self.capabilities = capabilities
        self.learnedAt = learnedAt
        self.account = account
    }

    public init(info: ServerInfo, at date: Date) {
        self.init(serverVersion: info.serverVersion, platform: info.platform, capabilities: info.capabilities, learnedAt: date,
                  account: info.account)
    }
}

/// Starts pairing with the server at `address`; `deviceName` is what the
/// server's user sees.
public nonisolated struct GatewayPairStart: Codable, Sendable, Equatable {
    public var address: GatewayServerAddress
    public var deviceName: String

    public init(address: GatewayServerAddress, deviceName: String) {
        self.address = address
        self.deviceName = deviceName
    }

    public static let maxDeviceNameCharacters = DeviceName.maxCharacters

    /// Belfry refuses a device name with control, bidi or other format
    /// characters (`DeviceName.problem(with:)`), so each run of them becomes
    /// one space. ZWNJ and ZWJ are kept, so emoji sequences survive.
    public static func cleanedDeviceName(_ raw: String) -> String {
        DisplayText.oneLine(raw).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Cleans before cutting, so an unsafe character can't use up the limit.
    public static func defaultDeviceName(localHostName: String) -> String {
        String(cleanedDeviceName(localHostName).prefix(maxDeviceNameCharacters)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// A PIN pairing in progress, for the app to show. The user types the PIN the
/// server shows; it crosses only the local socket and is never logged.
public nonisolated struct GatewayPairingOffer: Codable, Sendable, Equatable {
    /// The gateway's handle for this pairing, not Belfry's pairing id.
    public var handle: String
    public var serverName: String
    public var serverPin: String
    public var expiresAt: Date
    /// This Mac already has the server in its store.
    public var alreadyPaired: Bool
    /// The tries left before the server shows a new PIN.
    public var triesLeft: Int

    public init(handle: String, serverName: String, serverPin: String, expiresAt: Date, alreadyPaired: Bool, triesLeft: Int) {
        self.handle = handle
        self.serverName = serverName
        self.serverPin = serverPin
        self.expiresAt = expiresAt
        self.alreadyPaired = alreadyPaired
        self.triesLeft = triesLeft
    }
}

public nonisolated enum GatewayCall: Codable, Sendable, Equatable {
    case servers
    case info(GatewayServerTarget)
    case device(GatewayServerTarget)
    case terminals(GatewayServerTarget, labels: [String: String])
    case create(GatewayServerTarget, CreateTerminalRequest)
    case terminate(GatewayServerTarget, id: String)
    case forget(GatewayServerTarget, id: String)
    /// Belfry's `POST /v1/terminals/status`: what the server knows of each id, in the order
    /// asked, even for terminals no longer in its list. Needs `terminals.status`; at most
    /// `TerminalStatusRequest.maxIDs` ids.
    case terminalStatuses(GatewayServerTarget, ids: [String])
    /// The last `lines` of a terminal's output as plain text (Belfry's
    /// default and cap when nil or larger). Never attaches.
    case output(GatewayServerTarget, id: String, lines: Int?)
    /// The last `bytes` of a terminal's output, unaltered (Belfry caps them
    /// at 256 KiB). Never attaches, and also answers for an ended terminal.
    /// Only for a gateway whose hello says `readsRawOutput`.
    case rawOutput(GatewayServerTarget, id: String, bytes: Int)
    /// Belfry's `PATCH /v1/terminals/{id}/description`: sets the terminal's
    /// description, or clears it when nil. Needs `terminals.description`;
    /// answered with `.terminalDescription`. The text is never logged.
    case updateDescription(GatewayServerTarget, id: String, description: String?)
    /// Belfry's `PATCH /v1/terminals/{id}/tags`: removes `remove`, then adds `add`.
    /// Needs `terminals.tags`; answered with `.terminalTags`.
    case updateTags(GatewayServerTarget, id: String, add: [String], remove: [String])
    /// The Projects whose terminals the server keeps together ("runs", Belfry 0186). This and the
    /// other run calls are only for a gateway whose hello says `takesRunCalls`; for another one
    /// `GatewayClient.call` fails with `.helperTooOld` and sends nothing. A server without
    /// runs fails each with an error that `meansNoRuns`; its other refusals are `.runRefused`.
    case runs(GatewayServerTarget)
    case run(GatewayServerTarget, projectID: String)
    /// Starts the Project's terminals and types their commands, or returns the live run with
    /// `started: false`. A lost answer fails with an error that `leavesOutcomeOpen`. The gateway
    /// doesn't repeat it then: the app may, by its `requestID`, on a server that knows starts by it.
    case runStart(GatewayServerTarget, projectID: String, RunStartRequest)
    /// Ends every terminal of the run that this Mac may end. `run` is the id of the run that is
    /// meant: when the Project's run is another one, the server ends nothing and refuses with
    /// `otherRun`. An older helper drops it, and an older server ignores it.
    case runEnd(GatewayServerTarget, projectID: String, membersRevision: UInt64, run: String? = nil)
    case runAddMembers(GatewayServerTarget, projectID: String, terminals: [String])
    case runPutArrangement(GatewayServerTarget, projectID: String, RunArrangementPut)
    /// Starts the terminal of a slot that isn't running, and types its command. As for `runStart`,
    /// the gateway never repeats it; the app may, by its `requestID`.
    case runRestartSlot(GatewayServerTarget, projectID: String, slot: String, RunRestartRequest)
    case runRemoveSlot(GatewayServerTarget, projectID: String, slot: String)
    /// Store-only: sets the server's short name. Never reaches the server.
    case rename(pin: String, shortName: String)
    /// Store-only: unpairs the server on this Mac. Never reaches the server.
    case remove(pin: String)
    /// Store-only: makes the server this Mac's default in the shared Belfry client store, or
    /// clears the default when nil. Never reaches the server.
    case setDefault(pin: String?)
    /// Starts pairing; answered with `.pairing(offer)`.
    case pairStart(GatewayPairStart)
    /// The user typed the PIN the server shows. The name is checked before
    /// the server is told; answered with `.paired`. The PIN is never logged.
    case pairSubmitPIN(handle: String, pin: String, shortName: String?)
    /// Ends the pairing on both sides; `.done` even for an unknown handle.
    case pairCancel(handle: String)
    /// A request on one of this channel's data subscriptions; answered with
    /// `.dataResponse`.
    case dataRequest(subscriptionID: UInt64, DataRequest)
    /// The Mac lost or regained the network (or slept or woke): data
    /// subscriptions stop retrying while offline and reconnect at once when
    /// it is back. Answered with `.done`.
    case networkChanged(online: Bool)
    /// Starts Bonjour discovery for this channel: the gateway pushes
    /// `.discovery` events until `.discoveryStop` or the channel closes.
    /// Answered with `.done`.
    case discoveryStart
    case discoveryStop
    /// Parses `tailscale status --json` the app ran; answered with `.tailnet`.
    case tailnetCandidates(statusJSON: Data, port: UInt16)
    /// Gateway-only: drops the gateway's cached token for the account. Answered with `.done`.
    case signOut(issuer: String, audience: String)
    /// Answered with `.done` once every frame sent on the stream before this call has been handed
    /// to the server's connection, and with a failure if one of them wasn't. Closing a stream drops
    /// frames that are still waiting. Only for a gateway whose hello says `confirmsSends`.
    case streamFlush(streamID: UInt64)

    /// For logs: never the arguments.
    public var kind: String {
        switch self {
        case .servers: "servers"
        case .info: "info"
        case .device: "device"
        case .terminals: "terminals"
        case .create: "create"
        case .terminate: "terminate"
        case .forget: "forget"
        case .terminalStatuses: "terminalStatuses"
        case .output: "output"
        case .rawOutput: "rawOutput"
        case .updateDescription: "updateDescription"
        case .updateTags: "updateTags"
        case .runs: "runs"
        case .run: "run"
        case .runStart: "runStart"
        case .runEnd: "runEnd"
        case .runAddMembers: "runAddMembers"
        case .runPutArrangement: "runPutArrangement"
        case .runRestartSlot: "runRestartSlot"
        case .runRemoveSlot: "runRemoveSlot"
        case .rename: "rename"
        case .remove: "remove"
        case .setDefault: "setDefault"
        case .pairStart: "pairStart"
        case .pairSubmitPIN: "pairSubmitPIN"
        case .pairCancel: "pairCancel"
        case .dataRequest: "dataRequest"
        case .networkChanged: "networkChanged"
        case .discoveryStart: "discoveryStart"
        case .discoveryStop: "discoveryStop"
        case .tailnetCandidates: "tailnetCandidates"
        case .signOut: "signOut"
        case .streamFlush: "streamFlush"
        }
    }

    /// One of the calls about running Projects.
    public var isRunCall: Bool {
        switch self {
        case .runs, .run, .runStart, .runEnd, .runAddMembers, .runPutArrangement, .runRestartSlot, .runRemoveSlot: true
        default: false
        }
    }

    /// False for a run call whose Project id or slot would change the request's path. The server
    /// would answer another route's 404, which `meansNoRuns` takes for an old Belfry.
    public var fitsItsPath: Bool {
        switch self {
        case .run(_, let project), .runStart(_, let project, _), .runEnd(_, let project, _, _), .runAddMembers(_, let project, _),
             .runPutArrangement(_, let project, _): ProjectRuns.normalizedID(project) != nil
        case .runRestartSlot(_, let project, let slot, _), .runRemoveSlot(_, let project, let slot):
            ProjectRuns.normalizedID(project) != nil && !slot.isEmpty
                && slot.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0) || $0 == 0x2D || $0 == 0x5F }
        default: true
        }
    }

    public var target: GatewayServerTarget? {
        switch self {
        case .servers, .rename, .remove, .setDefault, .pairStart, .pairSubmitPIN, .pairCancel, .dataRequest, .networkChanged,
             .discoveryStart, .discoveryStop, .tailnetCandidates, .signOut, .streamFlush: nil
        case .info(let target), .device(let target), .terminals(let target, _), .create(let target, _),
             .terminate(let target, _), .forget(let target, _), .terminalStatuses(let target, _), .output(let target, _, _),
             .rawOutput(let target, _, _),
             .updateDescription(let target, _, _), .updateTags(let target, _, _, _),
             .runs(let target), .run(let target, _), .runStart(let target, _, _), .runEnd(let target, _, _, _),
             .runAddMembers(let target, _, _), .runPutArrangement(let target, _, _), .runRestartSlot(let target, _, _, _),
             .runRemoveSlot(let target, _, _): target
        }
    }
}

/// The end of a terminal's output, unaltered.
public nonisolated struct GatewayRawOutput: Codable, Sendable, Equatable {
    public var bytes: Data
    /// The terminal printed more before `bytes`.
    public var truncated: Bool

    public init(bytes: Data, truncated: Bool) {
        self.bytes = bytes
        self.truncated = truncated
    }
}

/// Belfry's `RunStartResponse` without the terminals' secrets, which stay in the gateway.
public nonisolated struct GatewayRunStarted: Codable, Sendable, Equatable {
    /// False when a live run was already there: nothing was started.
    public var started: Bool
    public var adopted: Bool
    public var run: RunStatus
    /// One per terminal the start created or failed to create, in slot order.
    public var results: [GatewayRunSlotResult]

    public init(started: Bool, adopted: Bool, run: RunStatus, results: [GatewayRunSlotResult]) {
        self.started = started
        self.adopted = adopted
        self.run = run
        self.results = results
    }

    public init(_ response: RunStartResponse) {
        self.init(started: response.started, adopted: response.adopted, run: response.run, results: response.results.map(GatewayRunSlotResult.init))
    }
}

public nonisolated struct GatewayRunSlotResult: Codable, Sendable, Equatable {
    public var slot: String
    /// 201, or the refusal's HTTP status.
    public var status: Int
    public var terminal: TerminalInfo?
    public var error: ErrorBody?

    public init(slot: String, status: Int, terminal: TerminalInfo?, error: ErrorBody?) {
        self.slot = slot
        self.status = status
        self.terminal = terminal
        self.error = error
    }

    public init(_ result: RunSlotResult) {
        self.init(slot: result.slot, status: result.status, terminal: result.terminal?.terminal, error: result.error)
    }
}

public nonisolated enum GatewayReply: Codable, Sendable, Equatable {
    case servers([GatewayPairedServer])
    case info(ServerInfo)
    case device(DeviceInfo)
    case terminals([TerminalInfo])
    case terminalStatuses([TerminalRecordStatus])
    /// The created terminal and the creator's usage after the create. The
    /// creator's secrets stay in the gateway.
    case created(TerminalInfo, usage: TerminalUsage?)
    case done
    case pairing(GatewayPairingOffer)
    case paired(GatewayPairedServer)
    /// A terminal's recent output as plain text. Untrusted.
    case output(TerminalOutput)
    /// A terminal's recent output as it printed it. Untrusted; never logged.
    case rawOutput(GatewayRawOutput)
    /// A terminal's description after an `updateDescription`; nil when it has none.
    case terminalDescription(String?)
    /// A terminal's full tag set after an `updateTags`.
    case terminalTags([String])
    case runs(RunList)
    /// A run after `run`, `runAddMembers`, `runRestartSlot` or `runRemoveSlot`.
    case run(RunStatus)
    case runStarted(GatewayRunStarted)
    case runEnded(RunEndResponse)
    case runArrangement(RunArrangementResult)
    /// The server's answer to a `dataRequest`, as it sent it.
    case dataResponse(JSONValue)
    case tailnet(GatewayTailnetCandidates)
}

/// A Codable `BelfryAuthChallenge`.
public nonisolated struct GatewayAuthChallenge: Codable, Sendable, Equatable {
    public var error: String?
    public var description: String?
    public var maxAge: Int?

    public init(error: String?, description: String?, maxAge: Int?) {
        self.error = error
        self.description = description
        self.maxAge = maxAge
    }

    public init(_ challenge: BelfryAuthChallenge) {
        self.init(error: challenge.error?.rawValue, description: challenge.description, maxAge: challenge.maxAge)
    }

    public var belfry: BelfryAuthChallenge {
        BelfryAuthChallenge(error: error.flatMap(BelfryAuthChallenge.Code.init(rawValue:)), description: description, maxAge: maxAge)
    }
}

/// `BelfryClientError`, case for case, so the app can map it in one place.
public nonisolated enum GatewayBelfryError: Codable, Sendable, Equatable {
    case http(status: Int, message: String)
    case invalidResponse
    case protocolMismatch(serverMin: Int, serverMax: Int)
    case unauthorized(GatewayAuthChallenge)
    case limit(BelfryLimitRefusal)
}

/// Why a PIN pairing failed, as the app needs to tell it apart.
public nonisolated enum GatewayPairingError: Codable, Sendable, Equatable {
    /// The server at the address isn't the one that offered to pair. Nothing was stored.
    case serverKeyMismatch
    /// The server is bound to an account and refused a pairing start without a token. Batty
    /// never sends a token while pairing: the server's key isn't verified until the PIN is.
    case boundToAccount
    /// The PIN didn't match; the pairing stays open for another try.
    case wrongPIN(triesLeft: Int)
    /// Too many wrong tries: the server shows a new PIN, and the pairing stays open.
    case newPIN
    /// The server's pairing window closed.
    case windowClosed
    /// Pairing isn't open on the server.
    case notOpen
    /// Another device is pairing with the server.
    case busy
    case rateLimited
    case serverStoreFailed
    /// The server claimed the PIN matched, but its confirmation didn't verify. Nothing was
    /// stored. A security warning, never shown as a wrong PIN.
    case serverConfirmationFailed
    /// The server doesn't offer PIN pairing: its Belfry is too old.
    case serverTooOld
}

public nonisolated enum GatewayCallError: Error, Codable, Sendable, Equatable {
    /// The server answered with a Belfry error.
    case belfry(GatewayBelfryError)
    /// The server refused a run call and said why. "No run of this Project" is one too.
    case runRefused(RunRefusal)
    /// Pairing failed on this side before or after the server answered.
    case pairing(GatewayPairingError)
    /// URL loading failed: TLS, a pin mismatch, a refused connection.
    case transport(domain: String, code: Int, message: String)
    case keyUnavailable(reason: String)
    case storeUnreadable(reason: String)
    /// A store change couldn't be saved; `reason` names the file. When it is
    /// the paired-servers file, nothing changed. When it is the address file,
    /// the pairing change may already be saved without its address change.
    case storeUnwritable(reason: String)
    case notPaired(pin: String)
    case noAddress(pin: String)
    case nameTaken(name: String)
    case invalidName(name: String)
    case responseTooLarge(bytes: Int)
    /// App side: not connected, or the channel closed while waiting.
    case gatewayUnavailable(reason: String)
    /// App side: the helper is older than the app and doesn't know this call. Nothing was sent.
    case helperTooOld
    /// The server answered a `dataRequest` with this error; its code, verbatim.
    case dataRequestFailed(DataError)
    /// A `dataRequest` named a subscription that isn't open, or is reconnecting.
    case dataSubscriptionNotLive
    /// A bound server needs a sign-in the app doesn't have.
    case signInRequired(GatewaySignInNeeded)
    case other(String)

    /// App side: there was no connection to send the call on.
    public static let helperNotConnected = GatewayCallError.gatewayUnavailable(reason: "The Remote Terminals helper isn't connected.")

    /// For a run call: the server doesn't keep runs, because its Belfry is too old. It answers a
    /// path it doesn't know with a 404 without a code; "no run of this Project" has one.
    public var meansNoRuns: Bool {
        if case .belfry(.http(status: 404, _)) = self { return true }
        return false
    }

    /// For a create that was to join a running Project: that has ended.
    public var meansRunEnded: Bool {
        if case .runRefused(let refusal) = self { return refusal.reason == RunRefusal.Reason.notRunning }
        return false
    }

    /// For a call that changes the server and is sent once: whether the server may have done it all
    /// the same. True for a lost or unreadable answer, and for a failure inside the server, which
    /// can come after its terminals started.
    public var leavesOutcomeOpen: Bool {
        switch self {
        case .transport: !provesNothingWasSent
        case .gatewayUnavailable: self != .helperNotConnected
        case .responseTooLarge, .other, .belfry(.invalidResponse): true
        // 503: the server isn't ready to look at requests yet.
        case .belfry(.http(let status, _)): status >= 500 && status != 503
        case .runRefused(let refusal): refusal.code == BelfryErrorCode.internal
        default: false
        }
    }

    /// The `transport` domain of a Belfry stream's close code.
    public static let belfryStreamDomain = "BelfryStream"
    /// Belfry's 1013 close: the server is restarting in place, keeping every
    /// terminal, or the client fell too far behind.
    public var isServerRestarting: Bool {
        if case .transport(Self.belfryStreamDomain, BelfryCloseCode.tryAgainLater, _) = self { return true }
        return false
    }
    /// Belfry's 4003 close: the controller's stream was released on the
    /// server, and the terminal keeps running with no controller.
    public var isDetached: Bool {
        if case .transport(Self.belfryStreamDomain, BelfryCloseCode.detached, _) = self { return true }
        return false
    }
    /// Belfry's 4004 close: another client took control of a terminal that
    /// already had its most observers, so this controller was detached
    /// instead of demoted. The terminal keeps running; don't reconnect.
    public var isDisplaced: Bool {
        if case .transport(Self.belfryStreamDomain, BelfryCloseCode.displaced, _) = self { return true }
        return false
    }

    /// Belfry closed a stream because this Mac isn't paired with the server.
    public var isUnpairedClose: Bool {
        if case .transport(Self.belfryStreamDomain, BelfryCloseCode.policy, let reason) = self { return BelfryPolicyClose.meansNotPaired(reason: reason) }
        return false
    }

    /// The `transport` domain for a server that refused this Mac's certificate, though its own key
    /// was the right one: this Mac was most likely unpaired there. The code is the URL error's.
    public static let deviceRefusedDomain = "BelfryDeviceRefused"
    /// One such failure can also be a connection that dropped at the wrong moment. Only the
    /// gateway makes this error, and only from two in a row.
    public var isDeviceRefused: Bool {
        if case .transport(Self.deviceRefusedDomain, _, _) = self { return true }
        return false
    }

    /// -999 is Belfry's `PinningDelegate` cancelling the TLS challenge on a pin mismatch: a refused
    /// server identity. A user cancel never reaches the app as a transport error. -1200…-1206 are
    /// TLS failures: -1205 is a client certificate the server rejected, -1206 one it required, and
    /// -1206 is also how URL loading reports a 403 over a client-certificate connection (Belfry
    /// never sends one).
    public static let identityURLCodes: Set<Int> = Set([-999]).union(-1206 ... -1200)

    /// Something answered, but not with a key and certificates both sides trust.
    public var isIdentityFailure: Bool {
        if isDeviceRefused { return true }
        guard case .transport(let domain, let code, _) = self else { return false }
        if domain == NSURLErrorDomain || domain == kCFErrorDomainCFNetwork as String { return Self.identityURLCodes.contains(code) }
        return domain == NSOSStatusErrorDomain && (-9899 ... -9800).contains(code)
    }

    /// URL loading codes raised before any request byte reached the server:
    /// the name didn't resolve, the connection was refused or unreachable, or
    /// TLS failed. `cancelled` is the pin or client-certificate rejection
    /// (`.cancelAuthenticationChallenge` in Belfry's session delegate) during
    /// the handshake; the gateway rules out a cancelled task separately, by
    /// `Task.isCancelled`. Timeouts, lost connections and bad responses are
    /// absent on purpose: the server may already have acted.
    private static let urlCodesBeforeSending: Set<Int> = [
        NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost, NSURLErrorDNSLookupFailed,
        NSURLErrorNotConnectedToInternet, NSURLErrorCannotLoadFromNetwork,
        NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateHasBadDate, NSURLErrorServerCertificateUntrusted,
        NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateNotYetValid,
        NSURLErrorClientCertificateRejected, NSURLErrorClientCertificateRequired,
        NSURLErrorCancelled,
    ]

    /// POSIX connect failures: no connection, so nothing was sent.
    private static let posixCodesBeforeSending: Set<Int> = [Int(ECONNREFUSED), Int(EHOSTUNREACH), Int(ENETUNREACH)]

    /// The request provably never reached the server. A refused device with a lost connection
    /// (-1005) proves nothing: the server may have acted before the answer was lost.
    public var provesNothingWasSent: Bool {
        guard case .transport(let domain, let code, _) = self else { return false }
        if domain == NSURLErrorDomain || domain == Self.deviceRefusedDomain || domain == kCFErrorDomainCFNetwork as String { return Self.urlCodesBeforeSending.contains(code) }
        if domain == NSPOSIXErrorDomain { return Self.posixCodesBeforeSending.contains(code) }
        return false
    }
}

public nonisolated enum GatewayResult: Codable, Sendable, Equatable {
    case success(GatewayReply)
    case failure(GatewayCallError)
}

public nonisolated struct GatewayRequest: Codable, Sendable, Equatable {
    public var id: UInt64
    public var call: GatewayCall

    public init(id: UInt64, call: GatewayCall) {
        self.id = id
        self.call = call
    }
}

public nonisolated struct GatewayResponse: Codable, Sendable, Equatable {
    public var id: UInt64
    public var result: GatewayResult

    public init(id: UInt64, result: GatewayResult) {
        self.id = id
        self.result = result
    }
}
