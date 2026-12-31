// InputLossModelTests.swift

@testable import BattyHostTerminals
@testable import BattySystemSupport
@testable import BattyHostTestSupport
import BattyHostCore
import Darwin
import Foundation
import HostProtocol
import Testing

/// Random typing through a real `HostClient` and a real `HostSupervisor`,
/// while the connection between them is lost at any byte, again before the
/// answer, with the old connection's rest arriving late, and with the helper
/// replaced meanwhile. Whatever happens, the shell gets what was typed in
/// order and never twice, and no Return runs a line that lost a piece before
/// the user was told and stopped once (#1272).
nonisolated struct InputLossModelTests {
    @Test(arguments: 1...60)
    func whatWasTypedArrivesInOrderAndOnce(seed: Int) async throws {
        try await InputLossModel(seed: UInt64(seed)).run()
    }
}

/// What the user types. Every key is a character of its own, so a repeated or
/// a moved one shows.
private nonisolated struct Typist {
    enum Item: Equatable {
        case text(Unicode.Scalar)
        case controlC
        case enter
    }

    struct Typed {
        var item: Item
        /// For Return: the line that the user ends with it.
        var line: [Item] = []
        /// The user was told of the last loss, and stopped once since then.
        var wasStopped: Bool
    }

    static let pasteStart = String(decoding: BracketedPasteScanner.start, as: UTF8.self)
    static let pasteEnd = String(decoding: BracketedPasteScanner.end, as: UTF8.self)
    static let report = "\u{1B}[I"

    var rng: SplitMix
    /// Either: Ctrl-C drops what a shell that isn't reading has waiting.
    let typesControlC: Bool
    private(set) var typed: [Typed] = []
    private(set) var hasPasted = false
    private(set) var hasTypedControlC = false
    private var line: [Item] = []
    private var isPasting = false
    private var restOfPaste: [String] = []
    private var nextKey: UInt32 = 0x4E00

    init(rng: SplitMix) {
        self.rng = rng
        typesControlC = Bool.random(using: &self.rng)
    }

    private mutating func key() -> String {
        defer { nextKey += 1 }
        return String(Unicode.Scalar(nextKey)!)
    }

    mutating func next(large: Bool = false) -> String {
        if !restOfPaste.isEmpty { return restOfPaste.removeFirst() }
        if large, !typesControlC {
            restOfPaste = [key() + String(repeating: ".", count: 12_000), Self.pasteEnd]
            hasPasted = true
            return Self.pasteStart
        }
        switch Int.random(in: 0..<100, using: &rng) {
        case ..<55: return key()
        case ..<62: return key() + key()
        case ..<82: return line.isEmpty ? key() : "\r"
        case ..<86: return key() + "\r"
        case ..<91: return Self.report
        case ..<95 where typesControlC:
            hasTypedControlC = true
            return "\u{03}"
        default:
            hasPasted = true
            restOfPaste = [key() + "\r" + key(), Self.pasteEnd]
            return Self.pasteStart
        }
    }

    /// Not for a write that was kept back: the user has to make it again.
    mutating func record(_ text: String, wasStopped: Bool) {
        for item in Self.items(text, isPasting: &isPasting) {
            typed.append(Typed(item: item, line: item == .enter ? line : [], wasStopped: wasStopped))
            if case .text = item { line.append(item) } else { line = [] }
        }
    }

    /// Without the paste's markers and the reports, which may go missing.
    static func items(_ text: String, isPasting: inout Bool) -> [Item] {
        var items: [Item] = []
        var rest = text.replacingOccurrences(of: report, with: "").unicodeScalars[...]
        while let scalar = rest.first {
            if rest.starts(with: pasteStart.unicodeScalars) {
                isPasting = true
                rest = rest.dropFirst(pasteStart.unicodeScalars.count)
                continue
            }
            if rest.starts(with: pasteEnd.unicodeScalars) {
                isPasting = false
                rest = rest.dropFirst(pasteEnd.unicodeScalars.count)
                continue
            }
            rest = rest.dropFirst()
            switch scalar {
            case "\r" where !isPasting: items.append(.enter)
            case "\u{03}" where !isPasting: items.append(.controlC)
            default: items.append(.text(scalar))
            }
        }
        return items
    }

    /// Nil when `shell` is what it may be.
    func fault(in shell: String) -> String? {
        var isPasting = false
        var line: [Item] = []
        var position = 0
        let items = Self.items(shell, isPasting: &isPasting)
        for (index, item) in items.enumerated() {
            guard let match = typed[position...].firstIndex(where: { $0.item == item }) else {
                return "item \(index), \(item), came twice or in the wrong place"
            }
            position = match + 1
            if case .text = item {
                line.append(item)
                continue
            }
            if item == .enter {
                // Returns look alike: it is any of those before the next text.
                let next = items[index...].first { if case .text = $0 { true } else { false } }
                let end = next.flatMap { next in typed[match...].firstIndex { $0.item == next } } ?? typed.count
                guard let own = typed[match..<end].firstIndex(where: { $0.item == .enter && ($0.line == line || $0.wasStopped) }) else {
                    return "item \(index): a line ran as \(line), typed as \(typed[match].line)"
                }
                position = own + 1
            }
            line = []
        }
        return nil
    }

    func isAll(_ shell: String) -> Bool {
        var isPasting = false
        return Self.items(shell, isPasting: &isPasting) == typed.map(\.item)
    }
}

