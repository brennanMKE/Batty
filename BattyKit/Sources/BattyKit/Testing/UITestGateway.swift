// UITestGateway.swift

import BelfryProtocol
import Darwin
import Foundation
import GatewayProtocol
import HostProtocol
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "UITestGateway")

/// `BATTY_UI_TEST_FAKE_GATEWAY`'s scenarios: one stand-in Paired Server each,
/// with its own pin so remembered terminals of one never show in another.
nonisolated enum UITestGatewayScenario: String, CaseIterable, Sendable {
    case disconnected, mixed, empty
    /// A terminal that a program in one of this Mac's terminals started, and that asks.
    case startedFromTerminal = "started-from-terminal"
    /// Two terminals whose programs can ask this Mac for something (`UITestGatewayOptions.requestFolder`).
    case requests
}

nonisolated enum UITestGateway {
    static let scenarioEnvVar = "BATTY_UI_TEST_FAKE_GATEWAY"
    /// `QuitConfirmation.testModeEnvVar`, readable off the main actor.
    static let testModeEnvVar = "BATTY_UI_TEST_MODE"
    static let readyTitle = "uitest-remote-ready"
    /// The first row ends in an OSC 8 file link, columns 20 to 59.
    static let replayScreen = replayScreen(title: readyTitle)

    static func replayScreen(title: String) -> String {
        "\u{1B}]2;\(title)\u{07}\(title) "
        + "\u{1B}]8;;file:///srv/uitest/a%20b.txt\u{1B}\\\(String(repeating: "osc8-link-", count: 4))\u{1B}]8;;\u{1B}\\\r\n$ "
    }

    /// Both variables are needed; anything else is nil.
    static func scenario(in environment: [String: String]) -> UITestGatewayScenario? {
        guard environment[testModeEnvVar] == "1", let name = environment[scenarioEnvVar] else { return nil }
        return UITestGatewayScenario(rawValue: name)
    }
}

/// What a stand-in server does besides its scenario. All off unless the launch sets the
/// variable, and read only once the stand-in itself was asked for.
nonisolated struct UITestGatewayOptions: Sendable, Equatable {
    static let secondServerEnvVar = "BATTY_UI_TEST_SECOND_SERVER"
    static let titleCountFileEnvVar = "BATTY_UI_TEST_REMOTE_TITLES"
    static let requestFolderEnvVar = "BATTY_UI_TEST_REMOTE_REQUESTS"
    static let projectRunEnvVar = "BATTY_UI_TEST_PROJECT_RUN"
    static let projectIDEnvVar = "BATTY_UI_TEST_PROJECT_ID"

    /// What the server says about every Project it is asked for (#1023).
    enum ProjectRun: String, Sendable {
        /// It can't be reached for that question.
        case unreachable
        /// It doesn't run there. A start gets no clear answer.
        case idle
        /// As `idle`, `slowAnswer` later: the "Opening…" sheet is up by then.
        case slow
        /// It runs, in `UITestGatewayFixture.projectTerminals`.
        case running
        /// As `running`, with one more terminal: another Mac added it while Batty was closed.
        case grown
        /// Its terminals ended with code 1, and nothing of it runs.
        case ended

        static let slowAnswer: DispatchTimeInterval = .seconds(3)
    }

    var secondServer = false
    /// An attached terminal keeps changing its title and writes how many it sent here.
    var titleCountFile: String?
    /// Where a test leaves requests for the stand-in to send and reads the answers
    /// (`UITestGatewayRequests`).
    var requestFolder: String?
    /// Nil: a server that is too old to keep Projects running.
    var projectRun: ProjectRun?
    /// The Project that `projectRun` is about, for what the server says without being asked for
    /// one: its list of running Projects, and the labels of the terminals.
    var projectID: String?

    init() {}

    init(environment: [String: String]) {
        secondServer = environment[Self.secondServerEnvVar] == "1"
        titleCountFile = environment[Self.titleCountFileEnvVar]
        requestFolder = environment[Self.requestFolderEnvVar].flatMap { $0.hasPrefix("/") ? $0 : nil }
        projectRun = environment[Self.projectRunEnvVar].flatMap(ProjectRun.init)
        projectID = environment[Self.projectIDEnvVar].flatMap(UUID.init).map { $0.uuidString.lowercased() }
    }
}

