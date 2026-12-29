// AppStateStore+RemoteCLI.swift

import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "AppStateStore+RemoteCLI")

nonisolated extension RemoteErrorPayload {
    init(_ error: RemoteTerminalError) {
        let retryAfter: Int? = if case .notBefore(let seconds) = error.retry { seconds } else { nil }
        self.init(kind: error.kind.rawValue, category: error.category.rawValue, message: error.message, detail: error.detail,
                  retryAfterSeconds: retryAfter, usage: error.usage.map(RemoteUsagePayload.init))
    }
}

nonisolated extension RemoteUsagePayload {
    init(_ usage: TerminalUsage) {
        self.init(active: usage.active, activeLimit: usage.activeLimit, agentActive: usage.agentActive, agentLimit: usage.agentLimit,
                  createsRemaining: usage.createsRemaining, refillSeconds: usage.refillSeconds,
                  serverActive: usage.server.active, serverLimit: usage.server.limit)
    }
}

/// The app side of the `batty remote` verbs (#0834). Every handler checks
/// the gate first and never logs terminal output.
extension AppStateStore {
    static let remoteFeatureOffMessage = "Remote Terminals is off; turn it on in Settings › Advanced › Remote Terminals (Preview)"
    static let remoteAgentControlOffMessage = "agents may not open remote terminals as controller; turn on \"Let agents open remote terminals as controller\" in Settings › Advanced › Remote Terminals (Preview), or use remote attach --observe"

    /// Nil when the verbs may run: the build's flag and the user's opt-in.
    /// Paired servers are checked by `remoteCLIPairedServers()`.
    func remoteCLIRefusal() -> RemoteErrorPayload? {
        guard featureFlags.listsRemoteCLI else {
            return .local(RemoteErrorPayload.featureOffKind, "remote terminals aren't available in this build")
        }
        guard remoteTerminalsEnabled else {
            return .local(RemoteErrorPayload.featureOffKind, Self.remoteFeatureOffMessage)
        }
        return nil
    }

    func remoteCLIPairedServers() async -> Result<[RemoteServerRef], RemoteErrorPayload> {
        if let refusal = remoteCLIRefusal() { return .failure(refusal) }
        return await loadedPairedServers()
    }

    /// The paired servers for a verb that needs one. That none is paired is said only of a list
    /// that was loaded.
    func loadedPairedServers() async -> Result<[RemoteServerRef], RemoteErrorPayload> {
        let directory = remoteServerDirectory
        // A CLI call right after launch can land before the list has loaded.
        if !directory.hasLoaded || directory.servers.isEmpty {
            await directory.reload()
        }
        guard directory.hasLoaded else {
            return .failure(RemoteHelperProblem.refusal(directory.loadProblem, registration: remoteHelperRegistration(),
                                                        hadPairedServers: directory.hadPairedServers, appName: (ServiceNames.Variant(bundleIdentifier: Bundle.main.bundleIdentifier) ?? .prod).appProductName))
        }
        guard !directory.servers.isEmpty else {
            return .failure(.local(RemoteErrorPayload.noServersKind, RemoteViewServerMatch.Failure.noServers.message))
        }
        return .success(directory.servers)
    }

    /// `--server`, or every paired server when nil.
    func remoteCLIServers(named typed: String?) async -> Result<[RemoteServerRef], RemoteErrorPayload> {
        switch await remoteCLIPairedServers() {
        case .failure(let refusal):
            return .failure(refusal)
        case .success(let servers):
            guard let typed else { return .success(servers) }
            return RemoteViewServerMatch.resolve(typed, servers: servers, hostnames: remoteServerDirectory.hostnames)
                .map { [$0] }
                .mapError(Self.matchError)
        }
    }

    private static func matchError(_ failure: RemoteViewServerMatch.Failure) -> RemoteErrorPayload {
        let kind = switch failure {
        case .noServers: RemoteErrorPayload.noServersKind
        case .ambiguous: RemoteErrorPayload.ambiguousKind
        case .empty, .unknown: RemoteErrorPayload.serverNotFoundKind
        }
        return .local(kind, failure.message)
    }

    private func remoteError(_ error: GatewayCallError, _ operation: RemoteOperation, _ server: RemoteServerRef) -> RemoteErrorPayload {
        RemoteErrorPayload(RemoteTerminalError(error, operation: operation, serverName: server.name))
    }

