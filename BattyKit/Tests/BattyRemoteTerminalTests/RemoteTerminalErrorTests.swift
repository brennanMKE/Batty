// RemoteTerminalErrorTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

nonisolated struct RemoteTerminalErrorTests {
    private func map(_ error: GatewayCallError, _ operation: RemoteOperation = .list, folder: String? = nil) -> RemoteTerminalError {
        RemoteTerminalError(error, operation: operation, serverName: "gordon", workingDirectory: folder)
    }

    private func http(_ status: Int, _ message: String, _ operation: RemoteOperation = .list) -> RemoteTerminalError {
        map(.belfry(.http(status: status, message: message)), operation)
    }

    @Test func transportCodesMapToUnreachable() {
        let url = [-1001, -1003, -1004, -1005, -1006, -1009, -1018, -1020].map { (NSURLErrorDomain, $0) }
        let posix = [ECONNREFUSED, ETIMEDOUT, EHOSTUNREACH, EHOSTDOWN, ENETUNREACH, ENETDOWN, ECONNRESET].map { (NSPOSIXErrorDomain, Int($0)) }
        for (domain, code) in url + posix {
            let error = map(.transport(domain: domain, code: code, message: "m"))
            #expect(error.kind == .unreachable, "\(domain) \(code)")
            #expect(error.category == .retryable)
            #expect(error.remedy == .tryAgain)
            #expect(error.retry == .backoff)
            #expect(error.message.contains("gordon"))
        }
    }

    @Test func tlsAndPinFailuresMapToServerIdentity() {
        let inputs = [-999, -1200, -1202, -1205, -1206].map { (NSURLErrorDomain, $0) } + [(NSOSStatusErrorDomain, -9808)]
        for (domain, code) in inputs {
            let error = map(.transport(domain: domain, code: code, message: "m"))
            #expect(error.kind == .serverIdentity, "\(domain) \(code)")
            #expect(error.category == .notPermitted)
            #expect(error.retry == RemoteRetryPolicy.none)
        }
    }

    @Test func aTLSFailureWhilePairingNamesTheCertificate() {
        let error = map(.transport(domain: NSURLErrorDomain, code: -1202, message: "untrusted"), .pair)
        #expect(error.kind == .serverIdentity)
        #expect(error.message == "Batty couldn't make a secure connection to gordon: there's a problem with its certificate.")
        #expect(error.remedy == .tryAgain)
    }

    @Test func aTLSFailureOutsidePairingKeepsTheKeyMessage() {
        let error = map(.transport(domain: NSURLErrorDomain, code: -1202, message: "untrusted"), .info)
        #expect(error.kind == .serverIdentity)
        #expect(error.message.contains("It may have a new key"))
        #expect(error.remedy == .openSettings)
    }

    @Test func otherTransportMapsToConnectionFailed() {
        let error = map(.transport(domain: NSURLErrorDomain, code: -1011, message: "bad server response"))
        #expect(error.kind == .connectionFailed)
        #expect(error.message.contains("bad server response"))
        #expect(error.detail == "\(NSURLErrorDomain) -1011: bad server response")
    }

    @Test func specialNotPermittedMessagesGetTheirOwnKinds() {
        let cant = http(409, "not permitted: the server can't identify this device")
        #expect(cant.kind == .cantIdentifyThisMac)
        #expect(cant.category == .serverProblem)
        #expect(cant.message == "gordon's Belfry can't identify this Mac yet.")
        let owner = http(409, "not permitted: the server's owner hasn't signed in on it")
        #expect(owner.kind == .ownerNotSignedIn)
        #expect(owner.category == .needsSignIn)
        #expect(http(409, "not permitted: this device is not paired").kind == .notPairedOnServer)
        #expect(http(409, "not permitted: this device may not create terminals", .terminate).kind == .cantCreate)
    }

    @Test func otherNotPermittedShowsBelfrysReason() {
        let error = http(409, "not permitted: this device may only observe")
        #expect(error.kind == .notPermitted)
        #expect(error.message.hasSuffix("this device may only observe."))
        #expect(error.detail == "not permitted: this device may only observe")
    }

    @Test func conflictOnForgetShowsBelfrysMessage() {
        let error = http(409, "terminal t1 is running", .forget)
        #expect(error.kind == .conflict)
        #expect(error.message.contains("terminal t1 is running"))
    }

    @Test func notFoundIsGoneAndNeverImpliesTheTerminalExists() {
        for operation in [RemoteOperation.list, .terminate, .create] {
            let error = http(404, "no terminal x", operation)
            #expect(error.kind == .gone)
            #expect(error.category == .gone)
            #expect(!error.message.lowercased().contains("permission"))
            #expect(!error.message.lowercased().contains("not permitted"))
        }
    }

    @Test func outputOperationMaps404ToGone() {
        #expect(RemoteOperation(.output(GatewayServerTarget(pin: "aa11"), id: "t1", lines: 40)) == .output)
        let error = http(404, "no terminal t1", .output)
        #expect(error.kind == .gone)
        #expect(error.category == .gone)
        #expect(!error.meansSuccess)
    }

    @Test func notFoundOnForgetMeansAlreadyForgotten() {
        #expect(http(404, "no terminal x", .forget).meansSuccess)
        #expect(!http(404, "no terminal x", .terminate).meansSuccess)
    }

    @Test func missingFolderNamesTheFolder() {
        let named = map(.belfry(.http(status: 400, message: "working directory not found")), .create, folder: "/srv/app")
        #expect(named.kind == .folderMissing)
        #expect(named.message == "/srv/app doesn't exist on gordon.")
        let unnamed = map(.belfry(.http(status: 400, message: "working directory not found")), .create)
        #expect(unnamed.message == "That folder doesn't exist on gordon.")
    }

    @Test func badRequestIsABattyBug() {
        let error = http(400, "invalid label", .create)
        #expect(error.kind == .invalidRequest)
        #expect(error.category == .battyBug)
    }

    @Test func pairingHTTPErrorsMapByOperation() {
        for text in ["pairing is not open on this server", "pairing was rejected on the server", "pairing was cancelled", "the pairing window closed"] {
            #expect(http(409, text, .pair).kind == .pairingRefused)
        }
        #expect(http(404, "no such pairing", .pair).kind == .pairingExpired)
        #expect(http(429, "too many pairing attempts; open pairing again on the server", .pair).kind == .tooManyPairingAttempts)
        #expect(http(500, "the server couldn't save the pairing", .pair).kind == .serverStoreFailed)
        #expect(http(409, "pairing was cancelled", .create).kind == .conflict)
        #expect(http(500, "the server couldn't save the pairing", .info).kind == .serverError)
    }

    @Test func accountKeysUnavailableIs503() {
        let error = http(503, "")
        #expect(error.kind == .signInUnavailable)
        #expect(error.category == .serverProblem)
        #expect(error.retry == .backoff)
    }

    @Test func serverErrorsAndUnknownStatuses() {
        for status in [500, 502, 418] {
            let error = http(status, "spawn failed")
            #expect(error.kind == .serverError)
            #expect(error.message.contains("HTTP \(status)"))
        }
    }

    @Test func unauthorizedAlwaysOffersSignIn() {
        let cases: [(GatewayAuthChallenge, RemoteErrorKind)] = [
            (GatewayAuthChallenge(error: nil, description: nil, maxAge: nil), .signInRequired),
            (GatewayAuthChallenge(error: "invalid_token", description: "expired", maxAge: nil), .signInRejected),
            (GatewayAuthChallenge(error: "insufficient_user_authentication", description: nil, maxAge: 600), .recentSignInRequired),
            (GatewayAuthChallenge(error: "something_new", description: nil, maxAge: nil), .signInRejected),
        ]
        for (challenge, kind) in cases {
            let mapped = map(.belfry(.unauthorized(challenge)), .create)
            #expect(mapped.kind == kind)
            #expect(mapped.category == .needsSignIn)
            #expect(mapped.remedy == .signIn)
            #expect(!mapped.message.contains("doesn't support"))
        }
        #expect(map(.belfry(.unauthorized(cases[0].0))).message == "Sign in to use gordon.")
        #expect(map(.belfry(.unauthorized(cases[1].0))).message == "gordon didn't accept your sign-in. Sign in again.")
        #expect(map(.belfry(.unauthorized(cases[2].0)), .create).message == "gordon needs a recent sign-in to create a terminal.")
        #expect(map(.belfry(.unauthorized(cases[2].0)), .terminate).message == "gordon needs a recent sign-in to do that.")
    }

    @Test func gatewaySignInRequiredMapsToSignInRemedy() {
        let mapped = map(.signInRequired(GatewaySignInNeeded(account: RemoteTerminalErrorFixtures.account, serverName: "gordon", recent: false, appUnavailable: false)))
        #expect(mapped.kind == .signInRequired)
        #expect(mapped.category == .needsSignIn)
        #expect(mapped.remedy == .signIn)
        #expect(mapped.message == "Sign in to use gordon.")
        let later = GatewaySignInNeeded(account: RemoteTerminalErrorFixtures.account, serverName: "gordon", recent: false, appUnavailable: false, accountUnreachable: true)
        let unavailable = map(.signInRequired(later))
        #expect(unavailable.kind == .signInUnavailable)
        #expect(unavailable.category == .retryable)
        #expect(unavailable.remedy == .tryAgain)
        #expect(RemoteStopReason.classify(.failed(.signInRequired(later))) == .retry)
        #expect(RemoteViewStatusText.strip(.interrupted(unavailable, lastUpdated: nil), server: "gordon") == unavailable.message)
        let away = map(.signInRequired(GatewaySignInNeeded(account: RemoteTerminalErrorFixtures.account, serverName: "gordon", recent: false, appUnavailable: true)))
        #expect(away.message == "Batty needs to be running to sign in to gordon.")
        #expect(away.remedy == .signIn)
    }

    @Test func gatewayRecentSignInRequiredMaps() {
        let needed = GatewaySignInNeeded(account: RemoteTerminalErrorFixtures.account, serverName: "gordon", recent: true, appUnavailable: false)
        let mapped = map(.signInRequired(needed), .create)
        #expect(mapped.kind == .recentSignInRequired)
        #expect(mapped.remedy == .signIn)
        #expect(mapped.message == "gordon needs a recent sign-in to create a terminal.")
    }

    @Test func dataSignInRequiredDisconnectMaps() {
        let needed = GatewaySignInNeeded(account: RemoteTerminalErrorFixtures.account, serverName: "gordon", recent: false, appUnavailable: false)
        let mapped = RemoteTerminalError(dataEnded: .disconnected(.signInRequired(needed)), serverName: "gordon")
        #expect(mapped.kind == .signInRequired)
        #expect(mapped.category == .needsSignIn)
        #expect(mapped.remedy == .signIn)
    }

    @Test func protocolMismatchShowsBothRanges() {
        let error = map(.belfry(.protocolMismatch(serverMin: 2, serverMax: 3)))
        #expect(error.kind == .protocolMismatch)
        #expect(error.message.contains("2–3"))
        #expect(error.message.contains("\(BelfryProtocolVersion.supported.upperBound)"))
    }

    @Test func invalidResponseIsAServerProblem() {
        let error = map(.belfry(.invalidResponse))
        #expect(error.kind == .invalidResponse)
        #expect(error.category == .serverProblem)
    }

    @Test func limitRefusalsMapToLimitReached() {
        let scopes: [(LimitScope, RemoteErrorKind)] = [(.device, .terminalLimit), (.agent, .agentTerminalLimit), (.server, .serverTerminalLimit)]
        for (scope, kind) in scopes {
            let refusal = BelfryLimitRefusal.terminalLimit(limit: 4, active: 4, scope: scope, usage: RemoteTerminalErrorFixtures.usage)
            let error = map(.belfry(.limit(refusal)), .create)
            #expect(error.kind == kind)
            #expect(error.category == .limitReached)
            #expect(error.message.contains("4"))
            #expect(error.usage == RemoteTerminalErrorFixtures.usage)
            #expect(error.detail == refusal.description)
        }
        let rate = map(.belfry(.limit(.rateLimited(retryAfterSeconds: 7, usage: RemoteTerminalErrorFixtures.usage))), .create)
        #expect(rate.kind == .rateLimited)
        #expect(rate.retry == .notBefore(seconds: 7))
        #expect(rate.message.contains("7 seconds"))
        #expect(rate.usage == RemoteTerminalErrorFixtures.usage)
        let full = map(.belfry(.limit(.atCapacity)), .create)
        #expect(full.kind == .atCapacity)
        #expect(full.retry == .backoff)
    }

    @Test func nameErrorsNameTheServerNameAndMapOperations() {
        let taken = map(.nameTaken(name: "gordon"), .rename)
        #expect(taken.message == "Another server is already called gordon.")
        #expect(taken.detail == "gordon")
        #expect(map(.invalidName(name: "Gor don"), .rename).detail == "Gor don")
        #expect(RemoteOperation(.rename(pin: "aa", shortName: "x")) == .rename)
        #expect(RemoteOperation(.remove(pin: "aa")) == .remove)
        let start = GatewayPairStart(address: GatewayServerAddress(kind: .manual, host: "localhost", port: 7632), deviceName: "Mac")
        #expect(RemoteOperation(.pairStart(start)) == .pair)
        #expect(RemoteOperation(.pairCancel(handle: "h")) == .pair)
    }

    @Test func pairingErrorsMap() {
        #expect(map(.pairing(.serverKeyMismatch), .pair).kind == .pairingKeyMismatch)
        let bound = map(.pairing(.boundToAccount), .pair)
        #expect(bound.kind == .pairingBoundServer)
        #expect(bound.remedy == .none)
    }

    @Test func pinPairingErrorsMapToKindsAndMessages() {
        let cases: [(GatewayPairingError, RemoteErrorKind, RemoteErrorCategory, String)] = [
            (.wrongPIN(triesLeft: 2), .pairingWrongPIN, .notPermitted, "That PIN didn't match. 2 tries left."),
            (.wrongPIN(triesLeft: 1), .pairingWrongPIN, .notPermitted, "That PIN didn't match. 1 try left."),
            (.newPIN, .pairingNewPIN, .notPermitted, "Too many tries. A new PIN is showing on gordon."),
            (.windowClosed, .pairingExpired, .gone, "Pairing timed out. Open pairing on the server and try again."),
            (.notOpen, .pairingNotOpen, .notPermitted,
             "Pairing isn't open on gordon. Run belfry pair there, or choose Pair a Device… in Belfry's menu, then try again."),
            (.busy, .pairingBusy, .limitReached, "Another device is pairing with gordon. Try again when it's done."),
            (.rateLimited, .tooManyPairingAttempts, .limitReached, "Too many pairing attempts. Open pairing again on gordon."),
            (.serverStoreFailed, .serverStoreFailed, .serverProblem, "gordon couldn't save the pairing, so nothing was paired. Try again."),
            (.serverConfirmationFailed, .pairingConfirmationFailed, .notPermitted,
             "gordon couldn't prove it knows the PIN, so something between this Mac and the server may be intercepting the connection. Nothing was paired."),
            (.serverTooOld, .pairingServerTooOld, .serverProblem, "This server is too old to pair; update Belfry."),
            (.serverKeyMismatch, .pairingKeyMismatch, .notPermitted,
             "The server at this address isn't the one that offered to pair, so something between this Mac and the server may be intercepting the connection. Nothing was paired."),
        ]
        for (input, kind, category, message) in cases {
            let error = map(.pairing(input), .pair)
            #expect(error.kind == kind)
            #expect(error.category == category)
            #expect(error.message == message)
        }
        #expect(map(.pairing(.serverKeyMismatch), .pair).retry == .none)
        #expect(map(.pairing(.serverConfirmationFailed), .pair).retry == .none)
        #expect(RemoteOperation(.pairSubmitPIN(handle: "h", pin: "0420", shortName: nil)) == .pair)
    }

    @Test func newPairingKindRawValuesAreStable() {
        #expect(RemoteErrorKind.pairingWrongPIN.rawValue == "pairing-wrong-pin")
        #expect(RemoteErrorKind.pairingNewPIN.rawValue == "pairing-new-pin")
        #expect(RemoteErrorKind.pairingNotOpen.rawValue == "pairing-not-open")
        #expect(RemoteErrorKind.pairingBusy.rawValue == "pairing-busy")
        #expect(RemoteErrorKind.pairingConfirmationFailed.rawValue == "pairing-confirmation-failed")
        #expect(RemoteErrorKind.pairingServerTooOld.rawValue == "pairing-server-too-old")
    }

    @Test func gatewaySideErrorsMap() {
        let cases: [(GatewayCallError, RemoteErrorKind, RemoteErrorCategory)] = [
            (.keyUnavailable(reason: "locked"), .keyUnavailable, .localProblem),
            (.storeUnreadable(reason: "r"), .storeUnreadable, .localProblem),
            (.storeUnwritable(reason: "w"), .storeUnwritable, .localProblem),
            (.notPaired(pin: "aa"), .notPaired, .notPermitted),
            (.noAddress(pin: "aa"), .noAddress, .localProblem),
            (.nameTaken(name: "gordon"), .nameTaken, .localProblem),
            (.invalidName(name: "Gor don"), .invalidName, .localProblem),
            (.responseTooLarge(bytes: 9_000_000), .responseTooLarge, .serverProblem),
            (.gatewayUnavailable(reason: "closed"), .gatewayUnavailable, .retryable),
            (.other("cancelled"), .cancelled, .retryable),
            (.other("x"), .internal, .battyBug),
        ]
        for (input, kind, category) in cases {
            let error = map(input)
            #expect(error.kind == kind)
            #expect(error.category == category)
        }
    }

    static var everyRowInput: [(GatewayCallError, RemoteOperation)] {
        let t: (Int, String, RemoteOperation) -> (GatewayCallError, RemoteOperation) = { (.belfry(.http(status: $0, message: $1)), $2) }
        return [
            (.transport(domain: NSURLErrorDomain, code: -1004, message: ""), .list),
            (.transport(domain: NSURLErrorDomain, code: -999, message: ""), .list),
            (.transport(domain: NSURLErrorDomain, code: -1011, message: ""), .list),
            t(409, "not permitted: the server can't identify this device", .list),
            t(409, "not permitted: the server's owner hasn't signed in on it", .list),
            t(409, "not permitted: this device is not paired", .list),
            t(409, "not permitted: this device may not create terminals", .create),
            t(409, "not permitted: this device may only observe", .list),
            t(409, "terminal t is running", .forget),
            t(409, "pairing was cancelled", .pair),
            t(404, "no terminal t", .forget),
            t(404, "no such pairing", .pair),
            t(404, "no terminal t", .terminate),
            t(400, "working directory not found", .create),
            t(400, "bad", .create),
            t(429, "too many", .pair),
            t(500, "the server couldn't save the pairing", .pair),
            t(503, "", .list),
            t(500, "boom", .list),
            (.belfry(.invalidResponse), .list),
            (.belfry(.protocolMismatch(serverMin: 2, serverMax: 2)), .list),
            (.belfry(.unauthorized(GatewayAuthChallenge(error: nil, description: nil, maxAge: nil))), .list),
            (.belfry(.unauthorized(GatewayAuthChallenge(error: "invalid_token", description: nil, maxAge: nil))), .list),
            (.belfry(.unauthorized(GatewayAuthChallenge(error: "insufficient_user_authentication", description: nil, maxAge: 1))), .list),
            (.belfry(.limit(.terminalLimit(limit: 1, active: 1, scope: .device, usage: RemoteTerminalErrorFixtures.usage))), .create),
            (.belfry(.limit(.terminalLimit(limit: 1, active: 1, scope: .agent, usage: RemoteTerminalErrorFixtures.usage))), .create),
            (.belfry(.limit(.terminalLimit(limit: 1, active: 1, scope: .server, usage: RemoteTerminalErrorFixtures.usage))), .create),
            (.belfry(.limit(.rateLimited(retryAfterSeconds: 1, usage: RemoteTerminalErrorFixtures.usage))), .create),
            (.belfry(.limit(.atCapacity)), .create),
            (.pairing(.serverKeyMismatch), .pair),
            (.pairing(.boundToAccount), .pair),
            (.pairing(.wrongPIN(triesLeft: 2)), .pair),
            (.pairing(.newPIN), .pair),
            (.pairing(.notOpen), .pair),
            (.pairing(.busy), .pair),
            (.pairing(.serverConfirmationFailed), .pair),
            (.pairing(.serverTooOld), .pair),
            (.keyUnavailable(reason: ""), .list),
            (.storeUnreadable(reason: ""), .list),
            (.storeUnwritable(reason: ""), .list),
            (.notPaired(pin: ""), .list),
            (.noAddress(pin: ""), .list),
            (.nameTaken(name: ""), .rename),
            (.invalidName(name: ""), .rename),
            (.responseTooLarge(bytes: 1), .list),
            (.gatewayUnavailable(reason: ""), .list),
            (.dataRequestFailed(DataError(code: .unknownService)), .data),
            (.dataRequestFailed(DataError(code: .timedOut)), .data),
            (.transport(domain: NSURLErrorDomain, code: -1001, message: ""), .runStart),
            (.transport(domain: BelfryPolicyClose.dataConnectionDomain, code: BelfryCloseCode.policy, message: "x"), .data),
            (.other("cancelled"), .list),
            (.other("x"), .list),
        ]
    }

    @Test func everyKindIsReachable() {
        let kinds = Self.everyRowInput.map { map($0.0, $0.1).kind }
        #expect(Set(kinds) == Set(RemoteErrorKind.allCases))
        #expect(kinds.count == RemoteErrorKind.allCases.count)
    }

    @Test func dataRefusalKeepsTheServerMessage() {
        let refused = RemoteTerminalError(dataEnded: .refused(DataError(code: .badParams, message: "log: Bad predicate (x)")), serverName: "cameron")
        #expect(refused.serverMessage == "log: Bad predicate (x)")
        #expect(refused.kind == .invalidRequest)
        #expect(refused.serverReason == nil)
        #expect(refused.serverCode == DataErrorCode.badParams.rawValue)
        let request = RemoteTerminalError(.dataRequestFailed(DataError(code: .limit, message: "at most 2", reason: DataErrorReason.perDevice)),
                                          operation: .data, serverName: "cameron")
        #expect(request.serverMessage == "at most 2")
        #expect(request.serverReason == DataErrorReason.perDevice)
        #expect(request.serverCode == DataErrorCode.limit.rawValue)
        let limit = RemoteTerminalError(dataEnded: .refused(DataError(code: .limit, reason: DataErrorReason.perHost)), serverName: "cameron")
        #expect(limit.serverReason == DataErrorReason.perHost)
        #expect(RemoteTerminalError(dataEnded: .refused(DataError(code: .badParams)), serverName: "cameron").serverMessage == nil)
    }

    @Test func noLimitTextPromisesAnotherTry() {
        let tooMany = "This Mac has too many views of gordon open. Close one, then open this one again."
        let other = "gordon can't take this request right now."
        let rows: [(String?, String)] = [
            (DataErrorReason.operationBudget, "Batty asked gordon for too much at once. Try again in a moment."),
            (DataErrorReason.perDevice, tooMany), (DataErrorReason.perConnectionSubscriptions, tooMany),
            (DataErrorReason.perHost, "gordon can't run more of these views at once. Open this one again later."),
            (DataErrorReason.perConnectionRequests, other), (DataErrorReason.readsBusy, other), (DataErrorReason.showBusy, other),
            (DataErrorReason.showTooLarge, other), ("something new", other), (nil, other),
        ]
        for (reason, message) in rows {
            let error = map(.dataRequestFailed(DataError(code: .limit, message: "m", reason: reason)), .data)
            #expect(error.message == message, "\(reason ?? "no reason")")
            #expect(error.kind == .rateLimited)
            #expect(error.category == .limitReached)
        }
    }

    @Test func dataEndedKeepsTheServerMessage() {
        let ended = RemoteTerminalError(dataEnded: .ended(DataEnded(reason: .failed, message: "log exited with status 1")), serverName: "cameron")
        #expect(ended.serverMessage == "log exited with status 1")
        #expect(ended.kind == .serverError)
        #expect(ended.detail == "failed: log exited with status 1")
        #expect(ended.serverCode == DataEndReason.failed.rawValue)
        let removed = RemoteTerminalError(dataEnded: .ended(DataEnded(reason: .permissionRemoved)), serverName: "cameron")
        #expect(removed.serverCode == DataEndReason.permissionRemoved.rawValue)
    }

    @Test func disconnectHasNoServerCode() {
        let policy = RemoteTerminalError(dataEnded: .disconnected(.policy(reason: "not paired")), serverName: "cameron")
        #expect(policy.kind == .notPermitted)
        #expect(policy.serverCode == nil)
        #expect(policy.serverMessage == nil)
    }

    /// The server refused this Mac's certificate (#1290).
    @Test(arguments: [URLError.Code.networkConnectionLost, .secureConnectionFailed, .clientCertificateRejected])
    func aRefusedDeviceReadsAsNotPaired(_ code: URLError.Code) {
        for operation in [RemoteOperation.info, .list, .create, .data] {
            let error = RemoteTerminalError(GatewayCallCodingFixtures.deviceRefused(code), operation: operation, serverName: "gordon")
            #expect(error.kind == .notPaired)
            #expect(error.message == "This Mac isn't paired with gordon.")
            #expect(error.remedy == .openSettings)
        }
        #expect(RemoteTerminalError(GatewayCallError(URLError(.networkConnectionLost)), operation: .info, serverName: "gordon").kind == .unreachable)
    }

    @Test func aViewOfARefusingServerSaysNotPaired() {
        let error = RemoteTerminalError(GatewayCallCodingFixtures.deviceRefused(), operation: .data, serverName: "gordon")
        let updated = Date(timeIntervalSince1970: 1_800_000_000)
        let style = Date.FormatStyle(date: .omitted, time: .shortened)
        #expect(RemoteViewStatusText.strip(.interrupted(error, lastUpdated: nil), server: "gordon") == "This Mac isn't paired with gordon.")
        #expect(RemoteViewStatusText.strip(.interrupted(error, lastUpdated: updated), server: "gordon", timeStyle: style)
            == "This Mac isn't paired with gordon. Updated \(updated.formatted(style)).")
    }

    /// As a Tab on that server says it.
    @Test(arguments: ["device unpaired", "this device is not paired"])
    func aViewOfAServerThatUnpairedThisMacSaysSo(_ reason: String) {
        let error = RemoteTerminalError(dataEnded: .disconnected(.policy(reason: reason)), serverName: "gordon")
        #expect(error.kind == .notPaired)
        #expect(error.message == RemoteTerminalError(.notPaired(pin: "aa"), operation: .data, serverName: "gordon").message)
        #expect(error.remedy == .openSettings)
    }

    @Test func needsPermissionOnServerAsksForPermissionOnTheServer() {
        let request = RemoteTerminalError(.dataRequestFailed(DataError(code: .needsPermissionOnServer, message: "m")),
                                          operation: .data, serverName: "cameron")
        let ended = RemoteTerminalError(dataEnded: .refused(DataError(code: .needsPermissionOnServer)), serverName: "cameron")
        for error in [request, ended] {
            #expect(error.kind == .notPermitted)
            #expect(error.category == .notPermitted)
            #expect(error.message == RemoteViewStatusText.needsPermission(server: "cameron"))
            #expect(error.detail?.contains("needsPermissionOnServer") == true)
        }
        let other = RemoteTerminalError(.dataRequestFailed(DataError(code: .other("somethingElse"))), operation: .data, serverName: "cameron")
        #expect(other.kind == .serverError)
    }

    @Test func dataTimedOutHasItsOwnKind() {
        let error = RemoteTerminalError(.dataRequestFailed(DataError(code: .timedOut, message: "m")), operation: .data, serverName: "cameron")
        #expect(error.kind == .timedOut)
        #expect(error.category == .serverProblem)
        #expect(error.remedy == .tryAgain)
        #expect(error.message == "cameron didn't answer in time.")
        #expect(error.detail == "timedOut: m")
    }

    @Test func kindRawValuesAreStable() {
        #expect(RemoteErrorKind.allCases.map(\.rawValue) == [
            "unreachable", "server-identity", "connection-failed", "server-busy", "cant-identify-this-mac", "owner-not-signed-in",
            "not-paired-on-server", "cant-create", "not-permitted", "conflict", "pairing-refused", "already-forgotten",
            "pairing-expired", "gone", "folder-missing", "invalid-request", "too-many-pairing-attempts", "server-store-failed",
            "sign-in-unavailable", "server-error", "invalid-response", "protocol-mismatch", "sign-in-required", "sign-in-rejected",
            "recent-sign-in-required", "terminal-limit", "agent-terminal-limit", "server-terminal-limit", "rate-limited",
            "at-capacity", "pairing-key-mismatch", "pairing-bound-server",
            "pairing-wrong-pin", "pairing-new-pin", "pairing-not-open", "pairing-busy", "pairing-confirmation-failed",
            "pairing-server-too-old", "key-unavailable",
            "store-unreadable", "store-unwritable", "not-paired", "no-address", "name-taken", "invalid-name", "response-too-large", "gateway-unavailable",
            "unsupported-service", "timed-out", "unanswered", "cancelled", "internal",
        ])
    }

    @Test func retryPolicyEarliestRetry() {
        let failedAt = Date(timeIntervalSince1970: 1_000)
        #expect(RemoteRetryPolicy.none.earliestRetry(failedAt: failedAt) == nil)
        #expect(RemoteRetryPolicy.backoff.earliestRetry(failedAt: failedAt) == failedAt)
        let limited = RemoteRetryPolicy.notBefore(seconds: 7)
        #expect(limited.earliestRetry(failedAt: failedAt) == failedAt.addingTimeInterval(7))
        #expect(!limited.allowsRetry(at: failedAt.addingTimeInterval(6.9), failedAt: failedAt))
        #expect(limited.allowsRetry(at: failedAt.addingTimeInterval(7), failedAt: failedAt))
        #expect(!RemoteRetryPolicy.none.allowsRetry(at: failedAt.addingTimeInterval(1_000), failedAt: failedAt))
    }

    @Test func retryAfterIsClamped() {
        #expect(RemoteRetryPolicy.rateLimit(retryAfter: -5) == .notBefore(seconds: 0))
        #expect(RemoteRetryPolicy.rateLimit(retryAfter: 100_000) == .notBefore(seconds: 3600))
        #expect(map(.belfry(.limit(.rateLimited(retryAfterSeconds: 100_000, usage: RemoteTerminalErrorFixtures.usage)))).retry == .notBefore(seconds: 3600))
    }

    @Test func backoffDelayGrowsAndCaps() {
        #expect((0...7).map(RemoteRetryPolicy.backoffDelay(attempt:)) == [1, 2, 4, 8, 16, 30, 30, 30])
    }
}