/// The stand-in server as this Mac's own Belfry, in which every Project already
/// runs in `terminals` terminals. Only beside a stand-in gateway.
nonisolated struct UITestOwnBelfry: Sendable, Equatable {
    static let environmentVar = "BATTY_UI_TEST_OWN_BELFRY_TERMINALS"
    let pin: String
    let terminals: Int

    init?(environment: [String: String]) {
        guard let scenario = UITestGateway.scenario(in: environment),
              let terminals = environment[Self.environmentVar].flatMap({ Int($0) }) else { return nil }
        pin = UITestGatewayFixture.pin(for: scenario)
        self.terminals = terminals
    }
}

/// Plays BattyGateway inside the app's own process for UI tests: each `open`
/// hands the client one end of a fresh socket pair and serves the other from
/// the scenario's fixture. Reads no Keychain, files or network.
nonisolated final class UITestGatewayChannelOpener: GatewayChannelOpening, @unchecked Sendable {
    let scenario: UITestGatewayScenario
    private let fixture: UITestGatewayFixture
    private let lock = NSLock()
    private var connections: [UITestGatewayConnection] = []

    init(scenario: UITestGatewayScenario, options: UITestGatewayOptions = UITestGatewayOptions()) {
        self.scenario = scenario
        fixture = UITestGatewayFixture(scenario: scenario, options: options)
    }

    func open(completion: @escaping @Sendable (Int32?, String?) -> Void) {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            completion(nil, "The UI-test stand-in gateway couldn't make a socket pair.")
            return
        }
        SIGPIPESuppression.apply(to: fds[0])
        SIGPIPESuppression.apply(to: fds[1])
        let connection = UITestGatewayConnection(fd: fds[1], fixture: fixture) { [weak self] ended in
            self?.lock.withLock { self?.connections.removeAll { $0 === ended } }
        }
        lock.withLock { connections.append(connection) }
        connection.start()
        completion(fds[0], nil)
    }
}

