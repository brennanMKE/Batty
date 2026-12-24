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
}

nonisolated enum UITestGateway {
    static let scenarioEnvVar = "BATTY_UI_TEST_FAKE_GATEWAY"
    /// `QuitConfirmation.testModeEnvVar`, readable off the main actor.
    static let testModeEnvVar = "BATTY_UI_TEST_MODE"
    static let readyTitle = "uitest-remote-ready"
    /// The first row ends in an OSC 8 file link, columns 20 to 59.
    static let replayScreen = "\u{1B}]2;uitest-remote-ready\u{07}uitest-remote-ready "
        + "\u{1B}]8;;file:///srv/uitest/a%20b.txt\u{1B}\\\(String(repeating: "osc8-link-", count: 4))\u{1B}]8;;\u{1B}\\\r\n$ "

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

    var secondServer = false
    /// An attached terminal keeps changing its title and writes how many it sent here.
    var titleCountFile: String?

    init() {}

    init(environment: [String: String]) {
        secondServer = environment[Self.secondServerEnvVar] == "1"
        titleCountFile = environment[Self.titleCountFileEnvVar]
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
    static let me = TerminalCreator.device(name: deviceName, keyHash: deviceKeyHash)

    static func pin(for scenario: UITestGatewayScenario) -> String {
        switch scenario {
        case .disconnected: String(repeating: "1", count: 64)
        case .mixed: String(repeating: "2", count: 64)
        case .empty: String(repeating: "3", count: 64)
        case .startedFromTerminal: String(repeating: "4", count: 64)
        }
    }

    let options: UITestGatewayOptions
    let pin: String
    let server: GatewayPairedServer
    let serverInfo: ServerInfo
    /// A second paired server with no terminals (`UITestGatewayOptions.secondServer`).
    let second: GatewayPairedServer?
    let device: DeviceInfo
    private let lock = NSLock()
    private var terminals: [TerminalInfo]
    /// Running on the first listing, `exited(code: 0)` after, so the app
    /// sees them end.
    private var endsAfterFirstListing: Set<String>

    init(scenario: UITestGatewayScenario, options: UITestGatewayOptions = UITestGatewayOptions(), now: Date = Date()) {
        self.options = options
        pin = Self.pin(for: scenario)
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
            details: GatewayServerDetails(serverVersion: "uitest", platform: nil, capabilities: Self.capabilities, learnedAt: fixed),
            isDefault: true)
        serverInfo = ServerInfo(name: Self.serverName, serverVersion: "uitest", keyHash: pin, capabilities: Self.capabilities)
        device = DeviceInfo(deviceName: Self.deviceName, keyHash: Self.deviceKeyHash, permissions: ["controlOwn", "observeOthers", "observeLocal"])
        func terminal(_ id: String, age: TimeInterval, controller: String? = nil, controlledBy: TerminalCreator? = nil,
                      attention: TerminalAttention = .none, purpose: TerminalPurpose = .interactive,
                      client: String = BelfryTerminalTags.currentClientName, parent: String? = nil) -> TerminalInfo {
            TerminalInfo(id: id, title: id, workingDirectory: "/srv/uitest", createdAt: now.addingTimeInterval(-age),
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
        case .rawOutput:
            return .success(.rawOutput(GatewayRawOutput(bytes: Data(), truncated: false)))
        case .networkChanged, .discoveryStart, .discoveryStop, .signOut, .setDefault:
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
            send(.helloAck(GatewayHelloAck(protocolVersion: GatewayProtocolVersion.current, gatewayVersion: "uitest", pid: getpid(), key: .ready(key), readsRawOutput: true)))
        case .request(let request):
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
            streams[open.streamID] = Stream(terminalID: open.terminalID, role: open.role)
            for frame: StreamFrame in [
                .geometry(TerminalGrid(columns: 80, rows: 24)),
                .replay(Data(UITestGateway.replayScreen.utf8)),
                .replayEnd,
                .metadata(TerminalMetadata(title: UITestGateway.readyTitle)),
            ] {
                send(.streamData(streamID: open.streamID, frame: frame.encoded()))
            }
            animateTitle(streamID: open.streamID)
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
        writer?.cancel()
        writer = nil
        readSource?.cancel()
        readSource = nil
        logger.info("UI-test stand-in gateway: a channel closed")
        onEnded(self)
    }
}