    /// The server listing terminal `id`, from `--server` or by asking every
    /// paired server. Two servers with the id is an error, never a guess.
    func remoteCLILocate(terminalID id: String, server typed: String?) async -> Result<(RemoteServerRef, TerminalInfo), RemoteErrorPayload> {
        let servers: [RemoteServerRef]
        switch await remoteCLIServers(named: typed) {
        case .failure(let refusal): return .failure(refusal)
        case .success(let list): servers = list
        }
        let calls = remoteCalls
        let results = await withTaskGroup(of: (RemoteServerRef, Result<[TerminalInfo], GatewayCallError>).self) { group in
            for server in servers {
                group.addTask { (server, await RemoteTerminalQuery.terminals(calls, server.target)) }
            }
            var all: [(RemoteServerRef, Result<[TerminalInfo], GatewayCallError>)] = []
            for await result in group { all.append(result) }
            return all
        }
        var found: [(RemoteServerRef, TerminalInfo)] = []
        var failures: [(RemoteServerRef, GatewayCallError)] = []
        for server in servers {
            guard let (_, result) = results.first(where: { $0.0.pin == server.pin }) else { continue }
            switch result {
            case .success(let terminals):
                if let terminal = terminals.first(where: { $0.id == id }) { found.append((server, terminal)) }
            case .failure(let error):
                failures.append((server, error))
            }
        }
        if found.count > 1 {
            return .failure(.local(RemoteErrorPayload.ambiguousKind,
                                   "terminal \(id) is on more than one paired server (\(found.map(\.0.name).joined(separator: ", "))); pass --server"))
        }
        if let hit = found.first { return .success(hit) }
        if servers.count == 1, let (server, error) = failures.first {
            return .failure(remoteError(error, .list, server))
        }
        var message = "no terminal \(id) on " + (servers.count == 1 ? servers[0].name : "any paired server")
        if !failures.isEmpty {
            message += " (couldn't read \(failures.map(\.0.name).joined(separator: ", ")))"
        }
        return .failure(.local(RemoteErrorPayload.terminalNotFoundKind, message))
    }

    // MARK: - Verbs

    func remoteServersForCLI() async -> Result<RemoteServersReply, RemoteErrorPayload> {
        await remoteCLIPairedServers().map { servers in
            let directory = remoteServerDirectory
            return RemoteServersReply(servers: servers.map { server in
                RemoteServerPayload(name: server.name, pin: server.pin, hosts: directory.hostnames[server.pin] ?? [],
                                    createDenied: directory.createDenied.contains(server.pin))
            })
        }
    }

    typealias RemoteCLILoaded = (server: RemoteServerRef, terminals: Result<[TerminalInfo], GatewayCallError>, keyHash: String?, deviceError: GatewayCallError?)

    /// Each server's terminals and this Mac's device key hash there, read in
    /// parallel and returned in `servers` order. A failed device read leaves
    /// the key hash nil and says why.
    func remoteCLILoad(servers: [RemoteServerRef]) async -> [RemoteCLILoaded] {
        let calls = remoteCalls
        let results = await withTaskGroup(of: RemoteCLILoaded.self) { group in
            for server in servers {
                group.addTask {
                    async let terminals = RemoteTerminalQuery.terminals(calls, server.target)
                    async let device = RemoteTerminalQuery.device(calls, server.target)
                    switch await device {
                    case .success(let info): return (server, await terminals, info.keyHash, nil)
                    case .failure(let error): return (server, await terminals, nil, error)
                    }
                }
            }
            var all: [RemoteCLILoaded] = []
            for await result in group { all.append(result) }
            return all
        }
        return servers.compactMap { server in results.first { $0.server.pin == server.pin } }
    }

    /// The terminals on one server that `remote list --disconnected` lists
    /// and `remote attach --last` picks from.
    static func remoteCLIDisconnected(_ list: [TerminalInfo], pin: String, keyHash: String?, client: String, open: [OpenRemoteTab]) -> [TerminalInfo] {
        list.filter { terminal in
            let shown = open.contains { $0.pin == pin && $0.terminalID == terminal.id }
            return RemoteTerminalOwnership.listsAsDisconnected(terminal, myKeyHash: keyHash, myClient: client, shownHere: shown)
        }
    }