/// The stand-in server's state, shared by every connection of one opener.
nonisolated final class UITestGatewayFixture: @unchecked Sendable {
    static let deviceKeyHash = String(repeating: "d", count: 64)
    static let deviceName = "UITest Mac"
    static let serverName = "UITest Server"
    static let secondServerName = "UITest Two"
    static let secondServerPin = String(repeating: "9", count: 64)
    static let capabilities = [ServerCapability.streamIfUncontrolled, ServerCapability.terminalStatus]
    static let requestCapabilities = capabilities + [ServerCapability.clientRequests, ServerCapability.openLink]
    static let askingTerminal = "uitest-asking"
    static let workerTerminal = "uitest-worker"
    /// Of the running Project, by id, with the names that somebody gave them.
    static let projectTerminals = ["uitest-run-1": "Server", "uitest-run-2": "Tests", "uitest-run-3": "Added"]
    /// The one that `ProjectRun.grown` adds.
    static let addedElsewhere = (id: "uitest-run-4", name: "Elsewhere")
    static let runID = "uitest-run"
    static let me = TerminalCreator.device(name: deviceName, keyHash: deviceKeyHash)

    static func pin(for scenario: UITestGatewayScenario) -> String {
        switch scenario {
        case .disconnected: String(repeating: "1", count: 64)
        case .mixed: String(repeating: "2", count: 64)
        case .empty: String(repeating: "3", count: 64)
        case .startedFromTerminal: String(repeating: "4", count: 64)
        case .requests: String(repeating: "5", count: 64)
        }
    }

    let scenario: UITestGatewayScenario
    let options: UITestGatewayOptions
    let pin: String
    let server: GatewayPairedServer
    let serverInfo: ServerInfo
    /// A second paired server with no terminals (`UITestGatewayOptions.secondServer`).
    let second: GatewayPairedServer?
    let device: DeviceInfo
    private let lock = NSLock()
    private var terminals: [TerminalInfo]
    /// End Project came: its terminals have ended, and nothing runs.
    private var isRunEnded = false
    private var projectRun: UITestGatewayOptions.ProjectRun? { lock.withLock { isRunEnded } ? .idle : options.projectRun }
    /// Running on the first listing, `exited(code: 0)` after, so the app
    /// sees them end.
    private var endsAfterFirstListing: Set<String>

    init(scenario: UITestGatewayScenario, options: UITestGatewayOptions = UITestGatewayOptions(), now: Date = Date()) {
        self.scenario = scenario
        self.options = options
        pin = Self.pin(for: scenario)
        let capabilities = scenario == .requests ? Self.requestCapabilities : Self.capabilities
        let fixed = Date(timeIntervalSince1970: 1_780_000_000)
        second = options.secondServer ? GatewayPairedServer(
            pin: Self.secondServerPin, name: Self.secondServerName, pairedAt: fixed, lastConnectedAt: nil,
            addresses: [GatewayServerAddress(kind: .manual, host: "uitest-two.invalid", port: 4100)], lastWorkingAddress: nil,
            shortName: Self.secondServerName,
            details: GatewayServerDetails(serverVersion: "uitest", platform: nil, capabilities: Self.capabilities, learnedAt: fixed),
            isDefault: false) : nil
        server = GatewayPairedServer(
            pin: pin, name: Self.serverName, pairedAt: fixed, lastConnectedAt: nil,
            addresses: [GatewayServerAddress(kind: .manual, host: "uitest.invalid", port: 4100)], lastWorkingAddress: nil,
            shortName: Self.serverName,
            details: GatewayServerDetails(serverVersion: "uitest", platform: nil, capabilities: capabilities, learnedAt: fixed),
            isDefault: true)
        serverInfo = ServerInfo(name: Self.serverName, serverVersion: "uitest", keyHash: pin, capabilities: capabilities)
        device = DeviceInfo(deviceName: Self.deviceName, keyHash: Self.deviceKeyHash, permissions: ["controlOwn", "observeOthers", "observeLocal"])
        func terminal(_ id: String, age: TimeInterval, controller: String? = nil, controlledBy: TerminalCreator? = nil,
                      attention: TerminalAttention = .none, purpose: TerminalPurpose = .interactive,
                      command: String? = nil, client: String = BelfryTerminalTags.currentClientName, parent: String? = nil) -> TerminalInfo {
            TerminalInfo(id: id, title: id, workingDirectory: "/srv/uitest", command: command, createdAt: now.addingTimeInterval(-age),
                         lastOutputAt: now.addingTimeInterval(-age / 2), columns: 80, rows: 24,
                         controller: controller, controlledBy: controlledBy, creator: Self.me,
                         client: client, attention: attention, purpose: purpose, parent: parent)
        }
        switch scenario {
        case .disconnected:
            terminals = [terminal("uitest-disconnected", age: 600)]
            endsAfterFirstListing = []
        case .mixed:
            terminals = [
                terminal("uitest-needs-you", age: 900, attention: TerminalAttention(level: .question, reason: "Proceed?")),
                terminal("uitest-disconnected", age: 800),
                terminal("uitest-agent", age: 700, purpose: .agent),
                terminal("uitest-controlled-elsewhere", age: 600, controller: "Other Mac",
                         controlledBy: .device(name: "Other Mac", keyHash: String(repeating: "e", count: 64))),
                terminal("uitest-ended", age: 500),
            ]
            endsAfterFirstListing = ["uitest-ended"]
        case .empty:
            terminals = []
            endsAfterFirstListing = []
        case .startedFromTerminal:
            terminals = [terminal("uitest-started", age: 300, attention: TerminalAttention(level: .question, reason: "Proceed?"),
                                  client: "belfry", parent: "uitest-ended-parent")]
            endsAfterFirstListing = []
        case .requests:
            terminals = [
                terminal(Self.askingTerminal, age: 600),
                // As `belfry create --as-parent` makes it from the first one.
                terminal(Self.workerTerminal, age: 300, command: "claude --resume", client: "belfry", parent: Self.askingTerminal),
            ]
            endsAfterFirstListing = []
        }
        terminals += Self.members(of: options.projectRun).map { id, name in
            let labels = options.projectID.map { [ProjectRuns.projectLabel: $0, ProjectRuns.runLabel: Self.runID, ProjectRuns.slotLabel: Self.slot(id)] }
            return TerminalInfo(id: id, title: id, workingDirectory: "/srv/uitest", createdAt: now, columns: 80, rows: 24,
                                state: options.projectRun == .ended ? .exited(code: 1) : .running, creator: Self.me,
                                client: BelfryTerminalTags.currentClientName, labels: labels ?? [:], description: name)
        }
    }

    private static func slot(_ terminalID: String) -> String { "slot-\(terminalID)" }

    private static func members(of run: UITestGatewayOptions.ProjectRun?) -> [(id: String, name: String)] {
        let saved = projectTerminals.sorted { $0.key < $1.key }.map { (id: $0.key, name: $0.value) }
        return switch run {
        case .running, .ended: saved
        case .grown: saved + [addedElsewhere]
        case .unreachable, .idle, .slow, nil: []
        }
    }

    /// Every running Project, as `GET /v1/runs` has them.
    private var runs: GatewayResult {
        switch projectRun {
        case nil: return .failure(.belfry(.http(status: 404, message: "not found")))
        case .unreachable: return .failure(.transport(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost, message: "unreachable"))
        case .idle, .slow, .ended: return .success(.runs(RunList(runs: [])))
        case .running, .grown:
            let count = Self.members(of: options.projectRun).count
            return .success(.runs(RunList(runs: options.projectID.map {
                [RunSummary(id: Self.runID, projectId: $0, name: "UITest", state: .running, members: RunMemberCounts(total: count, running: count),
                            membersRevision: 1, arrangementRevision: 0)]
            } ?? [])))
        }
    }

    private func run(ofProject projectID: String) -> GatewayResult {
        switch projectRun {
        case nil:
            return .failure(.belfry(.http(status: 404, message: "not found")))
        case .unreachable:
            return .failure(.transport(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost, message: "unreachable"))
        case .idle, .slow, .ended:
            return .failure(.runRefused(RunRefusal(error: "no run", code: BelfryErrorCode.notFound)))
        case .running, .grown:
            let slots = Self.members(of: options.projectRun).map { id, name in
                RunSlot(slot: Self.slot(id), terminal: id, state: .running, title: name, creator: Self.me)
            }
            return .success(.run(RunStatus(
                id: Self.runID, projectId: projectID, state: .running, membersRevision: 1,
                snapshot: RunSnapshotSummary(name: "UITest", folder: "/srv/uitest", tabs: slots.count), slots: slots, connected: [],
                arrangementRevision: 0, startedAt: Date(timeIntervalSince1970: 1_780_000_000), startedBy: .local("uitest"))))
        }
    }

    func answer(_ call: GatewayCall) -> GatewayResult {
        if let second, call.target?.pin == second.pin {
            switch call {
            case .info: return .success(.info(ServerInfo(name: second.name, serverVersion: "uitest", keyHash: second.pin, capabilities: Self.capabilities)))
            case .device: return .success(.device(device))
            case .terminals: return .success(.terminals([]))
            case .terminalStatuses: return .success(.terminalStatuses([]))
            default: return .failure(.other("The second stand-in server doesn't answer \(call.kind)."))
            }
        }
        if let target = call.target, target.pin != pin {
            return .failure(.other("The UI-test stand-in gateway has no server \(target.pin)."))
        }
        switch call {
        case .servers:
            return .success(.servers([server] + [second].compactMap(\.self)))
        case .info:
            return .success(.info(serverInfo))
        case .device:
            return .success(.device(device))
        case .terminals(_, let labels):
            let listed = lock.withLock { () -> [TerminalInfo] in
                let listed = terminals
                for index in terminals.indices where endsAfterFirstListing.contains(terminals[index].id) {
                    terminals[index].state = .exited(code: 0)
                }
                endsAfterFirstListing.removeAll()
                return listed
            }
            return .success(.terminals(listed.filter { info in labels.allSatisfy { info.labels[$0.key] == $0.value } }))
        case .terminalStatuses:
            return .success(.terminalStatuses([]))
        case .run(_, let projectID):
            return run(ofProject: projectID)
        case .runs:
            return runs
        case .runEnd(_, let projectID, let revision, let named):
            guard case .success(.run(let run)) = run(ofProject: projectID) else { return run(ofProject: projectID) }
            guard named == nil || named == run.id else {
                return .failure(.runRefused(RunRefusal(error: "another run", code: BelfryErrorCode.conflict, reason: RunRefusal.Reason.otherRun)))
            }
            guard revision == run.membersRevision else {
                return .failure(.runRefused(RunRefusal(error: "members", code: BelfryErrorCode.conflict, reason: RunRefusal.Reason.members, revision: run.membersRevision)))
            }
            lock.withLock {
                isRunEnded = true
                for index in terminals.indices where terminals[index].labels[ProjectRuns.runLabel] == run.id { terminals[index].state = .exited(code: 0) }
            }
            return .success(.runEnded(RunEndResponse(state: .ended, membersRevision: revision, results: run.slots.map {
                RunEndResult(slot: $0.slot, terminal: $0.terminal, outcome: RunEndResult.ended)
            }, remaining: [])))
        case .rawOutput:
            return .success(.rawOutput(GatewayRawOutput(bytes: Data(), truncated: false)))
        case .networkChanged, .discoveryStart, .discoveryStop, .signOut, .setDefault, .streamFlush:
            return .success(.done)
        case .forget(_, let id):
            lock.withLock { terminals.removeAll { $0.id == id && $0.state != .running } }
            return .success(.done)
        case .terminate(_, let id):
            lock.withLock {
                for index in terminals.indices where terminals[index].id == id {
                    terminals[index].state = .exited(code: 0)
                    terminals[index].controller = nil
                    terminals[index].controlledBy = nil
                }
            }
            return .success(.done)
        default:
            return .failure(.other("The UI-test stand-in gateway doesn't answer \(call.kind)."))
        }
    }

    /// What the terminal calls itself. Two Tabs with one title couldn't be told apart.
    func title(ofTerminal id: String) -> String {
        scenario == .requests ? id : UITestGateway.readyTitle
    }

    enum Attach {
        case attached
        case gone
        case controlled(TerminalInfo)
    }

    /// A controller attach takes control as Belfry does, unless
    /// `ifUncontrolled` and another client holds it.
    func attach(_ open: GatewayStreamOpen) -> Attach {
        guard open.target.pin == pin else { return .gone }
        return lock.withLock {
            guard let index = terminals.firstIndex(where: { $0.id == open.terminalID }),
                  terminals[index].state == .running else { return .gone }
            guard open.role == .controller else { return .attached }
            let info = terminals[index]
            let heldElsewhere = (info.controller != nil || info.controlledBy != nil) && !info.isControlled(byDevice: Self.deviceKeyHash)
            if heldElsewhere, open.ifUncontrolled { return .controlled(info) }
            terminals[index].controller = Self.deviceName
            terminals[index].controlledBy = Self.me
            return .attached
        }
    }

    func releaseControl(terminalID: String) {
        lock.withLock {
            for index in terminals.indices where terminals[index].id == terminalID && terminals[index].isControlled(byDevice: Self.deviceKeyHash) {
                terminals[index].controller = nil
                terminals[index].controlledBy = nil
            }
        }
    }
}

