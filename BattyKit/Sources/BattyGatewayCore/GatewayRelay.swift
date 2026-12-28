// GatewayRelay.swift

import BattyXPCCore
import BelfryClient
import BelfryIdentity
import BelfryProtocol
import Foundation
import GatewayProtocol
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "GatewayRelay")

/// Runs one app call against a paired server. It tries the server's recorded
/// addresses (the one that worked last first), then any Bonjour or tailnet
/// address discovery has seen for its pin. How it moves on to the next address
/// depends on the call (`fallback(for:)`). A read doesn't wait for a silent
/// address, which can take a minute to fail: the next one is asked as well after
/// `headStart`. Everything else goes to one address at a time, and first to one
/// that is known to answer (`locate`). `create`, `terminate`, `forget` and the run
/// calls that start or end something move on only after an error that proves the
/// request never reached the server, so a timeout or a lost connection can't run
/// them twice. Any answer from the
/// server, a `409 not permitted` among them, ends the call and is returned once.
///
/// Logs carry the call kind, pin prefix, host and status only: never labels,
/// request bodies, secrets or terminal output.
public nonisolated struct GatewayRelay: Sendable {
    public let identity: DeviceIdentity
    public let store: PairedServerStore
    public let makeClient: BelfryClientFactory
    public let now: @Sendable () -> Date
    /// Addresses discovery sees for a pin now, tried after the recorded ones.
    public let liveAddresses: @Sendable (KeyPin) -> [GatewayServerAddress]
    /// Tokens for servers bound to an account; nil sends every request without one.
    public let broker: GatewayTokenBroker?
    /// Shared by every relay of a gateway, or the search in `locate` runs each time.
    public let reachability: GatewayReachability

    /// How long an address may take to answer a read before the next one is asked too.
    static let headStart: Duration = .seconds(1)
    /// How long `locate` looks for an address that answers.
    static let searchBound: Duration = .seconds(15)
    /// How long a server that seems to refuse this Mac is left alone before it is asked again. Long
    /// enough for the link or a restart that dropped the first connection to be over, short enough
    /// that the answer is still quick for `GatewayLiveness`.
    static let confirmPause: Duration = .seconds(3)
    /// How long that second question may take.
    static let confirmBound: Duration = .seconds(5)

    public init(identity: DeviceIdentity, store: PairedServerStore, makeClient: @escaping BelfryClientFactory, reachability: GatewayReachability, now: @escaping @Sendable () -> Date = Date.init,
                liveAddresses: @escaping @Sendable (KeyPin) -> [GatewayServerAddress] = { _ in [] }, broker: GatewayTokenBroker? = nil) {
        self.identity = identity
        self.store = store
        self.makeClient = makeClient
        self.reachability = reachability
        self.now = now
        self.liveAddresses = liveAddresses
        self.broker = broker
    }

    /// The token provider for a server whose stored details name an account; nil for one that
    /// isn't bound, or whose details were never learned.
    public func tokenProvider(pin: KeyPin) -> BelfryTokenProvider? {
        guard let broker, let server = store.server(pinHex: pin.hex), let account = server.details?.account else { return nil }
        return broker.provider(account: account, serverName: server.shortName ?? server.name)
    }

    private func client(_ baseURL: URL, _ pin: KeyPin) -> any BelfryServerCalling {
        makeClient(baseURL, pin, identity, tokenProvider(pin: pin))
    }

    /// A resolved paired server: the client to reach it and what to log and
    /// record about it.
    public struct Resolved: Sendable {
        public var client: any BelfryServerCalling
        public var pin: KeyPin
        public var address: GatewayServerAddress
    }

    /// Shared by calls and streams.
    public func resolve(_ target: GatewayServerTarget) -> Result<Resolved, GatewayCallError> {
        addresses(for: target).flatMap { pin, list in resolved(pin: pin, address: list[0]) }
    }

    func resolved(pin: KeyPin, address: GatewayServerAddress) -> Result<Resolved, GatewayCallError> {
        guard let baseURL = address.baseURL else { return .failure(.noAddress(pin: pin.hex)) }
        return .success(Resolved(client: client(baseURL, pin), pin: pin, address: address))
    }

    /// The recorded addresses, then live ones not already among them, but
    /// first the one that answered a moment ago. A target with its own address
    /// gets that address only. Those in `last` go to the end, in that order.
    func addresses(for target: GatewayServerTarget, last: [GatewayServerAddress] = []) -> Result<(pin: KeyPin, addresses: [GatewayServerAddress]), GatewayCallError> {
        store.candidates(target).map { pin, recorded in
            guard target.address == nil else { return (pin, recorded) }
            var list = recorded
            for address in liveAddresses(pin) where !list.contains(address) { list.append(address) }
            if let recent = reachability.recent(pin: pin), let index = list.firstIndex(of: recent) {
                list.insert(list.remove(at: index), at: 0)
            }
            let late = last.filter(list.contains)
            return (pin, list.filter { !late.contains($0) } + late)
        }
    }

    /// Whether `locate` has to ask the server before it can say where to go.
    func needsSearch(_ target: GatewayServerTarget, last: [GatewayServerAddress] = []) -> Bool {
        guard case .success(let (pin, addresses)) = addresses(for: target, last: last) else { return false }
        return needsSearch(pin: pin, addresses: addresses)
    }

    private func needsSearch(pin: KeyPin, addresses: [GatewayServerAddress]) -> Bool {
        addresses.count > 1 && reachability.recent(pin: pin) != addresses[0]
    }

    /// Like `addresses(for:)`, with an address that answers first, for what is sent to one address
    /// at a time: there, a silent address would cost a minute. Asks for the server's `info`, which
    /// changes nothing on it. A failure means that no address answered.
    func locate(_ target: GatewayServerTarget, last: [GatewayServerAddress] = []) async -> Result<(pin: KeyPin, addresses: [GatewayServerAddress]), GatewayCallError> {
        let pin: KeyPin
        var list: [GatewayServerAddress]
        switch addresses(for: target, last: last) {
        case .failure(let error): return .failure(error)
        case .success(let value): (pin, list) = value
        }
        guard needsSearch(pin: pin, addresses: list) else { return .success((pin, list)) }
        switch await race(.info(target), pin: pin, addresses: list, bound: Self.searchBound) {
        case .failure(let error):
            logger.notice("\(String(pin.hex.prefix(8)), privacy: .public): no address answered: \(Self.summary(error), privacy: .public)")
            return .failure(error)
        case .success(let (index, _)):
            // The app gave up during the search, so what it asked for must not go out any more.
            guard !Task.isCancelled else { return .failure(.other("cancelled")) }
            list.insert(list.remove(at: index), at: 0)
            return .success((pin, list))
        }
    }

    /// Whether the server answers on a new connection, at any of its addresses, within
    /// `searchBound`. A refusal is an answer, also one of this Mac's certificate: only the right
    /// key gets that far.
    func answers(_ target: GatewayServerTarget) async -> Bool {
        guard case .success(let (pin, list)) = addresses(for: target) else { return false }
        let found = await race(.info(target), pin: pin, addresses: list, bound: Self.searchBound, endsAtRefusal: true)
        guard !Task.isCancelled else { return false }
        return switch found {
        case .success((_, .success)), .success((_, .failure(.belfry))): true
        case .success((_, .failure(let error))), .failure(let error): error.isDeviceRefused
        }
    }

    /// When a failed attempt may be repeated at the next address.
    enum Fallback: Equatable {
        /// A read: asking several addresses at once is harmless.
        case sideBySide
        /// Sets a value: repeating it at another address is harmless, but only one after the
        /// other, or a late copy could undo a newer change.
        case afterAnyTransportError
        /// Changes the server: repeat it only if the first attempt can't have
        /// reached the server, or a timeout after the server acted would run
        /// it twice (a second terminal, or a 404 for a terminate that worked).
        case onlyIfNothingWasSent
        /// Not sent to a server by `attempt(_:pin:address:)`.
        case notRelayed
    }

    /// No `default:`, so a new call has to choose.
    static func fallback(for call: GatewayCall) -> Fallback {
        switch call {
        case .info, .device, .terminals, .terminalStatuses, .output, .rawOutput, .runs, .run:
            .sideBySide
        // An arrangement has a `writeId`: the server answers a second copy with the first's result.
        case .updateDescription, .updateTags, .runAddMembers, .runPutArrangement:
            .afterAnyTransportError
        // A second start finds the live run, but an older Belfry starts everything again if the first
        // run has ended by then. The app repeats a start whose `requestID` the server is sure to know.
        case .create, .terminate, .forget, .runStart, .runEnd, .runRestartSlot, .runRemoveSlot:
            .onlyIfNothingWasSent
        case .servers, .rename, .remove, .setDefault, .pairStart, .pairSubmitPIN, .pairCancel, .dataRequest, .networkChanged,
             .discoveryStart, .discoveryStop, .tailnetCandidates, .signOut, .streamFlush:
            .notRelayed
        }
    }

    /// Another address may answer `call` after `error`.
    static func triesNextAddress(after error: GatewayCallError, for call: GatewayCall) -> Bool {
        guard case .transport(let domain, _, _) = error, domain != GatewayCallError.belfryStreamDomain else { return false }
        switch fallback(for: call) {
        case .sideBySide, .afterAnyTransportError: return true
        case .onlyIfNothingWasSent: return error.provesNothingWasSent
        case .notRelayed: return false
        }
    }

    /// What the app hears when every address failed, `failures` being in the order of the
    /// addresses: the last one, but an identity error only if all of them gave one. Otherwise
    /// another device may have the server's old address, while the server itself is off. A refused
    /// device comes first: only the server itself, with the right key, can say that.
    static func reported(_ failures: [GatewayCallError]) -> GatewayCallError {
        failures.last(where: \.isDeviceRefused) ?? failures.last { !$0.isIdentityFailure } ?? failures[failures.count - 1]
    }

    /// The same when time ran out with addresses still silent.
    static func reportedAtBound(_ failures: [GatewayCallError]) -> GatewayCallError {
        failures.last(where: \.isDeviceRefused) ?? GatewayCallError(URLError(.timedOut))
    }

    public func perform(_ call: GatewayCall) async -> GatewayResult {
        switch call {
        case .rename(let pinHex, let name):
            return storeOnly(call, pinHex) { () throws(GatewayCallError) in try store.rename(pin: KeyPin(hex: pinHex), to: name) }
        case .remove(let pinHex):
            return storeOnly(call, pinHex) { () throws(GatewayCallError) in
                let pin = KeyPin(hex: pinHex)
                guard store.server(pin: pin) != nil else { throw .notPaired(pin: pin.hex) }
                try store.remove(pin: pin)
            }
        case .setDefault(let pinHex):
            return storeOnly(call, pinHex ?? "") { () throws(GatewayCallError) in try store.setDefault(pin: pinHex.map { KeyPin(hex: $0) }) }
        case .pairStart, .pairSubmitPIN, .pairCancel:
            return .failure(.other("pairing calls are handled by GatewayPairings"))
        case .dataRequest, .networkChanged:
            return .failure(.other("data requests and network changes are handled by the data hub"))
        case .discoveryStart, .discoveryStop, .tailnetCandidates:
            return .failure(.other("discovery calls are handled by the gateway service"))
        case .signOut:
            return .failure(.other("sign-out is handled by the gateway service"))
        case .streamFlush:
            return .failure(.other("streams are handled by the gateway service"))
        default:
            break
        }
        guard let target = call.target else { return .success(.servers(store.servers())) }
        guard call.fitsItsPath else {
            logger.error("\(call.kind, privacy: .public) not sent: it doesn't fit its path")
            return .failure(.runRefused(RunRefusal(error: "not a Project id or slot", code: BelfryErrorCode.invalidRequest)))
        }
        let reads = Self.fallback(for: call) == .sideBySide
        let pin: KeyPin
        let addresses: [GatewayServerAddress]
        switch reads ? self.addresses(for: target) : await locate(target) {
        case .failure(let error):
            logger.notice("\(call.kind, privacy: .public) not sent: \(String(describing: error), privacy: .public)")
            // Only `info` went out, so a search that timed out must not read as a lost answer.
            if !reads, call.isRunCall, case .transport = error, !error.provesNothingWasSent, !error.isDeviceRefused { return .failure(GatewayCallError(URLError(.cannotConnectToHost))) }
            return .failure(error)
        case .success(let value):
            (pin, addresses) = value
        }
        if reads, addresses.count > 1 {
            switch await race(call, pin: pin, addresses: addresses) {
            case .success(let (_, result)): return result
            case .failure(let error): return .failure(error)
            }
        }
        var failures: [GatewayCallError] = []
        for (index, address) in addresses.enumerated() {
            let result = await attempt(call, pin: pin, address: address)
            settle(result, pin: pin, address: address)
            guard case .failure(let error) = result, Self.triesNextAddress(after: error, for: call), !Task.isCancelled else { return result }
            failures.append(error)
            guard index < addresses.count - 1 else { return .failure(Self.reported(failures)) }
            logger.notice("\(call.kind, privacy: .public) \(String(pin.hex.prefix(8)), privacy: .public) at \(address.host, privacy: .public) failed: transport, trying next")
        }
        return .failure(.noAddress(pin: pin.hex))
    }

    private enum RaceEvent: Sendable {
        case finished(Int, GatewayResult)
        case headStartOver(Int)
        case boundReached
    }

    /// Asks the first address, and the next one whenever the newest attempt failed or has had its
    /// `headStart`. The first answer wins, a refusal from the server included, and the other
    /// attempts are cancelled; only the winner is recorded. Fails when no address answered, or
    /// none did within `bound`. With `endsAtRefusal` a refused device is enough too, instead of
    /// waiting for an address that may never say anything.
    private func race(_ call: GatewayCall, pin: KeyPin, addresses: [GatewayServerAddress], bound: Duration? = nil, endsAtRefusal: Bool = false) async -> Result<(index: Int, result: GatewayResult), GatewayCallError> {
        let clock = reachability.clock
        return await withTaskGroup(of: RaceEvent.self) { group in
            defer { group.cancelAll() }
            var failures = [GatewayCallError?](repeating: nil, count: addresses.count)
            var started = 0
            func startNext() {
                let index = started
                started += 1
                group.addTask { .finished(index, await attempt(call, pin: pin, address: addresses[index])) }
                guard started < addresses.count else { return }
                group.addTask {
                    await clock.sleep(for: Self.headStart)
                    return .headStartOver(index)
                }
            }
            if let bound {
                group.addTask {
                    await clock.sleep(for: bound)
                    return .boundReached
                }
            }
            startNext()
            while let event = await group.next() {
                switch event {
                case .finished(let index, let result):
                    guard case .failure(let error) = result, Self.triesNextAddress(after: error, for: call), !Task.isCancelled else {
                        settle(result, pin: pin, address: addresses[index])
                        return .success((index, result))
                    }
                    reachability.failed(addresses[index], pin: pin)
                    if endsAtRefusal, error.isDeviceRefused { return .failure(error) }
                    failures[index] = error
                    let failed = failures.compactMap(\.self)
                    if failed.count == addresses.count { return .failure(Self.reported(failed)) }
                    if index == started - 1, started < addresses.count { startNext() }
                case .headStartOver(let index):
                    guard index == started - 1, !Task.isCancelled else { continue }
                    logger.notice("\(call.kind, privacy: .public) \(String(pin.hex.prefix(8)), privacy: .public): no answer yet at \(addresses[index].host, privacy: .public), asking the next address too")
                    startNext()
                case .boundReached:
                    guard !Task.isCancelled else { continue }
                    return .failure(Self.reportedAtBound(failures.compactMap(\.self)))
                }
            }
            return .failure(.other("cancelled"))
        }
    }

    /// Keeps what a finished call says about its address.
    private func settle(_ result: GatewayResult, pin: KeyPin, address: GatewayServerAddress) {
        switch result {
        case .success(let reply):
            reachability.answered(address, pin: pin)
            let prefix = String(pin.hex.prefix(8))
            do {
                try store.recordSuccess(pin: pin, address: address, at: now())
            } catch {
                logger.error("couldn't record a success for \(prefix, privacy: .public): \(String(describing: error), privacy: .public)")
            }
            guard case .info(let info) = reply else { return }
            do {
                try store.recordInfo(info, pin: pin, at: now())
                logger.info("info \(prefix, privacy: .public): os \(info.platform?.os.rawValue ?? "none", privacy: .public), \(info.capabilities?.count ?? 0) capabilities")
            } catch {
                logger.error("couldn't record the info for \(prefix, privacy: .public): \(String(describing: error), privacy: .public)")
            }
        case .failure(.belfry), .failure(.runRefused):
            reachability.answered(address, pin: pin)
        case .failure(.transport) where !Task.isCancelled:
            reachability.failed(address, pin: pin)
        case .failure:
            break
        }
    }

    private func attempt(_ call: GatewayCall, pin: KeyPin, address: GatewayServerAddress) async -> GatewayResult {
        guard let baseURL = address.baseURL else { return .failure(.noAddress(pin: pin.hex)) }
        let token = tokenProvider(pin: pin)
        var client = makeClient(baseURL, pin, identity, token)
        let prefix = String(pin.hex.prefix(8))
        do {
            let reply: GatewayReply
            do {
                reply = try await run(call, on: client)
            } catch let error as BelfryClientError {
                guard token == nil, let learned = await learnAccount(after: error, call: call, client: client, pin: pin) else { throw error }
                logger.notice("\(call.kind, privacy: .public) \(prefix, privacy: .public): the server is bound to an account; retrying with a token")
                client = makeClient(baseURL, pin, identity, learned)
                reply = try await run(call, on: client)
            }
            logger.info("\(call.kind, privacy: .public) \(prefix, privacy: .public) at \(address.host, privacy: .public): ok")
            return .success(reply)
        } catch {
            let mapped = await confirmed(error, pin: pin, address: address)
            if Task.isCancelled {
                logger.info("\(call.kind, privacy: .public) \(prefix, privacy: .public) at \(address.host, privacy: .public): given up")
            } else {
                logger.notice("\(call.kind, privacy: .public) \(prefix, privacy: .public) at \(address.host, privacy: .public) failed: \(Self.summary(mapped), privacy: .public)")
            }
            return .failure(mapped)
        }
    }

    /// What `error` at `address` means. That the server refuses this Mac's certificate is only
    /// said when it does so again on another connection after `confirmPause`: a connection that
    /// drops at the wrong moment looks the same. Asks for `info`, which changes nothing on the
    /// server; what failed is never sent again here.
    func confirmed(_ error: any Error, pin: KeyPin, address: GatewayServerAddress) async -> GatewayCallError {
        guard let refusal = error as? BelfryDeviceRefused, let baseURL = address.baseURL, await isRefusedAgain(baseURL, pin) else { return GatewayCallError(error) }
        return .deviceRefused(refusal)
    }

    private func isRefusedAgain(_ baseURL: URL, _ pin: KeyPin) async -> Bool {
        let clock = reachability.clock
        await clock.sleep(for: Self.confirmPause)
        guard !Task.isCancelled else { return false }
        let client = client(baseURL, pin)
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                do { _ = try await client.info() } catch { return error is BelfryDeviceRefused }
                return false
            }
            group.addTask {
                await clock.sleep(for: Self.confirmBound)
                return false
            }
            defer { group.cancelAll() }
            return await group.next() ?? false
        }
    }

    /// A REST call sent without a token and refused for want of one: reads the server's
    /// `ServerInfo` on the same client, records it, and returns a provider when the server
    /// turns out to be bound. `info` itself never needs a token, so it never retries.
    private func learnAccount(after error: BelfryClientError, call: GatewayCall, client: any BelfryServerCalling, pin: KeyPin) async -> BelfryTokenProvider? {
        guard broker != nil, case .unauthorized(let challenge) = error, challenge.error == nil else { return nil }
        if case .info = call { return nil }
        guard let info = try? await client.info(), info.account != nil else { return nil }
        do {
            try store.recordInfo(info, pin: pin, at: now())
        } catch {
            logger.error("couldn't record the info for \(String(pin.hex.prefix(8)), privacy: .public): \(String(describing: error), privacy: .public)")
            return nil
        }
        return tokenProvider(pin: pin)
    }

    /// Fetches the server's `ServerInfo` so its details are stored. A failure is
    /// logged by `perform` and otherwise ignored.
    public func refreshInfo(pinHex: String) async {
        _ = await perform(.info(GatewayServerTarget(pin: pinHex)))
    }

    /// A call that changes only the store: no client is built.
    private func storeOnly(_ call: GatewayCall, _ pinHex: String, _ body: () throws(GatewayCallError) -> Void) -> GatewayResult {
        let prefix = String(pinHex.prefix(8))
        do {
            try body()
            logger.info("\(call.kind, privacy: .public) \(prefix, privacy: .public): ok")
            return .success(.done)
        } catch {
            logger.notice("\(call.kind, privacy: .public) \(prefix, privacy: .public) failed: \(Self.summary(error), privacy: .public)")
            return .failure(error)
        }
    }

    private func run(_ call: GatewayCall, on client: any BelfryServerCalling) async throws -> GatewayReply {
        switch call {
        case .servers, .rename, .remove, .setDefault, .pairStart, .pairSubmitPIN, .pairCancel, .dataRequest, .networkChanged,
             .discoveryStart, .discoveryStop, .tailnetCandidates, .signOut, .streamFlush:
            return .servers(store.servers())
        case .info:
            return .info(try await client.info())
        case .device:
            return .device(try await client.device())
        case .terminals(_, let labels):
            return .terminals(try await client.terminals(labels: labels))
        case .create(_, let request):
            // The creator's secrets matter only on the server's local tier; they stay here.
            let created = try await client.create(request)
            return .created(created.terminal, usage: created.usage)
        case .terminate(_, let id):
            try await client.terminate(id)
            return .done
        case .forget(_, let id):
            try await client.forget(id)
            return .done
        case .terminalStatuses(_, let ids):
            return .terminalStatuses(try await client.terminalStatuses(ids))
        case .output(_, let id, let lines):
            return .output(try await client.textOutput(id, lines: lines))
        case .rawOutput(_, let id, let bytes):
            return .rawOutput(try await client.rawOutput(id, bytes: bytes))
        case .updateDescription(_, let id, let description):
            return .terminalDescription(try await client.updateDescription(id, to: description))
        case .updateTags(_, let id, let add, let remove):
            return .terminalTags(try await client.updateTags(id, add: add, remove: remove))
        case .runs, .run, .runStart, .runEnd, .runAddMembers, .runPutArrangement, .runRestartSlot, .runRemoveSlot:
            do {
                return try await runCall(call, on: client)
            } catch is DecodingError {
                // The server did what was asked, and the error could quote its answer.
                throw BelfryClientError.invalidResponse
            }
        }
    }

    private func runCall(_ call: GatewayCall, on client: any BelfryServerCalling) async throws -> GatewayReply {
        switch call {
        case .run(_, let projectID):
            .run(try await client.run(projectID))
        case .runStart(_, let projectID, let request):
            // As for `create`: the terminals' secrets stay here.
            .runStarted(GatewayRunStarted(try await client.startRun(projectID, request)))
        case .runEnd(_, let projectID, let membersRevision, let run):
            .runEnded(try await client.endRun(projectID, membersRevision: membersRevision, run: run))
        case .runAddMembers(_, let projectID, let terminals):
            .run(try await client.addRunMembers(projectID, terminals: terminals))
        case .runPutArrangement(_, let projectID, let put):
            .runArrangement(try await client.putRunArrangement(projectID, put))
        case .runRestartSlot(_, let projectID, let slot, let request):
            .run(try await client.restartRunSlot(projectID, slot: slot, request))
        case .runRemoveSlot(_, let projectID, let slot):
            .run(try await client.removeRunSlot(projectID, slot: slot))
        default:
            .runs(try await client.runs())
        }
    }

    static func summary(_ error: GatewayCallError) -> String {
        switch error {
        case .belfry(.http(let status, _)): "http \(status)"
        case .belfry(.limit(let refusal)): "limit \(refusal.description)"
        case .belfry(let error): "\(error)"
        case .runRefused(let refusal): "run refused: \(refusal.code) \(refusal.reason ?? "")"
        case .transport(let domain, let code, _): "\(domain) \(code)"
        case .nameTaken: "name taken"
        case .invalidName: "invalid name"
        case .signInRequired(let needed) where needed.isTemporary: "no token for now (app unavailable: \(needed.appUnavailable))"
        case .signInRequired(let needed): "sign-in required (recent: \(needed.recent), app unavailable: \(needed.appUnavailable))"
        default: "\(error)"
        }
    }
}