    func remoteListForCLI(_ request: RemoteListRequest, now: Date = Date()) async -> Result<RemoteListReply, RemoteErrorPayload> {
        let servers: [RemoteServerRef]
        switch await remoteCLIServers(named: request.server) {
        case .failure(let refusal): return .failure(refusal)
        case .success(let list): servers = list
        }
        let open = remoteCLIOpenTabs()
        let client = belfryClientName
        var terminals: [RemoteTerminalPayload] = []
        var errors: [RemoteServerErrorPayload] = []
        for loaded in await remoteCLILoad(servers: servers) {
            let server = loaded.server
            switch loaded.terminals {
            case .success(let list):
                // Without this Mac's key no terminal is known to be an agent,
                // and an empty list would say that there is none.
                if request.agents == true, let error = loaded.deviceError {
                    errors.append(RemoteServerErrorPayload(server: server.name, error: remoteError(error, .list, server)))
                    continue
                }
                let serverNow = now.addingTimeInterval(remoteTerminalRegistry.snapshots[server.pin]?.clockOffset ?? 0)
                terminals += RemoteTerminalListModel.sorted(list).map { terminal in
                    let tab = open.first { $0.pin == server.pin && $0.terminalID == terminal.id }
                    let isOurs = switch RemoteAttachRole.control(of: terminal, myKeyHash: loaded.keyHash, myClient: client) {
                    case .own, .mine: true
                    case .free, .otherProgram, .held: false
                    }
                    let controlledHere = tab?.isController == true || isOurs
                    return Self.remoteTerminalPayload(terminal, server: server, controlledHere: controlledHere, openTabID: tab?.tabID,
                                                      myKeyHash: loaded.keyHash, myClient: client, now: serverNow)
                }
            case .failure(let error):
                errors.append(RemoteServerErrorPayload(server: server.name, error: remoteError(error, .list, server)))
            }
        }
        // Filtered here rather than with Belfry's `?tag=`: the full list is
        // needed anyway for ownership and the open-Tab marks.
        if request.disconnected == true { terminals.removeAll { $0.disconnected != true } }
        if request.agents == true { terminals.removeAll { $0.agent == nil } }
        if request.own == true { terminals.removeAll { $0.own != true } }
        if let tags = request.tags, !tags.isEmpty { terminals.removeAll { !TerminalTags.matches($0.tags ?? [], tags) } }
        logger.info("remote list: \(terminals.count, privacy: .public) terminals, \(errors.count, privacy: .public) servers failed")
        return .success(RemoteListReply(terminals: terminals, errors: errors))
    }

    func remoteOutputForCLI(_ request: RemoteOutputRequest) async -> Result<RemoteOutputReply, RemoteErrorPayload> {
        if let lines = request.lines, !(1...RemoteOutputLimits.maximumLines).contains(lines) {
            return .failure(.local("invalid-request", "--lines must be between 1 and \(RemoteOutputLimits.maximumLines)"))
        }
        let server: RemoteServerRef
        if request.server == nil {
            switch await remoteCLILocate(terminalID: request.terminalID, server: nil) {
            case .failure(let refusal): return .failure(refusal)
            case .success(let (found, _)): server = found
            }
        } else {
            switch await remoteCLIServers(named: request.server) {
            case .failure(let refusal): return .failure(refusal)
            case .success(let list): server = list[0]
            }
        }
        do {
            guard case .output(let output) = try await remoteCalls.call(.output(server.target, id: request.terminalID, lines: request.lines ?? RemoteOutputLimits.defaultLines)) else {
                return .failure(.local("invalid-response", "unexpected reply from the gateway"))
            }
            let (state, exitCode) = Self.stateFields(output.state)
            logger.info("remote output \(request.terminalID, privacy: .public) on \(server.logLabel, privacy: .public): \(output.text.utf8.count, privacy: .public) bytes")
            return .success(RemoteOutputReply(server: server.name, terminalID: output.id, state: state, exitCode: exitCode,
                                              lastOutputAt: output.lastOutputAt.map(Self.iso8601), truncated: output.truncated, text: output.text))
        } catch {
            return .failure(remoteError(error, .output, server))
        }
    }

    func remoteUsageForCLI(_ request: RemoteUsageRequest) async -> Result<RemoteUsageReply, RemoteErrorPayload> {
        let servers: [RemoteServerRef]
        switch await remoteCLIServers(named: request.server) {
        case .failure(let refusal): return .failure(refusal)
        case .success(let list): servers = list
        }
        let calls = remoteCalls
        let results = await withTaskGroup(of: (String, Result<DeviceInfo, GatewayCallError>).self) { group in
            for server in servers {
                group.addTask { (server.pin, await RemoteTerminalQuery.device(calls, server.target)) }
            }
            var all: [(String, Result<DeviceInfo, GatewayCallError>)] = []
            for await result in group { all.append(result) }
            return all
        }
        var usages: [RemoteServerUsagePayload] = []
        var errors: [RemoteServerErrorPayload] = []
        for server in servers {
            guard let (_, result) = results.first(where: { $0.0 == server.pin }) else { continue }
            switch result {
            case .success(let device):
                usages.append(RemoteServerUsagePayload(server: server.name, usage: device.usage.map(RemoteUsagePayload.init)))
            case .failure(let error):
                errors.append(RemoteServerErrorPayload(server: server.name, error: remoteError(error, .device, server)))
            }
        }
        return .success(RemoteUsageReply(servers: usages, errors: errors))
    }

