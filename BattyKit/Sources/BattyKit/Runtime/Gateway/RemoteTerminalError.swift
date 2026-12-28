// RemoteTerminalError.swift

import BelfryProtocol
import Foundation
import GatewayProtocol

public nonisolated enum RemoteOperation: String, Sendable {
    case info, device, list, create, terminate, forget, pair, rename, remove, data, output, describe, tag
    case runs, runStart, runEnd, runRestart, runChange

    public init(_ call: GatewayCall) {
        switch call {
        case .servers, .terminals, .terminalStatuses: self = .list
        case .info: self = .info
        case .device: self = .device
        case .create: self = .create
        case .terminate: self = .terminate
        case .forget: self = .forget
        case .output, .rawOutput: self = .output
        case .updateDescription: self = .describe
        case .updateTags: self = .tag
        case .runs, .run: self = .runs
        case .runStart: self = .runStart
        case .runEnd: self = .runEnd
        case .runRestartSlot: self = .runRestart
        case .runAddMembers, .runPutArrangement, .runRemoveSlot: self = .runChange
        case .rename, .setDefault: self = .rename
        case .remove: self = .remove
        case .pairStart, .pairSubmitPIN, .pairCancel: self = .pair
        case .dataRequest, .networkChanged: self = .data
        case .discoveryStart, .discoveryStop, .tailnetCandidates: self = .list
        case .signOut, .streamFlush: self = .info
        }
    }

    /// On a running Project, not on one terminal.
    var isRunCall: Bool {
        switch self {
        case .runs, .runStart, .runEnd, .runRestart, .runChange: true
        default: false
        }
    }
}

public nonisolated enum RemoteErrorCategory: String, Sendable, CaseIterable {
    case retryable, needsSignIn, notPermitted, limitReached, gone, serverProblem, localProblem, battyBug
}

public nonisolated enum RemoteErrorRemedy: String, Sendable {
    case tryAgain, signIn, openSettings, none
}

public nonisolated enum RemoteRetryPolicy: Equatable, Sendable {
    /// Retrying can't help until something changes.
    case none
    /// Transient. A caller that retries by itself backs off by `backoffDelay(attempt:)`; creates
    /// are never retried automatically.
    case backoff
    /// A rate limit: no retry of any kind before `seconds`.
    case notBefore(seconds: Int)

    public static func rateLimit(retryAfter seconds: Int) -> RemoteRetryPolicy {
        .notBefore(seconds: min(max(seconds, 0), 3600))
    }

    /// 1, 2, 4, 8, 16, then 30 seconds.
    public static func backoffDelay(attempt: Int) -> TimeInterval {
        let attempt = max(attempt, 0)
        return attempt >= 5 ? 30 : TimeInterval(1 << attempt)
    }

    public func earliestRetry(failedAt: Date) -> Date? {
        switch self {
        case .none: nil
        case .backoff: failedAt
        case .notBefore(let seconds): failedAt.addingTimeInterval(TimeInterval(seconds))
        }
    }

    public func allowsRetry(at now: Date, failedAt: Date) -> Bool {
        guard let earliest = earliestRetry(failedAt: failedAt) else { return false }
        return now >= earliest
    }
}

/// Stable machine-readable kinds: the raw values are the CLI/MCP error codes.
public nonisolated enum RemoteErrorKind: String, Sendable, CaseIterable {
    case unreachable
    case serverIdentity = "server-identity"
    case connectionFailed = "connection-failed"
    /// The server answered but closed a new data connection for now: it still
    /// counts earlier ones from this Mac.
    case serverBusy = "server-busy"
    case cantIdentifyThisMac = "cant-identify-this-mac"
    case ownerNotSignedIn = "owner-not-signed-in"
    case notPairedOnServer = "not-paired-on-server"
    case cantCreate = "cant-create"
    case notPermitted = "not-permitted"
    case conflict
    case pairingRefused = "pairing-refused"
    case alreadyForgotten = "already-forgotten"
    case pairingExpired = "pairing-expired"
    case gone
    case folderMissing = "folder-missing"
    case invalidRequest = "invalid-request"
    case tooManyPairingAttempts = "too-many-pairing-attempts"
    case serverStoreFailed = "server-store-failed"
    case signInUnavailable = "sign-in-unavailable"
    case serverError = "server-error"
    case invalidResponse = "invalid-response"
    case protocolMismatch = "protocol-mismatch"
    case signInRequired = "sign-in-required"
    case signInRejected = "sign-in-rejected"
    case recentSignInRequired = "recent-sign-in-required"
    case terminalLimit = "terminal-limit"
    case agentTerminalLimit = "agent-terminal-limit"
    case serverTerminalLimit = "server-terminal-limit"
    case rateLimited = "rate-limited"
    case atCapacity = "at-capacity"
    case pairingKeyMismatch = "pairing-key-mismatch"
    case pairingBoundServer = "pairing-bound-server"
    case pairingWrongPIN = "pairing-wrong-pin"
    case pairingNewPIN = "pairing-new-pin"
    case pairingNotOpen = "pairing-not-open"
    case pairingBusy = "pairing-busy"
    case pairingConfirmationFailed = "pairing-confirmation-failed"
    case pairingServerTooOld = "pairing-server-too-old"
    case keyUnavailable = "key-unavailable"
    case storeUnreadable = "store-unreadable"
    case storeUnwritable = "store-unwritable"
    case notPaired = "not-paired"
    case noAddress = "no-address"
    case nameTaken = "name-taken"
    case invalidName = "invalid-name"
    case responseTooLarge = "response-too-large"
    case gatewayUnavailable = "gateway-unavailable"
    case unsupportedService = "unsupported-service"
    /// The server didn't answer a data request in time. For a folder read on
    /// a Mac, macOS may be asking for permission on the server's screen.
    case timedOut = "timed-out"
    /// No clear answer came to a request that starts or ends a Project's terminals, so it may
    /// have been done.
    case unanswered
    case cancelled
    case `internal`
}