extension RemoteTerminalErrorTests {
    static let localHint = RemoteLocalNetworkHint(host: "brennan-mac-mini-m4.local", suggestsTailscale: false)

    @Test func unreachableExplainsALocalOnlyAddress() {
        let plain = RemoteTerminalError(.transport(domain: NSURLErrorDomain, code: -1004, message: "refused"), operation: .info, serverName: "cameron")
        let explained = plain.explaining(Self.localHint, serverName: "cameron")
        #expect(explained.message == "Can't reach cameron. Its address, brennan-mac-mini-m4.local, works only on the same local network.")
        #expect(explained.kind == plain.kind)
        #expect(explained.category == plain.category)
        #expect(explained.remedy == plain.remedy)
        #expect(explained.retry == plain.retry)
        #expect(explained.detail == plain.detail)
    }

    @Test func unreachablePOSIXErrorIsExplainedToo() {
        let explained = map(.transport(domain: NSPOSIXErrorDomain, code: Int(ECONNRESET), message: "")).explaining(Self.localHint, serverName: "gordon")
        #expect(explained.message == "Can't reach gordon. Its address, brennan-mac-mini-m4.local, works only on the same local network.")
    }

    @Test func explainingLeavesOtherKindsUnchanged() {
        let identity = map(.transport(domain: NSURLErrorDomain, code: -1202, message: ""))
        #expect(identity.kind == .serverIdentity)
        #expect(identity.explaining(Self.localHint, serverName: "gordon") == identity)
        let notPaired = map(.notPaired(pin: "aa"))
        #expect(notPaired.kind == .notPaired)
        #expect(notPaired.explaining(Self.localHint, serverName: "gordon") == notPaired)
    }

    @Test func aReasonWithAFullStopIsNotDoubled() {
        #expect(map(.gatewayUnavailable(reason: "The helper is gone.")).message == "Batty's background helper isn't available: The helper is gone.")
        #expect(map(.gatewayUnavailable(reason: "The helper is gone.")).detail == "The helper is gone.")
        #expect(map(.keyUnavailable(reason: "Locked.")).message == "This Mac's key couldn't be read: Locked.")
        #expect(map(.storeUnreadable(reason: "Bad.")).message == "Batty couldn't read its list of paired servers: Bad.")
        #expect(map(.storeUnwritable(reason: "Full")).message == "Batty couldn't save its list of paired servers: Full.")
    }

    @Test func explainingWithoutAHintKeepsCantReach() {
        let plain = map(.transport(domain: NSURLErrorDomain, code: -1004, message: ""))
        #expect(plain.explaining(nil, serverName: "gordon") == plain)
        #expect(plain.message == "Can't reach gordon.")
    }
}