    func remoteOpenForCLI(_ request: RemoteOpenRequest) async -> Result<RemoteTabReply, RemoteErrorPayload> {
        if let refusal = remoteCLIRefusal() { return .failure(refusal) }
        guard SettingsPreference.remoteAgentControlEnabled(defaults: preferences) else {
            return .failure(.local(RemoteErrorPayload.agentControlOffKind, Self.remoteAgentControlOffMessage))
        }
        let agentLabels: RemoteAgentLabels?
        switch Self.remoteOpenAgentLabels(request) {
        case .failure(let refusal): return .failure(refusal)
        case .success(let labels): agentLabels = labels
        }
        let ownTags = agentLabels.map { BelfryTerminalTags.agent($0.agent) } ?? []
        let userTags = request.tags ?? []
        if let problem = BelfryTerminalTags.problem(userTags: userTags, adding: ownTags) {
            return .failure(.local("invalid-request", "--tag: \(problem)"))
        }
        let terminalDescription: String?
        switch Self.remoteCLIDescription(request.terminalDescription) {
        case .failure(let refusal): return .failure(refusal)
        case .success(let value): terminalDescription = value
        }
        let server: RemoteServerRef
        if let typed = request.server {
            switch await remoteCLIServers(named: typed) {
            case .failure(let refusal): return .failure(refusal)
            case .success(let list): server = list[0]
            }
        } else {
            switch await remoteCLIPairedServers() {
            case .failure(let refusal): return .failure(refusal)
            case .success(let servers):
                let pane = remoteTargetPane(paneID: request.paneID)?.1
                let creatable = RemoteTerminalsMenu.createServers(servers, denied: remoteServerDirectory.createDenied)
                let session = pane.flatMap { locate(paneID: $0.id)?.1 }
                guard let pick = RemoteCreateRule.server(
                    creatable: creatable, explicit: nil, source: RemoteCreateRule.source(for: pane?.activeTab),
                    projectPin: session?.remoteHome?.server.pin,
                    defaultPin: RemoteCreateMemory.defaultServerPin(preferences),
                    lastUsedPin: RemoteCreateMemory.lastServerPin(preferences)
                ) else {
                    return .failure(.local("cant-create", "no paired server lets this Mac create terminals"))
                }
                server = pick
            }
        }
        guard let (_, pane) = remoteTargetPane(paneID: request.paneID), pane.kind == .terminal else {
            return .failure(.local(RemoteErrorPayload.noTerminalPaneKind, request.paneID.map { "no terminal pane \($0)" } ?? "no terminal pane to open the Tab in"))
        }
        let body = CreateTerminalRequest(
            workingDirectory: request.workingDirectory, command: request.command, columns: 80, rows: 24,
            labels: agentLabels.map { RemoteAgentLabels.createLabels(name: $0.name, reason: $0.reason, agent: $0.agent) } ?? [:],
            controllerPolicy: agentLabels?.creatorOnly == true ? .creatorOnly : .any, purpose: .agent,
            client: belfryClientName, tags: BelfryTerminalTags.withUserTags(ownTags, userTags),
            description: terminalDescription ?? RemoteTerminalDescription.normalized(agentLabels?.reason ?? agentLabels?.name))
        let created: TerminalInfo
        let usage: TerminalUsage?
        do {
            guard case .created(let terminal, let after) = try await remoteCalls.call(.create(server.target, body)) else {
                return .failure(.local("invalid-response", "unexpected reply from the gateway"))
            }
            created = terminal
            usage = after
        } catch {
            if case .belfry(.http(409, _)) = error { remoteServerDirectory.noteCreateRefused(pin: server.pin) }
            if RemoteTerminalBridge.isUnanswered(error), !error.provesNothingWasSent { remoteTerminalRegistry.noteCreateUnanswered(pin: server.pin) }
            return .failure(RemoteErrorPayload(RemoteTerminalError(error, operation: .create, serverName: server.name, workingDirectory: request.workingDirectory)))
        }
        logger.notice("remote open: created \(created.id, privacy: .public) on \(server.logLabel, privacy: .public) for an agent, agent terminal \(agentLabels != nil, privacy: .public)")
        remoteTerminalRegistry.noteCreated(pin: server.pin, terminalID: created.id, name: RemoteTerminalRegistry.name(of: created))
        return remoteCLIOpenTab(server: server, terminalID: created.id, role: agentLabels == nil ? .controller : .observer, paneID: pane.id, split: request.split,
                                folder: created.workingDirectory ?? request.workingDirectory)
            .map { reply in
                var reply = reply
                reply.usage = usage.map(RemoteUsagePayload.init)
                return reply
            }
    }

    func remoteAttachForCLI(_ request: RemoteAttachRequest) async -> Result<RemoteTabReply, RemoteErrorPayload> {
        if let refusal = remoteCLIRefusal() { return .failure(refusal) }
        let last = request.last == true
        if last, request.terminalID != nil {
            return .failure(.local("invalid-request", "give a terminal id or --last, not both"))
        }
        if !last, request.terminalID == nil {
            return .failure(.local("invalid-request", "give a terminal id or --last"))
        }
        if !request.observe, !SettingsPreference.remoteAgentControlEnabled(defaults: preferences) {
            return .failure(.local(RemoteErrorPayload.agentControlOffKind, Self.remoteAgentControlOffMessage))
        }
        let located: Result<(RemoteServerRef, TerminalInfo), RemoteErrorPayload>
        if let id = request.terminalID {
            located = await remoteCLILocate(terminalID: id, server: request.server)
        } else {
            located = await remoteCLILocateLast(server: request.server)
        }
        switch located {
        case .failure(let refusal): return .failure(refusal)
        case .success(let (server, info)): return await remoteCLIAttach(server: server, info: info, request: request)
        }
    }