/// One channel to the app. All state lives on `queue`.
nonisolated final class UITestGatewayConnection: @unchecked Sendable {
    private struct Stream {
        var terminalID: String
        var role: TerminalRole
        var accepts: [String]
    }

    private let fd: Int32
    private let fixture: UITestGatewayFixture
    private let onEnded: @Sendable (UITestGatewayConnection) -> Void
    private let queue = DispatchQueue(label: "co.sstools.Batty.UITestGateway")
    private var readSource: DispatchSourceRead?
    private var writer: GatewaySocketWriter?
    private var decoder = GatewayFrameDecoder()
    private var streams: [UInt64: Stream] = [:]
    private var ended = false
    private var titleTimers: [any DispatchSourceTimer] = []
    private var requests: UITestGatewayRequests?

    init(fd: Int32, fixture: UITestGatewayFixture, onEnded: @escaping @Sendable (UITestGatewayConnection) -> Void) {
        self.fd = fd
        self.fixture = fixture
        self.onEnded = onEnded
    }

    func start() {
        queue.async { [self] in
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            // Both the read source and the writer must finish cancelling first.
            let closer = DescriptorCloser(fd: fd, holders: 2)
            writer = GatewaySocketWriter(fd: fd, queue: queue, onCancelled: { closer.release() }) { [weak self] in
                self?.end()
            }
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in self?.readAvailable() }
            source.setCancelHandler { closer.release() }
            readSource = source
            source.resume()
            if let folder = fixture.options.requestFolder {
                requests = UITestGatewayRequests(folder: URL(filePath: folder, directoryHint: .isDirectory), queue: queue) { [weak self] in
                    self?.sendRequests()
                }
            }
        }
    }

    private func readAvailable() {
        guard !ended else { return }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        if count < 0, errno == EAGAIN || errno == EINTR { return }
        guard count > 0, let frames = try? decoder.append(Data(buffer[0..<count])) else {
            end()
            return
        }
        for frame in frames {
            guard !ended, let message = try? GatewayMessage(frame: frame) else { continue }
            handle(message)
        }
    }

    private func handle(_ message: GatewayMessage) {
        switch message {
        case .hello:
            let key = GatewayKeyInfo(protection: .software, fallbackReason: nil, pin: UITestGatewayFixture.deviceKeyHash)
            send(.helloAck(GatewayHelloAck(protocolVersion: GatewayProtocolVersion.current, gatewayVersion: "uitest", pid: getpid(), key: .ready(key), readsRawOutput: true, takesRunCalls: true, confirmsSends: true)))
        case .request(let request):
            if case .run = request.call, fixture.options.projectRun == .slow {
                queue.asyncAfter(deadline: .now() + UITestGatewayOptions.ProjectRun.slowAnswer) { [weak self] in
                    guard let self, !ended else { return }
                    send(.response(GatewayResponse(id: request.id, result: fixture.answer(request.call))))
                }
                return
            }
            send(.response(GatewayResponse(id: request.id, result: fixture.answer(request.call))))
        case .streamOpen(let open):
            openStream(open)
        case .streamData(let streamID, let data):
            guard let stream = streams[streamID], let frame = try? StreamFrame(decoding: data) else { return }
            streamFrame(frame, stream: stream, streamID: streamID)
        case .streamClose(let close):
            guard let stream = streams.removeValue(forKey: close.streamID) else { return }
            if stream.role == .controller { fixture.releaseControl(terminalID: stream.terminalID) }
        case .dataOpen(let open):
            send(.dataEnded(GatewayDataEnded(subscriptionID: open.subscriptionID, reason: .failed(.other("not served by the UI-test stand-in")))))
        default:
            break
        }
    }

    private func openStream(_ open: GatewayStreamOpen) {
        switch fixture.attach(open) {
        case .gone:
            send(.streamEnded(GatewayStreamEnded(streamID: open.streamID, reason: .gone, terminal: nil)))
        case .controlled(let info):
            send(.streamEnded(GatewayStreamEnded(streamID: open.streamID, reason: .controlled, terminal: info)))
        case .attached:
            streams[open.streamID] = Stream(terminalID: open.terminalID, role: open.role, accepts: open.accepts)
            let title = fixture.title(ofTerminal: open.terminalID)
            for frame: StreamFrame in [
                .geometry(TerminalGrid(columns: 80, rows: 24)),
                .replay(Data(UITestGateway.replayScreen(title: title).utf8)),
                .replayEnd,
                .metadata(TerminalMetadata(title: title)),
            ] {
                send(.streamData(streamID: open.streamID, frame: frame.encoded()))
            }
            animateTitle(streamID: open.streamID)
            sendRequests()
        }
    }

    /// Sends what waits in the folder for a terminal that this connection serves. The rest stays
    /// there, for the stream that comes later.
    private func sendRequests() {
        guard !ended, let requests else { return }
        for (file, item) in requests.waiting() {
            guard let streamID = streams.first(where: { $0.value.terminalID == item.terminal && $0.value.role == .controller })?.key else { continue }
            requests.remove(file)
            switch item.what {
            case .request(let request, let holds):
                // As Belfry: only a client that listed the kind is asked.
                guard streams[streamID]?.accepts.contains(request.token) == true else {
                    requests.record(ClientRequestReply(id: request.id, answer: .unsupported))
                    continue
                }
                if request.proceed != true, request.cancelled != true { requests.tokensToProceed[request.id] = holds ? nil : request.token }
                send(.streamData(streamID: streamID, frame: StreamFrame.clientRequest(request).encoded()))
            case .drop:
                streams[streamID] = nil
                fixture.releaseControl(terminalID: item.terminal)
                send(.streamEnded(GatewayStreamEnded(streamID: streamID, reason: .failed(.transport(domain: "UITestGateway", code: 0, message: "dropped by the UI test")), terminal: nil)))
            }
        }
    }

    /// Ten titles a second, about what a working agent sends: in the terminal's output, which
    /// names the Tab, and in the server's metadata, as a real server sends both. How many were sent goes
    /// to the file, so a test can wait for titles instead of time.
    private func animateTitle(streamID: UInt64) {
        guard let countFile = fixture.options.titleCountFile else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        var count = 0
        timer.setEventHandler { [weak self] in
            guard let self, !ended, streams[streamID] != nil else { return }
            count += 1
            try? Data(String(count).utf8).write(to: URL(filePath: countFile), options: .atomic)
            let title = "remote-title-\(count)"
            send(.streamData(streamID: streamID, frame: StreamFrame.output(Data("\u{1B}]2;\(title)\u{07}".utf8)).encoded()))
            send(.streamData(streamID: streamID, frame: StreamFrame.metadata(TerminalMetadata(title: title)).encoded()))
        }
        timer.schedule(deadline: .now(), repeating: .milliseconds(100))
        timer.resume()
        titleTimers.append(timer)
    }

    private func streamFrame(_ frame: StreamFrame, stream: Stream, streamID: UInt64) {
        let reply: [StreamFrame]
        switch frame {
        case .input(let data), .sequencedInput(_, let data):
            if stream.role == .controller { requests?.recordInput(data, terminal: stream.terminalID) }
        case .clientReply(let answer):
            requests?.record(answer)
        default:
            break
        }
        switch frame {
        case .clientReply(let answer) where answer.answer == .received:
            let token = requests?.tokensToProceed.removeValue(forKey: answer.id)
            reply = token.map { [.clientRequest(ClientRequest(id: answer.id, token: $0, proceed: true))] } ?? []
        case .input(let data):
            reply = stream.role == .controller ? [.output(data)] : [.error("observers can't send input")]
        case .sequencedInput(let seq, let data):
            reply = stream.role == .controller ? [.output(data), .inputAck(seq: seq)] : [.error("observers can't send input")]
        case .resize(let grid):
            reply = [.geometry(grid)]
        default:
            reply = []
        }
        for frame in reply {
            send(.streamData(streamID: streamID, frame: frame.encoded()))
        }
    }

    private func send(_ message: GatewayMessage) {
        writer?.enqueue(message.encoded())
    }

    private func end() {
        guard !ended else { return }
        ended = true
        for stream in streams.values where stream.role == .controller {
            fixture.releaseControl(terminalID: stream.terminalID)
        }
        streams.removeAll()
        titleTimers.forEach { $0.cancel() }
        titleTimers.removeAll()
        requests?.stop()
        requests = nil
        writer?.cancel()
        writer = nil
        readSource?.cancel()
        readSource = nil
        logger.info("UI-test stand-in gateway: a channel closed")
        onEnded(self)
    }
}