private nonisolated final class InputLossModel: @unchecked Sendable {
    private struct Missing: Error {
        var what: String
    }

    private var rng: SplitMix
    private var typist: Typist
    private let clock = TestClock()
    private let opener = ScriptedOpener([.connect])
    private let client: HostClient
    private let transport: HostSocketTransport
    private let events = AsyncMailbox<TransportEvent>()
    private let status = AsyncMailbox<HostClient.Status>()
    private let id = UUID()

    /// All of them: the first one holds the shell's end.
    private var harnesses = [SupervisorHarness()]
    private var harness: SupervisorHarness { harnesses[harnesses.count - 1] }
    private var helperPID: pid_t = 4242
    /// It neither reads nor sends the new fields.
    private var isOlder: Bool
    private var hasShell = false

    /// The helper's end of the app's socket, and the app's end of the
    /// helper's. The test carries the bytes between them.
    private var near: TestFrameClient?
    private var far: TestFrameClient?
    /// Read from the app and not given to the helper.
    private var pending: [HostMessage] = []
    /// Lost connections whose rest arrives late.
    private var late: [(far: TestFrameClient, rest: Data)] = []

    /// What was done, for a failure.
    private var steps: [String] = []
    private var losses = 0
    private var mustBeExact: Bool
    private var wasStopped = false
    private var idle = 0.0

    init(seed: UInt64) {
        rng = SplitMix(s: seed)
        typist = Typist(rng: SplitMix(s: seed &* 7919))
        isOlder = Int.random(in: 0..<3, using: &rng) == 0
        mustBeExact = !isOlder
        client = HostClient(opener: opener, clock: clock, helloTimeout: TestBounds.hangGuard, protocolVersion: HostProtocolVersion.current, retry: .standard)
        transport = HostSocketTransport(client: client)
    }

    private func chance(_ percent: Int) -> Bool { Int.random(in: 0..<100, using: &rng) < percent }

    func run() async throws {
        let status = status, events = events
        client.observeStatus { status.put($0) }
        client.start()
        try await connect()
        transport.start(sessionID: id, spec: SupervisorHarness.spec(), xpixel: 0, ypixel: 0) { events.put($0) }
        var isAnswered = !chance(30)
        try await open(answers: isAnswered)
        for _ in 0..<6 {
            if isAnswered {
                try await type(upTo: 6)
                if chance(30) { try await beat() }
                try await type(upTo: 3)
            } else {
                // Before the first answer the app sends what is typed.
                try await type(upTo: 4)
            }
            try await lose()
            await typeUnconnected(upTo: 3)
            try await connect()
            isAnswered = !chance(25)
            try await open(answers: isAnswered)
            await typeUnconnected(upTo: isAnswered ? 0 : 2)
            if !isAnswered {
                try await loseUnanswered()
                await typeUnconnected(upTo: 2)
                #expect(await clock.waitForSleepers(2))
                await clock.advance(by: .seconds(2))
                idle += 2
                try await connect()
                try await open(answers: true)
                isAnswered = true
            }
        }
        try await type(upTo: 6)
        transport.sendInput(Data("|".utf8))
        try await barrier()
        forward()
        guard let shell = harnesses[0].spawner.shell(0), let text = await FakeShellReader.read(fd: shell.shellFD, until: "|") else { throw Missing(what: "shell") }
        let received = String(text.dropLast())
        #expect(harnesses.map(\.spawner.spawned.count).reduce(0, +) == 1)
        #expect(typist.fault(in: received) == nil, "\(steps.joined(separator: " · ")) → \(received.debugDescription)")
        if losses == 0, !typist.hasTypedControlC { #expect(typist.isAll(received)) }
        if mustBeExact, !typist.hasPasted { #expect(losses == 0) }
        for end in [near, far] + late.map(\.far) { end?.close() }
    }

    // MARK: - Typing

    private func write(_ text: String) async {
        let isTyped = text != Typist.report
        if isTyped {
            if idle >= 3 { wasStopped = true }
            idle = 0
        }
        transport.sendInput(Data(text.utf8))
        await settle()
        if await takeEvents() > 0 {
            steps.append("kept back \(text.prefix(8).debugDescription)")
            wasStopped = true
        } else {
            steps.append(text.prefix(8).debugDescription)
            typist.record(text, wasStopped: wasStopped)
        }
    }

    private func typeUnconnected(upTo count: Int) async {
        for _ in 0..<Int.random(in: 0...count, using: &rng) { await write(typist.next()) }
    }

    private func type(upTo count: Int) async throws {
        await typeUnconnected(upTo: count)
        try await barrier()
        if chance(60) { forward() }
    }

    /// The helper answers a heartbeat, which confirms what went before it.
    private func beat() async throws {
        forward()
        guard let near, let far else { throw Missing(what: "connection") }
        #expect(await clock.waitForSleepers(1))
        await clock.advance(by: .seconds(5))
        idle += 5
        guard await near.next() == .heartbeat else { throw Missing(what: "heartbeat") }
        steps.append("heartbeat")
        let typesAfterIt = chance(50)
        if typesAfterIt { await write(typist.next()) }
        far.send(.heartbeat)
        guard await far.next(where: { $0 == .heartbeat }) != nil else { throw Missing(what: "answer") }
        near.send(.heartbeat)
        try await barrier()
    }

    // MARK: - The connection

    private func settle() async {
        await withCheckedContinuation { continuation in client.queue.async { continuation.resume() } }
    }

    /// Returns how often the Tab was told of missing input.
    private func takeEvents() async -> Int {
        var told = 0
        for _ in events.buffered.indices {
            if await events.next() == .inputLost { told += 1 }
        }
        return told
    }

    /// The app has read all that was sent to it, and what it wrote is in
    /// `pending`.
    private func barrier() async throws {
        guard let near else { throw Missing(what: "connection") }
        let answered = AsyncMailbox<Void>()
        client.listSessions { _ in answered.put(()) }
        while true {
            guard let message = await near.next() else { throw Missing(what: "list") }
            if message == .listSessions { break }
            pending.append(message)
        }
        near.send(.sessions([]))
        guard await answered.next() != nil else { throw Missing(what: "answered list") }
    }

    private func forward() {
        for message in pending { far?.send(message) }
        pending = []
    }

    private func connect() async throws {
        guard let near = await opener.helpers.next(), case .hello? = await near.next() else { throw Missing(what: "hello") }
        self.near = near
        near.send(.helloAck(HostHelloAck(protocolVersion: HostProtocolVersion.current, helperVersion: "test", helperPID: helperPID)))
        guard await status.next(where: { if case .connected = $0 { true } else { false } }) != nil else { throw Missing(what: "connected") }
    }

    /// Carries the `create` or `attach` over, and the answer back.
    private func open(answers: Bool) async throws {
        guard let near, let request = await near.next(), let far = await harness.connectedClient() else { throw Missing(what: "request") }
        self.far = far
        let isCreate = if case .create = request { true } else { false }
        far.send(isOlder ? request.asOlder : request)
        var answer: [HostMessage] = []
        if isCreate {
            guard let created = await far.next(where: { if case .created = $0 { true } else { false } }) else { throw Missing(what: "created") }
            answer.append(created)
        }
        if !isCreate || hasShell {
            guard let attached = await far.next(where: { if case .attached = $0 { true } else { false } }) else { throw Missing(what: "attached") }
            answer.append(attached)
        }
        if !hasShell { makeRoom() }
        hasShell = true
        for (old, rest) in late {
            old.sendRaw(rest)
            #expect(await old.settle().isEmpty)
            await close(old)
        }
        late = []
        guard answers else { return }
        for message in answer { near.send(isOlder ? message.asOlder : message) }
        try await barrier()
        let told = await takeEvents()
        steps.append("open older=\(isOlder) told=\(told)")
        if told > 0 {
            losses += 1
            wasStopped = false
            idle = 0
        }
    }

    /// The shell reads only at the end. What waited in a helper would be
    /// written by it and by the one that takes over: here both live on.
    private func makeRoom() {
        guard let shell = harness.spawner.shell(0) else { return }
        var size: Int32 = 1024 * 1024
        for fd in [shell.shellFD, shell.masterFD] {
            for option in [SO_SNDBUF, SO_RCVBUF] { setsockopt(fd, SOL_SOCKET, option, &size, socklen_t(MemoryLayout<Int32>.size)) }
        }
    }

    private func close(_ far: TestFrameClient) async {
        far.close()
        _ = await harness.event { $0 == .clientClosed }
    }

    /// The helper gets any number of the bytes that are on their way.
    private func lose() async throws {
        guard let near, let far else { throw Missing(what: "connection") }
        if chance(25) {
            // The app's socket doesn't take everything.
            near.pauseReading()
            for index in 0..<4 { await write(typist.next(large: index == 0)) }
        }
        let bytes = pending.reduce(into: Data()) { $0.append($1.encoded()) }
        pending = []
        let cut = Int.random(in: 0...bytes.count, using: &rng)
        steps.append("lose, \(cut) of \(bytes.count) bytes arrive")
        far.sendRaw(bytes.prefix(cut))
        near.close()
        if chance(50) {
            late.append((far, Data(bytes.dropFirst(cut))))
        } else {
            await close(far)
            if chance(40) { try await replaceHelper() }
        }
        try await reattaching()
    }

    private func loseUnanswered() async throws {
        guard let near, let far else { throw Missing(what: "connection") }
        steps.append("lose unanswered")
        near.close()
        await close(far)
        try await reattaching()
    }

    private func reattaching() async throws {
        guard await events.next(where: { $0 == .reattaching }) != nil else { throw Missing(what: "reattaching") }
    }

    /// The helper hands its shells over, as itself or as a new process; an
    /// older one without the count.
    private func replaceHelper() async throws {
        let old = harness.supervisor
        var state = try old.sync { try old.exportHandoff() }
        for index in state.sessions.indices {
            state.sessions[index].masterFD = dup(state.sessions[index].masterFD)
            if chance(25) {
                state.sessions[index].inputStream = nil
                state.sessions[index].inputReceived = nil
                mustBeExact = false
            }
        }
        if chance(40) {
            helperPID += 1
            mustBeExact = false
        }
        steps.append("replaced pid=\(helperPID) knows=\(state.sessions.map { $0.inputReceived != nil })")
        isOlder = false
        let next = SupervisorHarness()
        next.supervisor.sync { next.supervisor.resume(from: state, fdControl: RecordingFDControl()) }
        harnesses.append(next)
    }
}

private nonisolated extension HostMessage {
    /// As a helper from before #1272 reads or writes it.
    var asOlder: HostMessage {
        switch self {
        case .create(var create):
            create.inputStream = nil
            return .create(create)
        case .created(let id, let pid, _): return .created(sessionID: id, pid: pid)
        case .attach(let id, _): return .attach(sessionID: id)
        case .attached(var info):
            info.inputReceived = nil
            return .attached(info)
        default: return self
        }
    }
}