    /// `remote attach --last`: the newest disconnected terminal on the
    /// paired servers, or on `--server`.
    private func remoteCLILocateLast(server typed: String?) async -> Result<(RemoteServerRef, TerminalInfo), RemoteErrorPayload> {
        let servers: [RemoteServerRef]
        switch await remoteCLIServers(named: typed) {
        case .failure(let refusal): return .failure(refusal)
        case .success(let list): servers = list
        }
        let open = remoteCLIOpenTabs()
        var candidates: [(RemoteServerRef, TerminalInfo)] = []
        var failed: [RemoteServerRef] = []
        for loaded in await remoteCLILoad(servers: servers) {
            switch loaded.terminals {
            case .success(let list):
                candidates += Self.remoteCLIDisconnected(list, pin: loaded.server.pin, keyHash: loaded.keyHash, client: belfryClientName, open: open)
                    .map { (loaded.server, $0) }
            case .failure:
                failed.append(loaded.server)
            }
        }
        if let pick = RemoteTerminalOwnership.newestDisconnected(candidates, info: \.1) { return .success(pick) }
        var message = "no disconnected terminal to reconnect"
        if !failed.isEmpty { message += " (couldn't read \(failed.map(\.name).joined(separator: ", ")))" }
        return .failure(.local(RemoteErrorPayload.nothingToReconnectKind, message))
    }

    private func remoteCLIAttach(server: RemoteServerRef, info: TerminalInfo, request: RemoteAttachRequest) async -> Result<RemoteTabReply, RemoteErrorPayload> {
        guard info.isAttachable else {
            return .failure(.local(RemoteErrorPayload.notAttachableKind, "terminal \(info.id) is a kind or state this Batty doesn't know (newer Belfry on \(server.name)): it can't be attached"))
        }
        // Every control claim on an agent terminal must be the person's:
        // the input owner is derived from them.
        if !request.observe, let agent = RemoteAgentLabels.of(info) {
            return .failure(.local(Self.remoteAgentTerminalKind, "\(agent.name) is an agent terminal: attach with --observe; the person takes over from its Tab"))
        }
        var myKeyHash: String?
        if !request.observe {
            // Only this app's own terminals are attached as controller;
            // without the device's key that can't be checked.
            switch await RemoteTerminalQuery.device(remoteCalls, server.target) {
            case .failure(let error):
                return .failure(remoteError(error, .device, server))
            case .success(let device):
                myKeyHash = device.keyHash
                if !RemoteTerminalOwnership.isOwn(info, myKeyHash: device.keyHash, myClient: belfryClientName) {
                    return .failure(.local(RemoteErrorPayload.notOwnTerminalKind, "terminal \(info.id) wasn't started from this app: attach with --observe"))
                }
            }
        }
        guard let (_, pane) = remoteTargetPane(paneID: request.paneID), pane.kind == .terminal else {
            return .failure(.local(RemoteErrorPayload.noTerminalPaneKind, request.paneID.map { "no terminal pane \($0)" } ?? "no terminal pane to open the Tab in"))
        }
        let isRunMember = isLabelledRunMember(info.placementLabels)
        // The Tab of a running Project's terminal watches while anybody has control, but for a lost
        // stream of this app.
        let isHeld = switch RemoteAttachRole.control(of: info, myKeyHash: myKeyHash, myClient: belfryClientName) {
        case .free: false
        case .own: remoteInputOwner(pin: server.pin, terminalID: info.id) == .person
        case .mine, .otherProgram, .held: true
        }
        let watches = isRunMember && isHeld
        return remoteCLIOpenTab(server: server, terminalID: info.id, role: request.observe ? .observer : .controller, paneID: pane.id, split: request.split,
                                labels: info.placementLabels, folder: info.workingDirectory)
            .map { reply in
                var reply = reply
                if watches { reply.role = TerminalRole.observer.rawValue }
                return reply
            }
    }