/// Every Belfry error, gateway error and transport failure as Batty shows it. The one mapping
/// every remote terminal surface uses.
public nonisolated struct RemoteTerminalError: Error, Equatable, Sendable {
    public let kind: RemoteErrorKind
    public let category: RemoteErrorCategory
    /// Localized and user-facing.
    public let message: String
    public let remedy: RemoteErrorRemedy
    public let retry: RemoteRetryPolicy
    /// The server's or system's own text, verbatim, for logs and `--json`; never shown alone.
    public let detail: String?
    /// From a limit refusal.
    public let usage: TerminalUsage?
    /// A data refusal's or end's own message from the server, verbatim (`log`'s words for a
    /// Logs Pane); never shown alone.
    public let serverMessage: String?
    /// A data refusal's `DataError.reason` (`DataErrorReason`), verbatim: which limit a `limit`
    /// refusal hit. Nil from older servers and for anything but a refusal.
    public let serverReason: String?
    /// A data refusal's `DataError.code` or a data end's `DataEnded.reason`, verbatim. Nil for
    /// disconnects, transport failures and anything but a data refusal or end.
    public let serverCode: String?

    /// A 404 on forget: the record is already gone, which is what forget wanted.
    public var meansSuccess: Bool { kind == .alreadyForgotten }

    public static var genericServerName: String { String(localized: "the server", comment: "Remote terminal errors: stands in for a paired server's name when none is known") }

    public init(kind: RemoteErrorKind, category: RemoteErrorCategory, message: String, remedy: RemoteErrorRemedy = .none,
                retry: RemoteRetryPolicy = .none, detail: String? = nil, usage: TerminalUsage? = nil,
                serverMessage: String? = nil, serverReason: String? = nil, serverCode: String? = nil) {
        self.kind = kind
        self.category = category
        self.message = message
        self.remedy = remedy
        self.retry = retry
        self.detail = detail
        self.usage = usage
        self.serverMessage = serverMessage
        self.serverReason = serverReason
        self.serverCode = serverCode
    }

    /// The same error carrying the server's own code, message and reason.
    func withServerFields(code: String, message text: String?, reason: String? = nil) -> RemoteTerminalError {
        RemoteTerminalError(kind: kind, category: category, message: message, remedy: remedy, retry: retry,
                            detail: detail, usage: usage, serverMessage: text, serverReason: reason, serverCode: code)
    }

    /// An unreachable error that says why, when the server is known only by a `.local` name;
    /// every other error, or no hint, is returned unchanged.
    public func explaining(_ hint: RemoteLocalNetworkHint?, serverName: String) -> RemoteTerminalError {
        guard let hint, kind == .unreachable else { return self }
        let text = String(localized: "Can't reach \(serverName). \(hint.text)",
                          comment: "Remote terminal errors: an unreachable server followed by why")
        return RemoteTerminalError(kind: kind, category: category, message: text, remedy: remedy, retry: retry, detail: detail,
                                   usage: usage, serverMessage: serverMessage, serverReason: serverReason, serverCode: serverCode)
    }

    public init(_ error: GatewayCallError, operation: RemoteOperation, serverName: String,
                workingDirectory: String? = nil) {
        let server = serverName
        if error.leavesOutcomeOpen, !error.isDeviceRefused, let message = Self.unansweredMessage(operation, server: server) {
            let detail = RemoteTerminalError(error, operation: .runs, serverName: server).detail
            self.init(kind: .unanswered, category: .serverProblem, message: message, detail: detail)
            return
        }
        switch error {
        case .runRefused(let refusal):
            self = Self.mapRunRefusal(refusal, operation: operation, server: server)
        case .belfry(let belfry):
            self = Self.map(belfry, operation: operation, server: server, workingDirectory: workingDirectory)
        case .pairing(let pairing):
            switch pairing {
            case .serverKeyMismatch:
                self.init(kind: .pairingKeyMismatch, category: .notPermitted,
                          message: String(localized: "The server at this address isn't the one that offered to pair, so something between this Mac and the server may be intercepting the connection. Nothing was paired."))
            case .boundToAccount:
                self.init(kind: .pairingBoundServer, category: .notPermitted,
                          message: String(localized: "\(server) requires its owner's account, and Batty can't pair with a server that does yet. Pair this Mac before the server is set up to require its owner's account."))
            case .wrongPIN(let triesLeft):
                let text = triesLeft == 1
                    ? String(localized: "That PIN didn't match. 1 try left.")
                    : String(localized: "That PIN didn't match. \(triesLeft) tries left.")
                self.init(kind: .pairingWrongPIN, category: .notPermitted, message: text, remedy: .tryAgain)
            case .newPIN:
                self.init(kind: .pairingNewPIN, category: .notPermitted,
                          message: String(localized: "Too many tries. A new PIN is showing on \(server)."), remedy: .tryAgain)
            case .windowClosed:
                self.init(kind: .pairingExpired, category: .gone,
                          message: String(localized: "Pairing timed out. Open pairing on the server and try again."), remedy: .tryAgain)
            case .notOpen:
                self.init(kind: .pairingNotOpen, category: .notPermitted,
                          message: String(localized: "Pairing isn't open on \(server). Run belfry pair there, or choose Pair a Device… in Belfry's menu, then try again."),
                          remedy: .tryAgain)
            case .busy:
                self.init(kind: .pairingBusy, category: .limitReached,
                          message: String(localized: "Another device is pairing with \(server). Try again when it's done."), remedy: .tryAgain)
            case .rateLimited:
                self.init(kind: .tooManyPairingAttempts, category: .limitReached,
                          message: String(localized: "Too many pairing attempts. Open pairing again on \(server)."))
            case .serverStoreFailed:
                self.init(kind: .serverStoreFailed, category: .serverProblem,
                          message: String(localized: "\(server) couldn't save the pairing, so nothing was paired. Try again."), remedy: .tryAgain)
            case .serverTooOld:
                self.init(kind: .pairingServerTooOld, category: .serverProblem,
                          message: String(localized: "This server is too old to pair; update Belfry."))
            case .serverConfirmationFailed:
                self.init(kind: .pairingConfirmationFailed, category: .notPermitted,
                          message: String(localized: "\(server) couldn't prove it knows the PIN, so something between this Mac and the server may be intercepting the connection. Nothing was paired."))
            }
        case .transport(let domain, let code, let message):
            self = Self.mapTransport(domain: domain, code: code, message: message, server: server, operation: operation)
        case .keyUnavailable(let reason):
            self.init(kind: .keyUnavailable, category: .localProblem,
                      message: String(localized: "This Mac's key couldn't be read: \(Self.unstopped(reason))."), remedy: .openSettings, detail: reason)
        case .storeUnreadable(let reason):
            self.init(kind: .storeUnreadable, category: .localProblem,
                      message: String(localized: "Batty couldn't read its list of paired servers: \(Self.unstopped(reason))."), detail: reason)
        case .storeUnwritable(let reason):
            self.init(kind: .storeUnwritable, category: .localProblem,
                      message: String(localized: "Batty couldn't save its list of paired servers: \(Self.unstopped(reason))."), detail: reason)
        case .notPaired:
            self.init(kind: .notPaired, category: .notPermitted,
                      message: String(localized: "This Mac isn't paired with \(server)."), remedy: .openSettings)
        case .noAddress:
            self.init(kind: .noAddress, category: .localProblem,
                      message: String(localized: "Batty doesn't know an address for \(server)."), remedy: .openSettings)
        case .nameTaken(let name):
            self.init(kind: .nameTaken, category: .localProblem,
                      message: String(localized: "Another server is already called \(name)."), detail: name)
        case .invalidName(let name):
            self.init(kind: .invalidName, category: .localProblem,
                      message: String(localized: "A server's name can use only 1 to 32 lowercase letters, digits and hyphens, starting and ending with a letter or digit."),
                      detail: name)
        case .responseTooLarge(let bytes):
            let size = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
            self.init(kind: .responseTooLarge, category: .serverProblem,
                      message: String(localized: "\(server)'s answer was too large (\(size))."))
        case .gatewayUnavailable(let reason):
            self.init(kind: .gatewayUnavailable, category: .retryable,
                      message: String(localized: "Batty's background helper isn't available: \(Self.unstopped(reason))."),
                      remedy: .tryAgain, retry: .backoff, detail: reason)
        case .helperTooOld:
            self.init(kind: .gatewayUnavailable, category: .localProblem, message: RemoteHelperOutage.otherVersion.message(server: server))
        case .dataRequestFailed(let error):
            self = Self.mapRefusal(error, server: server)
        case .signInRequired(let needed):
            self = Self.mapSignInNeeded(needed, operation: operation, server: server)
        case .dataSubscriptionNotLive:
            self.init(kind: .connectionFailed, category: .retryable,
                      message: String(localized: "Batty isn't connected to \(server) right now."), remedy: .tryAgain, retry: .backoff)
        case .other(let text):
            if text == "cancelled" {
                self.init(kind: .cancelled, category: .retryable,
                          message: String(localized: "The request to \(server) was cancelled."), remedy: .tryAgain)
            } else {
                self.init(kind: .internal, category: .battyBug,
                          message: String(localized: "Something went wrong in Batty: \(text)."), detail: text)
            }
        }
    }

    /// `reason` without its full stop, for a sentence that ends with it.
    static func unstopped(_ reason: String) -> String {
        reason.hasSuffix(".") && !reason.hasSuffix("..") ? String(reason.dropLast()) : reason
    }

    /// How a data subscription ended, as Batty shows it. Belfry's code goes in `detail`, verbatim.
    public init(dataEnded reason: GatewayDataEnded.Reason, serverName: String) {
        let server = serverName
        switch reason {
        case .refused(let error):
            self = Self.mapRefusal(error, server: server)
        case .ended(let ended):
            self = Self.mapEnded(ended, server: server)
        case .disconnected(let disconnect):
            self = Self.mapDisconnect(disconnect, server: server)
        case .failed(let error):
            self.init(error, operation: .data, serverName: server)
        }
    }

    // MARK: - Data subscriptions

    private static func dataDetail(_ code: String, _ message: String?) -> String {
        guard let message, !message.isEmpty else { return code }
        return "\(code): \(message)"
    }

    private static func unsupportedService(server: String, detail: String) -> RemoteTerminalError {
        RemoteTerminalError(kind: .unsupportedService, category: .serverProblem,
                            message: String(localized: "\(server)'s Belfry doesn't serve this view. Update Belfry on \(server)."), detail: detail)
    }

    private static func mapRefusal(_ error: DataError, server: String) -> RemoteTerminalError {
        mapRefusalCode(error, server: server)
            .withServerFields(code: error.code.rawValue, message: error.message, reason: error.reason)
    }

    private static func mapRefusalCode(_ error: DataError, server: String) -> RemoteTerminalError {
        let detail = dataDetail(error.code.rawValue, error.message)
        switch error.code {
        // A static on `.other`, so it must come before the `.other` arm.
        case .needsPermissionOnServer:
            return RemoteTerminalError(kind: .notPermitted, category: .notPermitted,
                                       message: RemoteViewStatusText.needsPermission(server: server), detail: detail)
        case .unknownService, .unsupportedVersion, .unsupportedDialect:
            return unsupportedService(server: server, detail: detail)
        case .notPermitted:
            return RemoteTerminalError(kind: .notPermitted, category: .notPermitted,
                                       message: String(localized: "\(server) doesn't let this Mac read that."), detail: detail)
        case .notFound:
            return RemoteTerminalError(kind: .gone, category: .gone,
                                       message: String(localized: "That is gone from \(server)."), detail: detail)
        case .badParams, .unknownRequest, .badChannel:
            return RemoteTerminalError(kind: .invalidRequest, category: .battyBug,
                                       message: String(localized: "\(server) refused the request: \(error.code.rawValue)."), detail: detail)
        case .limit:
            return RemoteTerminalError(kind: .rateLimited, category: .limitReached,
                                       message: limitMessage(reason: error.reason, server: server),
                                       remedy: .tryAgain, retry: .backoff, detail: detail)
        case .timedOut:
            return RemoteTerminalError(kind: .timedOut, category: .serverProblem,
                                       message: String(localized: "\(server) didn't answer in time."), remedy: .tryAgain, detail: detail)
        case .failed, .other:
            return RemoteTerminalError(kind: .serverError, category: .serverProblem,
                                       message: String(localized: "\(server) couldn't answer: \(error.code.rawValue)."), remedy: .tryAgain, detail: detail)
        }
    }

    /// Promises no other try: a view that waits for one has its own strip (`RemoteViewStatusText`).
    private static func limitMessage(reason: String?, server: String) -> String {
        switch reason {
        case DataErrorReason.operationBudget?:
            String(localized: "Batty asked \(server) for too much at once. Try again in a moment.")
        case DataErrorReason.perDevice?, DataErrorReason.perConnectionSubscriptions?:
            String(localized: "This Mac has too many views of \(server) open. Close one, then open this one again.")
        case DataErrorReason.perHost?:
            String(localized: "\(server) can't run more of these views at once. Open this one again later.")
        default:
            String(localized: "\(server) can't take this request right now.")
        }
    }

    private static func mapEnded(_ ended: DataEnded, server: String) -> RemoteTerminalError {
        mapEndedReason(ended, server: server).withServerFields(code: ended.reason.rawValue, message: ended.message)
    }

    private static func mapEndedReason(_ ended: DataEnded, server: String) -> RemoteTerminalError {
        let detail = dataDetail(ended.reason.rawValue, ended.message)
        switch ended.reason {
        case .targetEnded:
            return RemoteTerminalError(kind: .gone, category: .gone,
                                       message: String(localized: "What this view showed is gone from \(server)."), detail: detail)
        case .permissionRemoved:
            return RemoteTerminalError(kind: .notPermitted, category: .notPermitted,
                                       message: String(localized: "\(server) no longer lets this Mac read that."), detail: detail)
        case .tooSlow:
            return RemoteTerminalError(kind: .connectionFailed, category: .retryable,
                                       message: String(localized: "The connection to \(server) was too slow to keep up."),
                                       remedy: .tryAgain, retry: .backoff, detail: detail)
        case .failed, .other:
            return RemoteTerminalError(kind: .serverError, category: .serverProblem,
                                       message: String(localized: "\(server) stopped sending this view: \(ended.reason.rawValue)."),
                                       remedy: .tryAgain, detail: detail)
        }
    }

    private static func mapDisconnect(_ disconnect: GatewayDataDisconnect, server: String) -> RemoteTerminalError {
        switch disconnect {
        case .policy(let reason) where BelfryPolicyClose.meansNotPaired(reason: reason):
            return RemoteTerminalError(kind: .notPaired, category: .notPermitted,
                                       message: String(localized: "This Mac isn't paired with \(server)."), remedy: .openSettings, detail: reason)
        case .policy(let reason):
            return RemoteTerminalError(kind: .notPermitted, category: .notPermitted,
                                       message: String(localized: "\(server) closed the connection: \(reason)."), detail: reason)
        case .unauthorized(let challenge):
            return mapUnauthorized(challenge, operation: .data, server: server)
        case .signInRequired(let needed):
            return mapSignInNeeded(needed, operation: .data, server: server)
        case .http(let status):
            if status == 404 {
                return unsupportedService(server: server, detail: "HTTP 404")
            }
            return RemoteTerminalError(kind: .serverError, category: .serverProblem,
                                       message: String(localized: "\(server) had a problem (HTTP \(status))."), remedy: .tryAgain,
                                       detail: "HTTP \(status)")
        case .protocolError(let code):
            return RemoteTerminalError(kind: .protocolMismatch, category: .serverProblem,
                                       message: String(localized: "\(server) sent data Batty couldn't read. Update the older of Batty and Belfry."),
                                       detail: "close code \(code)")
        }
    }

    // MARK: - Running Projects

    /// Nil for an operation whose result is easy to read again and starts or ends nothing.
    private static func unansweredMessage(_ operation: RemoteOperation, server: String) -> String? {
        switch operation {
        case .runStart: String(localized: "Batty got no clear answer from \(server), so the Project may have started there.")
        case .runEnd: String(localized: "Batty got no clear answer from \(server), so the Project may have ended there.")
        case .runRestart: String(localized: "Batty got no clear answer from \(server), so the terminal may have started again.")
        default: nil
        }
    }

    /// Belfry's own text goes in `detail` only.
    private static func mapRunRefusal(_ refusal: RunRefusal, operation: RemoteOperation, server: String) -> RemoteTerminalError {
        func make(_ kind: RemoteErrorKind, _ category: RemoteErrorCategory, _ text: String, remedy: RemoteErrorRemedy = .none) -> RemoteTerminalError {
            RemoteTerminalError(kind: kind, category: category, message: text, remedy: remedy, detail: refusal.error,
                                serverReason: refusal.reason, serverCode: refusal.code)
        }
        switch refusal.reason {
        case RunRefusal.Reason.running?:
            return make(.conflict, .notPermitted, String(localized: "Terminals of this Project already run on \(server)."))
        case RunRefusal.Reason.changed?:
            return make(.conflict, .notPermitted, String(localized: "This Project was changed on \(server) in the meantime."))
        case RunRefusal.Reason.commands?:
            return make(.conflict, .notPermitted, String(localized: "The startup commands on \(server) aren't the ones that were approved."))
        case RunRefusal.Reason.members?:
            return make(.conflict, .notPermitted, String(localized: "This Project's terminals on \(server) changed in the meantime."))
        case RunRefusal.Reason.arrangement?:
            return make(.conflict, .notPermitted, String(localized: "Another Mac changed this Project's layout on \(server) in the meantime."))
        case RunRefusal.Reason.notRunning? where operation == .create:
            return make(.conflict, .notPermitted, String(localized: "This Project has ended on \(server). Open it again to start it."))
        case RunRefusal.Reason.notRunning?:
            return make(.conflict, .notPermitted, String(localized: "This Project isn't running on \(server)."))
        case RunRefusal.Reason.notLost?:
            return make(.conflict, .notPermitted, String(localized: "This Project can't be brought back on \(server); it can only be started again."))
        case RunRefusal.Reason.slotRunning?:
            return make(.conflict, .notPermitted, String(localized: "That terminal is still running on \(server)."))
        default:
            break
        }
        switch refusal.code {
        case BelfryErrorCode.notPermitted:
            switch refusal.error {
            case BelfryText.cantIdentify, BelfryText.ownerNotSignedIn, BelfryText.notPaired:
                return mapHTTP(status: 409, message: refusal.error, operation: operation, server: server, workingDirectory: nil)
            default:
                return make(.notPermitted, .notPermitted, String(localized: "\(server) doesn't let this Mac control these terminals."))
            }
        case BelfryErrorCode.notFound:
            return make(.gone, .gone, String(localized: "\(server) has no such running Project or terminal."))
        case BelfryErrorCode.invalidRequest, BelfryErrorCode.tooLarge:
            if refusal.error == BelfryText.folderMissing {
                return make(.folderMissing, .notPermitted, String(localized: "The Project's folder doesn't exist on \(server)."))
            }
            return make(.invalidRequest, .battyBug, String(localized: "\(server) couldn't use Batty's request for this Project."))
        case BelfryErrorCode.conflict:
            return make(.conflict, .notPermitted, String(localized: "\(server) can't do that with this Project now."), remedy: .tryAgain)
        default:
            return make(.serverError, .serverProblem, String(localized: "\(server) had a problem with this Project."), remedy: .tryAgain)
        }
    }

    // MARK: - Belfry

    /// Belfry's exact refusal texts at the pinned commit.
    private enum BelfryText {
        static let notPermittedPrefix = "not permitted: "
        /// BelfryServer `Caller.swift`.
        static let cantIdentify = "not permitted: the server can't identify this device"
        /// BelfryServer `AccountBinding.swift`.
        static let ownerNotSignedIn = "not permitted: the server's owner hasn't signed in on it"
        /// BelfryServer `Caller.swift`.
        static let notPaired = "not permitted: this device is not paired"
        /// BelfryServer `Caller.swift`.
        static let mayNotCreate = "not permitted: this device may not create terminals"
        /// BelfryShell `ShellProvider.swift`.
        static let folderMissing = "working directory not found"
        /// BelfryServer `BelfryServer.pairingFailure`.
        static let pairingNotSaved = "the server couldn't save the pairing"
    }

    private static func map(_ error: GatewayBelfryError, operation: RemoteOperation, server: String,
                            workingDirectory: String?) -> RemoteTerminalError {
        switch error {
        case .http(let status, let message):
            return mapHTTP(status: status, message: message, operation: operation, server: server, workingDirectory: workingDirectory)
        case .invalidResponse:
            return RemoteTerminalError(kind: .invalidResponse, category: .serverProblem,
                                       message: String(localized: "\(server) sent an answer Batty couldn't read."), remedy: .tryAgain)
        case .protocolMismatch(let low, let high):
            let theirs = rangeText(low...max(low, high))
            let ours = rangeText(BelfryProtocolVersion.supported)
            return RemoteTerminalError(kind: .protocolMismatch, category: .serverProblem,
                                       message: String(localized: "\(server) speaks Belfry protocol \(theirs); this version of Batty speaks \(ours). Update the older one."),
                                       detail: "server \(low)...\(high), client \(BelfryProtocolVersion.supported.lowerBound)...\(BelfryProtocolVersion.supported.upperBound)")
        case .unauthorized(let challenge):
            return mapUnauthorized(challenge, operation: operation, server: server)
        case .limit(let refusal):
            return mapLimit(refusal, server: server)
        }
    }

    private static func mapHTTP(status: Int, message: String, operation: RemoteOperation, server: String,
                                workingDirectory: String?) -> RemoteTerminalError {
        func make(_ kind: RemoteErrorKind, _ category: RemoteErrorCategory, _ text: String,
                  remedy: RemoteErrorRemedy = .none, retry: RemoteRetryPolicy = .none) -> RemoteTerminalError {
            RemoteTerminalError(kind: kind, category: category, message: text, remedy: remedy, retry: retry, detail: message)
        }
        switch status {
        case 404 where operation.isRunCall:
            return make(.unsupportedService, .serverProblem, String(localized: "\(server)'s Belfry can't keep Projects running. Update Belfry on \(server)."))
        case 429 where operation.isRunCall:
            return make(.rateLimited, .limitReached, String(localized: "\(server) reached a limit for running Projects."))
        case 409:
            if operation == .pair {
                return make(.pairingRefused, .notPermitted, String(localized: "Pairing with \(server) didn't finish: \(message)."), remedy: .tryAgain)
            }
            switch message {
            case BelfryText.cantIdentify:
                return make(.cantIdentifyThisMac, .serverProblem, String(localized: "\(server)'s Belfry can't identify this Mac yet."))
            case BelfryText.ownerNotSignedIn:
                return make(.ownerNotSignedIn, .needsSignIn, String(localized: "\(server)'s owner hasn't signed in on it yet. Sign in on \(server) first."))
            case BelfryText.notPaired:
                return make(.notPairedOnServer, .notPermitted, String(localized: "\(server) no longer has this Mac paired."), remedy: .openSettings)
            case BelfryText.mayNotCreate:
                return make(.cantCreate, .notPermitted, String(localized: "\(server) doesn't let this Mac create terminals."))
            default:
                if message.hasPrefix(BelfryText.notPermittedPrefix) {
                    let why = String(message.dropFirst(BelfryText.notPermittedPrefix.count))
                    return make(.notPermitted, .notPermitted, String(localized: "\(server) doesn't allow that: \(why)."))
                }
                return make(.conflict, .notPermitted, String(localized: "\(server) refused: \(message)."))
            }
        case 404:
            switch operation {
            case .forget:
                return make(.alreadyForgotten, .gone, String(localized: "That terminal is already gone from \(server)."))
            case .pair:
                return make(.pairingExpired, .gone, String(localized: "That pairing request is gone from \(server). Start pairing again."), remedy: .tryAgain)
            case .info, .device, .list, .create, .terminate, .rename, .remove, .data, .output, .describe, .tag,
                 .runs, .runStart, .runEnd, .runRestart, .runChange:
                return make(.gone, .gone, String(localized: "That terminal is gone from \(server)."))
            }
        case 400:
            if message == BelfryText.folderMissing {
                let text = if let workingDirectory {
                    String(localized: "\(workingDirectory) doesn't exist on \(server).")
                } else {
                    String(localized: "That folder doesn't exist on \(server).")
                }
                return make(.folderMissing, .notPermitted, text)
            }
            return make(.invalidRequest, .battyBug, String(localized: "\(server) refused the request: \(message)."))
        case 429:
            return make(.tooManyPairingAttempts, .limitReached, String(localized: "Too many pairing attempts. Open pairing again on \(server)."))
        case 503:
            return make(.signInUnavailable, .serverProblem, String(localized: "\(server) can't check sign-ins yet: it hasn't fetched its sign-in keys."),
                        remedy: .tryAgain, retry: .backoff)
        default:
            if status == 500, operation == .pair, message == BelfryText.pairingNotSaved {
                return make(.serverStoreFailed, .serverProblem, String(localized: "\(server) couldn't save the pairing, so nothing was paired. Try again."), remedy: .tryAgain)
            }
            return make(.serverError, .serverProblem, String(localized: "\(server) had a problem (HTTP \(status)): \(message)."), remedy: .tryAgain)
        }
    }

    private static func mapUnauthorized(_ challenge: GatewayAuthChallenge, operation: RemoteOperation, server: String) -> RemoteTerminalError {
        let kind: RemoteErrorKind = switch challenge.error.flatMap(BelfryAuthChallenge.Code.init(rawValue:)) {
        case nil: challenge.error == nil ? .signInRequired : .signInRejected
        case .invalidToken: .signInRejected
        case .insufficientUserAuthentication: .recentSignInRequired
        }
        let detail = [challenge.error, challenge.description, challenge.maxAge.map { "max_age=\($0)" }].compactMap { $0 }.joined(separator: " ")
        return RemoteTerminalError(kind: kind, category: .needsSignIn, message: signInMessage(kind, operation: operation, server: server),
                                   remedy: .signIn, detail: detail.isEmpty ? nil : detail)
    }

    /// The gateway had no token for a bound server. Never carries a token: there is none.
    private static func mapSignInNeeded(_ needed: GatewaySignInNeeded, operation: RemoteOperation, server: String) -> RemoteTerminalError {
        if needed.isTemporary {
            return RemoteTerminalError(kind: .signInUnavailable, category: .retryable,
                                       message: String(localized: "Batty can't renew your sign-in to \(server) right now: the account's service didn't answer."),
                                       remedy: .tryAgain, retry: .backoff)
        }
        let kind: RemoteErrorKind = needed.recent ? .recentSignInRequired : .signInRequired
        let message = needed.appUnavailable
            ? String(localized: "Batty needs to be running to sign in to \(server).")
            : signInMessage(kind, operation: operation, server: server)
        return RemoteTerminalError(kind: kind, category: .needsSignIn, message: message, remedy: .signIn)
    }

    private static func signInMessage(_ kind: RemoteErrorKind, operation: RemoteOperation, server: String) -> String {
        switch kind {
        case .signInRejected: String(localized: "\(server) didn't accept your sign-in. Sign in again.")
        case .recentSignInRequired:
            operation == .create
                ? String(localized: "\(server) needs a recent sign-in to create a terminal.")
                : String(localized: "\(server) needs a recent sign-in to do that.")
        default: String(localized: "Sign in to use \(server).")
        }
    }

    private static func mapLimit(_ refusal: BelfryLimitRefusal, server: String) -> RemoteTerminalError {
        switch refusal {
        case .terminalLimit(let limit, let active, let scope, let usage):
            let (kind, message): (RemoteErrorKind, String) = switch scope {
            case .device: (.terminalLimit, String(localized: "\(server) already has \(active) of \(limit) terminals from this Mac running. End one to start another."))
            case .agent: (.agentTerminalLimit, String(localized: "Agents on this Mac already have \(active) of \(limit) terminals running on \(server)."))
            case .server: (.serverTerminalLimit, String(localized: "\(server) is running its limit of \(limit) terminals."))
            case .unknown: (.serverTerminalLimit, String(localized: "\(server) reached a limit of \(limit) terminals. End one to start another."))
            }
            return RemoteTerminalError(kind: kind, category: .limitReached, message: message, detail: refusal.description, usage: usage)
        case .rateLimited(let seconds, let usage):
            let retry = RemoteRetryPolicy.rateLimit(retryAfter: seconds)
            let shown = if case .notBefore(let clamped) = retry { clamped } else { seconds }
            return RemoteTerminalError(kind: .rateLimited, category: .limitReached,
                                       message: String(localized: "Too many new terminals on \(server). Try again in \(shown) seconds."),
                                       remedy: .tryAgain, retry: retry, detail: refusal.description, usage: usage)
        case .atCapacity:
            return RemoteTerminalError(kind: .atCapacity, category: .limitReached,
                                       message: String(localized: "\(server) can't start more terminals right now."),
                                       remedy: .tryAgain, retry: .backoff, detail: refusal.description)
        }
    }

    private static func rangeText(_ range: ClosedRange<Int>) -> String {
        range.lowerBound == range.upperBound ? "\(range.lowerBound)" : "\(range.lowerBound)–\(range.upperBound)"
    }

    // MARK: - Transport

    nonisolated static let unreachableURLCodes: Set<Int> = [-1001, -1003, -1004, -1005, -1006, -1009, -1018, -1020]
    nonisolated static let unreachablePOSIXCodes: Set<Int> = [
        Int(ECONNREFUSED), Int(ETIMEDOUT), Int(EHOSTUNREACH), Int(EHOSTDOWN), Int(ENETUNREACH), Int(ENETDOWN), Int(ECONNRESET),
    ]

    private static func mapTransport(domain: String, code: Int, message: String, server: String, operation: RemoteOperation) -> RemoteTerminalError {
        let detail = "\(domain) \(code): \(message)"
        let isURL = domain == NSURLErrorDomain || domain == (kCFErrorDomainCFNetwork as String)
        if (isURL && unreachableURLCodes.contains(code)) || (domain == NSPOSIXErrorDomain && unreachablePOSIXCodes.contains(code)) {
            return RemoteTerminalError(kind: .unreachable, category: .retryable, message: String(localized: "Can't reach \(server)."),
                                       remedy: .tryAgain, retry: .backoff, detail: detail)
        }
        let error = GatewayCallError.transport(domain: domain, code: code, message: message)
        if error.isDeviceRefused {
            return RemoteTerminalError(kind: .notPaired, category: .notPermitted,
                                       message: String(localized: "This Mac isn't paired with \(server)."), remedy: .openSettings, detail: detail)
        }
        if error.isIdentityFailure {
            if operation == .pair {
                return RemoteTerminalError(kind: .serverIdentity, category: .notPermitted,
                                           message: String(localized: "Batty couldn't make a secure connection to \(server): there's a problem with its certificate.",
                                                           comment: "Pairing: TLS failed before this Mac's key was sent (a server certificate problem)"),
                                           remedy: .tryAgain, detail: detail)
            }
            return RemoteTerminalError(kind: .serverIdentity, category: .notPermitted,
                                       message: String(localized: "Batty couldn't make a trusted connection to \(server). It may have a new key, or it may no longer have this Mac paired."),
                                       remedy: .openSettings, detail: detail)
        }
        if domain == BelfryPolicyClose.dataConnectionDomain, code == BelfryCloseCode.policy {
            return RemoteTerminalError(kind: .serverBusy, category: .retryable,
                                       message: String(localized: "\(server) isn't ready for a new connection from this Mac yet."),
                                       remedy: .tryAgain, retry: .backoff, detail: detail)
        }
        return RemoteTerminalError(kind: .connectionFailed, category: .retryable,
                                   message: String(localized: "Batty couldn't connect to \(server): \(message)."),
                                   remedy: .tryAgain, retry: .backoff, detail: detail)
    }
}