/// The folder a UI test and the stand-in share. The test writes `<name>.send` or `<name>.drop`,
/// whole and at once; the stand-in takes it, and writes `<request id>.<answer>` with the answer's
/// body and `<terminal>.input` with all that was typed into the terminal. Used on `queue` only.
nonisolated final class UITestGatewayRequests: @unchecked Sendable {
    struct Item: Decodable {
        enum What {
            /// `holds`: the test sends `proceed` itself, or never.
            case request(ClientRequest, holds: Bool)
            /// The server's connection to the terminal is lost.
            case drop
        }

        let terminal: String
        let what: What

        private enum CodingKeys: String, CodingKey { case terminal, request, hold }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            terminal = try container.decode(String.self, forKey: .terminal)
            what = if let request = try container.decodeIfPresent(ClientRequest.self, forKey: .request) {
                .request(request, holds: try container.decodeIfPresent(Bool.self, forKey: .hold) ?? false)
            } else {
                .drop
            }
        }
    }

    private let folder: URL
    private var source: (any DispatchSourceFileSystemObject)?
    private var input: [String: Data] = [:]
    /// The requests that go on once the app has said `received`, and their kind.
    var tokensToProceed: [String: String] = [:]

    init?(folder: URL, queue: DispatchQueue, onChange: @escaping @Sendable () -> Void) {
        self.folder = folder
        let descriptor = Darwin.open(folder.path, O_EVTONLY | O_CLOEXEC)
        guard descriptor >= 0 else {
            logger.error("UI-test stand-in gateway: no request folder at \(folder.path, privacy: .public)")
            return nil
        }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: .write, queue: queue)
        source.setEventHandler(handler: onChange)
        source.setCancelHandler { Darwin.close(descriptor) }
        self.source = source
        source.resume()
    }

    func stop() {
        source?.cancel()
        source = nil
    }

    /// In the order of their names.
    func waiting() -> [(file: URL, item: Item)] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { ["send", "drop"].contains($0.pathExtension) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { file in
                guard let data = try? Data(contentsOf: file) else { return nil }
                guard let item = try? JSONDecoder().decode(Item.self, from: data) else {
                    logger.error("UI-test stand-in gateway: can't read \(file.lastPathComponent, privacy: .public)")
                    return nil
                }
                return (file, item)
            }
    }

    func remove(_ file: URL) {
        try? FileManager.default.removeItem(at: file)
    }

    func record(_ reply: ClientRequestReply) {
        write(Data((reply.body ?? "").utf8), to: "\(reply.id).\(reply.answer.rawValue)")
    }

    func recordInput(_ data: Data, terminal: String) {
        input[terminal, default: Data()].append(data)
        write(input[terminal] ?? Data(), to: "\(terminal).input")
    }

    private func write(_ data: Data, to name: String) {
        try? data.write(to: folder.appending(path: name), options: .atomic)
    }
}