    func remoteTerminateForCLI(_ request: RemoteTerminateRequest) async -> Result<RemoteTerminateReply, RemoteErrorPayload> {
        let server: RemoteServerRef
        switch await remoteCLILocate(terminalID: request.terminalID, server: request.server) {
        case .failure(let refusal): return .failure(refusal)
        case .success(let (found, _)): server = found
        }
        // Its exit can arrive before the answer.
        noteEndAsked(true, pin: server.pin, terminalID: request.terminalID)
        do {
            _ = try await remoteCalls.call(.terminate(server.target, id: request.terminalID))
        } catch {
            noteEndAsked(false, pin: server.pin, terminalID: request.terminalID)
            return .failure(remoteError(error, .terminate, server))
        }
        let shown = remoteCLIOpenTabs().filter { $0.pin == server.pin && $0.terminalID == request.terminalID }.map(\.tabID)
        for tabID in shown { closeTab(id: tabID) }
        logger.notice("remote terminate: ended \(request.terminalID, privacy: .public) on \(server.logLabel, privacy: .public), closed \(shown.count, privacy: .public) tabs")
        // A place in a running Project goes first; it is found by this terminal's record.
        await runPlaceTask?.value
        let note = await remoteCLIForgetEnded(terminalID: request.terminalID, on: server)
        remoteTerminalRegistry.noteChanged(pin: server.pin)
        return .success(RemoteTerminateReply(server: server.name, terminalID: request.terminalID, closedTabID: shown.first, note: note))
    }

    /// `batty remote set`: every refusal comes before the first PATCH. Not a
    /// controller attach, so the agent controller switch doesn't apply.
    func remoteSetForCLI(_ request: RemoteSetRequest) async -> Result<RemoteSetReply, RemoteErrorPayload> {
        if let refusal = remoteCLIRefusal() { return .failure(refusal) }
        let add = request.addTags ?? []
        let remove = request.removeTags ?? []
        let clears = request.clearsDescription == true
        if clears, request.terminalDescription != nil {
            return .failure(.local("invalid-request", RemoteSetRequest.bothDescriptionsMessage))
        }
        if add.isEmpty, remove.isEmpty, request.terminalDescription == nil, !clears {
            return .failure(.local("invalid-request", RemoteSetRequest.noChangeMessage))
        }
        let newDescription: String?
        switch Self.remoteCLIDescription(request.terminalDescription) {
        case .failure(let refusal): return .failure(refusal)
        case .success(let value): newDescription = value
        }
        for (flag, tags) in [("--add-tag", add), ("--remove-tag", remove)] {
            if let bad = tags.first(where: { !TerminalTags.isValid($0) }), let problem = TerminalTags.problem(with: [bad]) {
                return .failure(.local("invalid-request", "\(flag): \(problem)"))
            }
        }
        if let both = add.first(where: remove.contains) {
            return .failure(.local("invalid-request", "\(both) is in both --add-tag and --remove-tag"))
        }
        let changesTags = !add.isEmpty || !remove.isEmpty
        let changesDescription = newDescription != nil || clears

        let server: RemoteServerRef
        let info: TerminalInfo
        switch await remoteCLILocate(terminalID: request.terminalID, server: request.server) {
        case .failure(let refusal): return .failure(refusal)
        case .success(let (found, terminal)): (server, info) = (found, terminal)
        }
        if let problem = TerminalTags.problem(with: info.tags.filter { !remove.contains($0) } + add) {
            return .failure(.local("invalid-request", "--add-tag: \(problem)"))
        }
        switch await RemoteTerminalQuery.device(remoteCalls, server.target) {
        case .failure(let error):
            return .failure(remoteError(error, .device, server))
        case .success(let device):
            if !RemoteTerminalOwnership.isOwn(info, myKeyHash: device.keyHash, myClient: belfryClientName) {
                return .failure(.local(RemoteErrorPayload.notOwnTerminalKind, "terminal \(info.id) wasn't started from this app"))
            }
        }
        let serverInfo: ServerInfo
        do {
            guard case .info(let answer) = try await remoteCalls.call(.info(server.target)) else {
                return .failure(remoteError(.other("unexpected reply"), .info, server))
            }
            serverInfo = answer
        } catch {
            return .failure(remoteError(error, .info, server))
        }
        if changesTags, !serverInfo.offers(ServerCapability.terminalTags) {
            return .failure(.local(RemoteErrorPayload.notSupportedKind, "\(server.name) can't change a terminal's tags; it needs a newer Belfry"))
        }
        if changesDescription, !serverInfo.offers(ServerCapability.terminalDescription) {
            return .failure(.local(RemoteErrorPayload.notSupportedKind, "\(server.name) can't change a terminal's description; it needs a newer Belfry"))
        }

        var tags: [String]?
        if changesTags {
            do {
                if case .terminalTags(let answer) = try await remoteCalls.call(.updateTags(server.target, id: info.id, add: TerminalTags.normalized(add),
                                                                                           remove: remove)) {
                    tags = answer
                }
            } catch {
                return .failure(remoteError(error, .tag, server))
            }
        }
        var description: String?
        if changesDescription {
            do {
                if case .terminalDescription(let answer) = try await remoteCalls.call(.updateDescription(server.target, id: info.id,
                                                                                                         description: clears ? nil : newDescription)) {
                    description = answer
                }
            } catch {
                return .failure(remoteError(error, .describe, server))
            }
        }
        remoteTerminalRegistry.noteChanged(pin: server.pin)
        let descriptionChange = clears ? "cleared" : (newDescription != nil ? "set" : "unchanged")
        logger.notice("remote set: \(info.id, privacy: .public) on \(server.logLabel, privacy: .public), tags \(changesTags, privacy: .public) (+\(add.count, privacy: .public) -\(remove.count, privacy: .public)), description \(descriptionChange, privacy: .public)")
        return .success(RemoteSetReply(server: server.name, terminalID: info.id, tags: tags, terminalDescription: description))
    }

    static let remoteForgetRetryInterval: Duration = .milliseconds(500)
    /// Belfry's shell provider sends SIGTERM 2 s after the SIGHUP and SIGKILL
    /// 2 s after that, so 6 s covers a terminal that ignores both signals it
    /// can catch.
    static let remoteForgetAttempts = 12

    /// Drops the ended terminal's record so it doesn't stay in `remote list`
    /// as `exited`. Belfry's terminate only signals the process, and forget
    /// answers 409 until it has exited, so a 409 is retried. Nil when the
    /// record is gone; otherwise why it stays, for the reply's `note`.
    private func remoteCLIForgetEnded(terminalID id: String, on server: RemoteServerRef) async -> String? {
        var attempt = 1
        while true {
            do throws(GatewayCallError) {
                _ = try await remoteCalls.call(.forget(server.target, id: id))
                return nil
            } catch .belfry(.http(404, _)) {
                return nil
            } catch .belfry(.http(409, _)) where attempt < Self.remoteForgetAttempts {
                attempt += 1
                await remoteForgetClock.sleep(for: Self.remoteForgetRetryInterval)
            } catch {
                logger.notice("remote terminate: forget \(id, privacy: .public) on \(server.logLabel, privacy: .public) failed after \(attempt, privacy: .public) attempts")
                return String(localized: "Ended, but \(server.name) still lists it: \(remoteError(error, .forget, server).message)")
            }
        }
    }

    // MARK: - Helpers

    static let remoteAgentTerminalKind = "agent-terminal"

    /// The agent labels `remote open` asks for, validated before any server
    /// call; nil without `--name`.
    static func remoteOpenAgentLabels(_ request: RemoteOpenRequest) -> Result<RemoteAgentLabels?, RemoteErrorPayload> {
        let options = request.agentTerminal ?? [:]
        for key in ["name", "reason", "agent"] where isBlankOption(options[key]) {
            return .failure(.local("invalid-request", "--\(key) must have visible characters"))
        }
        let reason = RemoteAgentLabels.trimmed(options["reason"])
        let agent = RemoteAgentLabels.trimmed(options["agent"])
        let creatorOnly = options["creatorOnly"] == "true"
        guard let given = RemoteAgentLabels.trimmed(options["name"]) else {
            if reason != nil || agent != nil || creatorOnly {
                return .failure(.local("invalid-request", "--reason, --agent and --creator-only need --name"))
            }
            return .success(nil)
        }
        if given.contains(where: \.isNewline) {
            return .failure(.local("invalid-request", "--name must be one line"))
        }
        guard let name = RemoteAgentLabels.trimmed(RemoteAgentLabels.strippingControls(given)) else {
            return .failure(.local("invalid-request", "--name must have visible characters"))
        }
        if name.count > RemoteAgentLabels.maximumNameLength {
            return .failure(.local("invalid-request", "--name must be at most \(RemoteAgentLabels.maximumNameLength) characters"))
        }
        if name.utf8.count > RemoteAgentLabels.maximumNameBytes {
            return .failure(.local("invalid-request", "--name must be at most \(RemoteAgentLabels.maximumNameBytes) bytes in UTF-8"))
        }
        return .success(RemoteAgentLabels(
            name: name,
            reason: reason.flatMap(RemoteAgentLabels.normalizedReason),
            agent: RemoteAgentLabels.normalizedAgent(agent),
            creatorOnly: creatorOnly))
    }

    /// `--description`: nil when not given. Longer or multi-line text is cut,
    /// not refused; only a value with nothing to show is.
    static func remoteCLIDescription(_ typed: String?) -> Result<String?, RemoteErrorPayload> {
        guard let typed else { return .success(nil) }
        guard let normalized = RemoteTerminalDescription.normalized(typed) else {
            return .failure(.local("invalid-request", "--description must have visible characters"))
        }
        return .success(normalized)
    }

    private static func isBlankOption(_ value: String?) -> Bool {
        guard let value, !value.isEmpty else { return false }
        return RemoteAgentLabels.trimmed(value) == nil
    }

    private func remoteCLIOpenTab(server: RemoteServerRef, terminalID: String, role: TerminalRole, paneID: UUID, split: RemoteSplit?, labels: [String: String] = [:], folder: String?) -> Result<RemoteTabReply, RemoteErrorPayload> {
        var spec = reopenSpec(server, .attach(terminalID: terminalID, role: role), isAgreed: false, isRunMember: isLabelledRunMember(labels))
        spec.knownFolder = folder
        // Only in the Session of the Pane: in another one it isn't at a place of the running Project.
        let member = locate(paneID: paneID).flatMap { runMember(terminalID, pin: server.pin, labels: labels, among: [$0.1]) }
        let tab: TabRuntime? = switch split {
        case nil: openRemoteTerminal(spec, inPaneID: paneID)
        case .right?: splitRemoteTerminal(spec, from: paneID, direction: .horizontal)
        case .down?: splitRemoteTerminal(spec, from: paneID, direction: .vertical)
        }
        guard let tab, let (sessionID, tabPaneID) = remoteCLILocation(tabID: tab.id) else {
            return .failure(.local(RemoteErrorPayload.noTerminalPaneKind, "couldn't open a Tab for terminal \(terminalID)"))
        }
        tab.markOpenedByAgent()
        if let member { mark(tab, as: member) }
        logger.notice("remote \(role.rawValue, privacy: .public) tab \(tab.id, privacy: .public) on \(server.logLabel, privacy: .public) opened for an agent")
        return .success(RemoteTabReply(server: server.name, terminalID: terminalID, sessionID: sessionID, paneID: tabPaneID, tabID: tab.id, role: role.rawValue))
    }

    private func remoteCLILocation(tabID: UUID) -> (sessionID: UUID, paneID: UUID)? {
        for session in windows.flatMap(\.sessions) {
            if let pane = session.tree.allPanes.first(where: { $0.tabs.contains { $0.id == tabID } }) {
                return (session.id, pane.id)
            }
        }
        return nil
    }

    func remoteCLIOpenTabs() -> [OpenRemoteTab] {
        remoteTabs().compactMap { tab in
            guard let remote = tab.remote, let terminalID = remote.terminalID else { return nil }
            return OpenRemoteTab(pin: remote.server.pin, terminalID: terminalID, tabID: tab.id, isController: remote.connection == .live(.controller),
                                 terminalDescription: remote.metadata?.descriptionChange)
        }
    }

    static func stateFields(_ state: TerminalState) -> (String, Int?) {
        switch state {
        case .running: ("running", nil)
        case .exited(let code): ("exited", Int(code))
        case .unknown(let name): (name, nil)
        }
    }

    nonisolated static func iso8601(_ date: Date) -> String {
        date.formatted(.iso8601)
    }

    static func remoteTerminalPayload(_ terminal: TerminalInfo, server: RemoteServerRef, controlledHere: Bool, openTabID: UUID?,
                                      myKeyHash: String?, myClient: String, now: Date = Date()) -> RemoteTerminalPayload {
        let agent = RemoteNamedAgent.name(of: terminal, myKeyHash: myKeyHash)
        let (state, exitCode) = stateFields(terminal.state)
        let creator: String? = switch terminal.creator {
        case .device(let name, _)?: name
        case .local(let client)?: client
        case .unknown(let type)?: type
        case nil: nil
        }
        return RemoteTerminalPayload(
            server: server.name, id: terminal.id, title: terminal.title, workingDirectory: terminal.workingDirectory, command: terminal.command,
            state: state, exitCode: exitCode, purpose: terminal.purpose.rawValue, creator: creator,
            controlledHere: controlledHere, controlled: controlledHere || terminal.controller != nil || terminal.controlledBy != nil,
            observerCount: terminal.observerCount, createdAt: iso8601(terminal.createdAt),
            lastOutputAt: terminal.lastOutputAt.map(iso8601), lastInputAt: terminal.lastInputAt.map(iso8601),
            lastAttentionAt: terminal.lastAttentionAt.map(iso8601), attention: terminal.attention.level.rawValue,
            labels: terminal.labels, openTabID: openTabID,
            client: terminal.client, tags: terminal.tags.isEmpty ? nil : terminal.tags,
            own: RemoteTerminalOwnership.isOwn(terminal, myKeyHash: myKeyHash, myClient: myClient) ? true : nil,
            disconnected: RemoteTerminalOwnership.listsAsDisconnected(terminal, myKeyHash: myKeyHash, myClient: myClient, shownHere: openTabID != nil) ? true : nil,
            terminalDescription: terminal.description,
            agent: agent, agentState: agent == nil ? nil : RemoteAgentStatus.of(terminal, now: now)?.word,
            // Belfry keeps the last question of one that ended.
            attentionReason: agent != nil && terminal.isLive && terminal.attention.level != .none ? RemoteNamedAgent.words(terminal.attention.reason) : nil
        )
    }
}
