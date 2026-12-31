// RemoteServerModesTests.swift

@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
@testable import HostProtocol
import Testing

/// A reply that lost older output, from a server that says which modes the
/// terminal was in where it starts (`ReplayPosition.restore`).
nonisolated struct RemoteServerModesTests {
    typealias Base = RemoteTerminalBridgeFixtures
    typealias Harness = Base.Harness
    static let grid = Base.grid
    static let esc = "\u{1B}"
    static let gap = String(decoding: RemoteTerminalBridge.gapPrefix, as: UTF8.self)
    /// As Belfry writes it for a full-screen editor.
    static let editor = "\(esc)[?1049h\(esc)[?2004h\(esc)[?1002h\(esc)[?1006h"

    static func reply(_ open: FakeRemoteChannel.Open, _ text: String, start: UInt64, restore: String? = nil, truncated: Bool = true) {
        let data = Data(text.utf8)
        open.events(.frame(.replayPosition(ReplayPosition(
            start: start, end: start + UInt64(data.count), truncated: truncated, droppedBytes: truncated ? start - (open.since ?? 0) : 0, restore: restore))))
        open.events(.frame(.replay(data)))
        open.events(.frame(.replayEnd))
    }

    /// The last replay the surface got, and from where it was marked unseen.
    static func drawn(_ harness: Harness) throws -> (text: String, unseenFrom: Int?) {
        switch try #require(harness.sink.calls.last) {
        case .replay(let data): return (String(decoding: data, as: UTF8.self), nil)
        case .unseenReplay(let data, let offset): return (String(decoding: data, as: UTF8.self), offset)
        case let other:
            Issue.record("no replay but \(other)")
            return ("", nil)
        }
    }

    /// The modes of a new terminal that gets `text`.
    static func modes(_ text: String) -> OutputModeTracker {
        var tracker = OutputModeTracker()
        tracker.feed(Data(text.utf8))
        return tracker
    }

    static func on(_ tracker: OutputModeTracker) -> [Int] { tracker.modes.filter(\.value).keys.sorted() }

    /// Live in `program`, then away while output is lost.
    private func away(after program: String, request: RemoteTerminalRequest = .attach(terminalID: "t1", role: .controller), followed: Bool = true, handedOver: Bool = false) async throws -> (Harness, FakeRemoteChannel.Open) {
        let harness = Harness(request: request)
        if followed { harness.channel.offer([ServerCapability.streamModes], handedOver: handedOver) }
        let first = try await harness.start()
        first.replay(program)
        harness.bridge.reattach(role: harness.bridge.snapshot.role ?? .controller)
        let second = try await harness.nextOpen()
        #expect(second.since == UInt64(program.utf8.count))
        harness.sink.reset()
        return (harness, second)
    }

    // MARK: - The first attach

    @Test func aFirstAttachIsPutIntoTheModesBeforeTheReplay() async throws {
        let harness = Harness()
        let open = try await harness.start()
        Self.reply(open, "text", start: 100, restore: Self.editor)
        let text = try Self.drawn(harness).text
        #expect(text.hasSuffix("text"))
        #expect(text.components(separatedBy: "\(Self.esc)[?1049h").count == 2, "once")
        let modes = Self.modes(String(text.dropLast(4)))
        #expect(modes.alternateScreenActive)
        #expect(Self.on(modes) == [1002, 1006, 2004])
        #expect(harness.sink.calls.count == 2)
    }

    @Test func restoreIsNotCountedAsOutput() async throws {
        let harness = Harness()
        let open = try await harness.start()
        Self.reply(open, "text", start: 100, restore: Self.editor)
        open.events(.frame(.output(Data("more".utf8))))
        harness.bridge.reattach(role: .controller)
        #expect(try await harness.nextOpen().since == 108)
    }

    /// The program leaves the alternate screen within the reply.
    @Test func aModeSwitchedOffWithinTheReplyIsOff() async throws {
        let harness = Harness()
        let open = try await harness.start()
        Self.reply(open, "text\(Self.esc)[?1049l\(Self.esc)[?1002l$ ", start: 100, restore: Self.editor)
        let modes = Self.modes(try Self.drawn(harness).text)
        #expect(!modes.alternateScreenActive)
        #expect(Self.on(modes) == [1006, 2004])
        #expect(harness.bridge.persistedModes == Self.offset(modes.savedModes, by: harness))
    }

    /// `saved` with the offset the bridge counts, which has 100 bytes in front.
    private static func offset(_ saved: SavedTerminalModes?, by harness: Harness) -> SavedTerminalModes? {
        guard let saved, let mine = harness.bridge.persistedModes else { return nil }
        return SavedTerminalModes(
            modes: saved.modes, lastMouseEventMode: saved.lastMouseEventMode, lastMouseFormatMode: saved.lastMouseFormatMode, alternateScreen: saved.alternateScreen,
            alternateScreenEnteredAt: nil, mainKitty: saved.mainKitty, alternateKitty: saved.alternateKitty, usesKitty: saved.usesKitty, modifyOtherKeys: saved.modifyOtherKeys, offset: mine.offset)
    }

    // MARK: - Only modes

    /// What a server sends in place of modes never reaches the terminal.
    @Test(arguments: [false, true])
    func onlyModesAreTaken(afterAGap: Bool) async throws {
        let esc = Self.esc
        let hostile = "typed\r\n\(esc)]0;title\u{07}\(esc)]52;c;b2xk\u{07}\(esc)]52;c;?\u{07}\(esc)[c\(esc)[6n\(esc)[?2004$p\(esc)[?2026h\(esc)[?69h\(esc)[2J"
            + "\(esc)P+q544e\(esc)\\\(esc)_Ga=q;QUJD\(esc)\\\(esc)[?u\(esc)[>q\u{05}\(esc)[?2004h\(esc)]0;open"
        let (harness, open) = try await away(after: "$ ")
        if !afterAGap { harness.bridge.reattach(role: .controller) }
        let used = afterAGap ? open : try await harness.nextOpen()
        harness.sink.reset()
        Self.reply(used, "text", start: 100, restore: hostile)
        let hostileText = try Self.drawn(harness).text
        // The same bytes as for a server that names the one mode in it.
        let (other, clean) = try await away(after: "$ ")
        Self.reply(clean, "text", start: 100, restore: "\(esc)[?2004h")
        #expect(try Self.drawn(other).text == hostileText)
        for foreign in ["typed", "title", "b2xk", "[c", "[6n", "$p", "2026h", "?69h", "[2J", "+q", "_G", "?u", ">q", "\u{05}", "open"] {
            #expect(!hostileText.contains(foreign), "\(foreign)")
        }
    }

    @Test func aRestoreThatStopsInsideASequenceSwallowsNothing() async throws {
        let harness = Harness()
        let open = try await harness.start()
        Self.reply(open, "hello", start: 100, restore: "\(Self.esc)[?2004h\(Self.esc)[?10")
        let text = try Self.drawn(harness).text
        #expect(text.hasSuffix("hello"))
        open.events(.frame(.output(Data("6h".utf8))))
        #expect(Self.on(OutputModeTracker(try #require(harness.bridge.persistedModes))) == [2004])
    }

    // MARK: - Saved modes

    private func reopened(saved: String, start: UInt64, restore: String?, followed: Bool = true, handedOver: Bool = false, text: String = "text") async throws -> Harness {
        let channel = FakeRemoteChannel()
        channel.reply(Base.serving([Base.info()], capabilities: Base.offered))
        if followed { channel.offer([ServerCapability.streamModes], handedOver: handedOver) }
        let harness = Harness(request: .restore(terminalID: "t1", savedRole: .controller), channel: channel, savedModes: Self.modes(saved).savedModes)
        let open = try await harness.start()
        #expect(open.since == 0)
        Self.reply(open, text, start: start, restore: restore)
        return harness
    }

    @Test func restoreWinsOverSavedModes() async throws {
        let harness = try await reopened(saved: "\(Self.esc)[?1000h\(Self.esc)[?1006h\(Self.esc)[?7l", start: 100, restore: "\(Self.esc)[?2004h")
        let modes = Self.modes(try Self.drawn(harness).text)
        #expect(Self.on(modes) == [2004])
        #expect(modes.modes[7] == false, "a mode that the server doesn't follow")
    }

    @Test func modesThatWentOffWhileBattyWasClosedAreOff() async throws {
        let harness = try await reopened(saved: Self.editor, start: 100, restore: nil)
        let modes = Self.modes(try Self.drawn(harness).text)
        #expect(Self.on(modes).isEmpty)
        #expect(!modes.alternateScreenActive)
    }

    // MARK: - A terminal from an older server

    /// An agent's modes, set once at its start under a server that didn't follow them.
    static let agent = "\(esc)[?2004h\(esc)[?1000h\(esc)[?1006h\(esc)[>1u"
    /// What the server says that has the terminal now: nothing, or only a mode set since.
    static let partial: [String?] = [nil, "\(esc)[?1h"]

    private func isAgent(_ modes: OutputModeTracker, _ restore: String?, _ comment: Comment? = nil) {
        #expect(Self.on(modes) == (restore == nil ? [] : [1]) + [1000, 1006, 2004], comment)
        #expect(modes.mainKitty.entries == [0, 1], comment)
    }

    @Test(arguments: partial)
    func aHandedOverTerminalKeepsItsModesAfterAGap(restore: String?) async throws {
        let (harness, open) = try await away(after: Self.agent, handedOver: true)
        Self.reply(open, "text", start: 900, restore: restore)
        isAgent(Self.modes(Self.agent + (try Self.drawn(harness).text)), restore, "the terminal")
        isAgent(OutputModeTracker(try #require(harness.bridge.persistedModes)), restore, "known")
        // And once more, by what is known now.
        harness.bridge.reattach(role: .controller)
        Self.reply(try await harness.nextOpen(), "text", start: 1900, restore: restore)
        isAgent(OutputModeTracker(try #require(harness.bridge.persistedModes)), restore, "a second gap")
    }

    @Test func aHandedOverTerminalKeepsItsModesWithNothingLost() async throws {
        let (harness, open) = try await away(after: Self.agent, handedOver: true)
        Self.reply(open, "text", start: UInt64(Self.agent.utf8.count), truncated: false)
        #expect(harness.sink.calls == [.unseenReplay(Data("text".utf8), from: 0)])
        isAgent(OutputModeTracker(try #require(harness.bridge.persistedModes)), nil)
    }

    /// Batty relaunched, or its Tab reopened.
    @Test(arguments: partial)
    func aHandedOverTerminalKeepsItsSavedModes(restore: String?) async throws {
        let harness = try await reopened(saved: Self.agent, start: 100, restore: restore, handedOver: true)
        isAgent(Self.modes(try Self.drawn(harness).text), restore)
        isAgent(OutputModeTracker(try #require(harness.bridge.persistedModes)), restore)
    }

    /// The same Tab with a new surface, which draws everything again.
    @Test(arguments: partial)
    func aNewSurfaceOfAHandedOverTerminalGetsItsModes(restore: String?) async throws {
        let harness = Harness()
        harness.channel.offer([ServerCapability.streamModes], handedOver: true)
        let first = try await harness.start()
        first.replay(Self.agent)
        harness.bridge.surfaceAttached()
        harness.bridge.surfaceAttached()
        harness.bridge.reattach(role: .controller)
        let open = try await harness.nextOpen()
        #expect(open.since == 0)
        Self.reply(open, "text", start: 900, restore: restore)
        let text = try Self.drawn(harness).text
        #expect(text.hasPrefix("\(Self.esc)c"))
        isAgent(Self.modes(text), restore)
    }

    /// Nobody can tell a first attach what was set before. What it sees from
    /// then on stays, also after a gap that the server is silent about.
    @Test(arguments: partial)
    func aFirstAttachToAHandedOverTerminalKeepsWhatItSees(restore: String?) async throws {
        let harness = Harness()
        harness.channel.offer([ServerCapability.streamModes], handedOver: true)
        let open = try await harness.start()
        Self.reply(open, "text", start: 100, restore: restore)
        #expect(Self.on(Self.modes(try Self.drawn(harness).text)) == (restore == nil ? [] : [1]))
        open.events(.frame(.output(Data(Self.agent.utf8))))
        harness.bridge.reattach(role: .controller)
        Self.reply(try await harness.nextOpen(), "text", start: 900)
        isAgent(OutputModeTracker(try #require(harness.bridge.persistedModes)), restore)
    }

    @Test(arguments: partial)
    func anUnshownTabOfAHandedOverTerminalKeepsItsModes(restore: String?) async throws {
        let harness = RemoteTerminalBridgeListenTests.Harness(savedModes: Self.modes(Self.agent).savedModes)
        harness.channel.offer([ServerCapability.streamModes], handedOver: true)
        let open = try await harness.listen()
        Self.reply(open, "text", start: 100, restore: restore)
        isAgent(OutputModeTracker(try #require(harness.bridge.persistedModes)), restore)
        harness.show()
        Self.reply(try await harness.nextOpen(), "xt", start: 102, restore: restore)
        guard case .replay(let data)? = harness.sink.calls.last else {
            Issue.record("no replay in \(harness.sink.calls)")
            return
        }
        isAgent(Self.modes(String(decoding: data, as: UTF8.self)), restore, "shown")
    }

    /// Belfry 0271: an empty word is a word, whoever started the terminal.
    @Test func anEmptyRestoreSwitchesEverythingOff() async throws {
        let (harness, open) = try await away(after: Self.agent, handedOver: true)
        Self.reply(open, "text", start: 900, restore: "")
        let modes = Self.modes(Self.agent + (try Self.drawn(harness).text))
        #expect(Self.on(modes).isEmpty)
        #expect(modes.mainKitty.entries == [0])
        let reopened = try await reopened(saved: Self.agent, start: 100, restore: "", handedOver: true)
        #expect(Self.on(Self.modes(try Self.drawn(reopened).text)).isEmpty)
    }

    /// Batty saw the modes change within what the server still has, and that
    /// is newer than what the server says of its first byte.
    @Test(arguments: partial)
    func newerSavedModesOfAHandedOverTerminalStay(restore: String?) async throws {
        let program = "\(Self.esc)[?1004h\(Self.esc)[?1h" + String(repeating: "x", count: 100) + "\(Self.esc)[?1l" + Self.editor
        let harness = try await reopened(saved: program, start: 50, restore: restore, handedOver: true, text: String(program.dropFirst(50)) + "text")
        let modes = Self.modes(try Self.drawn(harness).text)
        #expect(Self.on(modes) == [1002, 1004, 1006, 2004])
        #expect(modes.alternateScreenActive)
    }

    // MARK: - A gap

    @Test func aModeSwitchedOffInTheGapIsOff() async throws {
        for restore in ["\(Self.esc)[?2004h", "", nil] {
            let program = "\(Self.esc)[?1h\(Self.esc)=\(Self.esc)[?9h\(Self.esc)[?1000h\(Self.esc)[?1002h\(Self.esc)[?1003h\(Self.esc)[?1004h\(Self.esc)[?1005h\(Self.esc)[?1006h\(Self.esc)[?1015h\(Self.esc)[?1016h\(Self.esc)[?2004h\(Self.esc)[>1u\(Self.esc)[>4;2m"
            let (harness, open) = try await away(after: program)
            Self.reply(open, "$ ", start: 900, restore: restore)
            let modes = Self.modes(program + (try Self.drawn(harness).text))
            #expect(Self.on(modes) == (restore?.isEmpty == false ? [2004] : []), "\(restore ?? "nothing")")
            #expect(modes.mainKitty.entries == [0])
            #expect(modes.modifyOtherKeys == 0)
            #expect(OutputModeTracker(try #require(harness.bridge.persistedModes)).modes[1000] == false)
        }
    }

    /// The history stays, and what is drawn is marked new from its first byte on.
    @Test func aGapIsNotAReset() async throws {
        let (harness, open) = try await away(after: "$ vi\(Self.editor)")
        Self.reply(open, "$ x", start: 900, restore: "\(Self.esc)[?2004h")
        let (text, unseenFrom) = try Self.drawn(harness)
        #expect(!text.contains("\(Self.esc)c"))
        #expect(harness.sink.calls.count == 1, "nothing queued is dropped")
        let left = try #require(text.range(of: "\(Self.esc)[?1049l")), cleared = try #require(text.range(of: Self.gap)), pasted = try #require(text.range(of: "\(Self.esc)[?2004h"))
        #expect(left.upperBound <= cleared.lowerBound && cleared.upperBound <= pasted.lowerBound)
        #expect(unseenFrom == text.utf8.count - 3)
    }

    @Test func aProgramThatStillHasTheAlternateScreenKeepsWhatIsBehindIt() async throws {
        let (harness, open) = try await away(after: "$ vi\(Self.editor)")
        Self.reply(open, "text", start: 900, restore: Self.editor)
        let text = try Self.drawn(harness).text
        #expect(!text.contains("1049"))
        #expect(!text.contains("[?47"))
    }

    /// The connection drops again in the middle of the reply: the next one is
    /// joined to what the surface has, not to the reply that never reached it.
    @Test func aReplyThatBreaksOffChangesNothing() async throws {
        let (harness, open) = try await away(after: Self.editor)
        open.events(.frame(.replayPosition(ReplayPosition(start: 900, end: 910, truncated: true, droppedBytes: 1, restore: nil))))
        open.events(.frame(.replay(Data("\(Self.esc)[?1h".utf8))))
        #expect(Self.on(OutputModeTracker(try #require(harness.bridge.persistedModes))) == [1002, 1006, 2004])
        harness.bridge.reattach(role: .controller)
        let next = try await harness.nextOpen()
        #expect(next.since == UInt64(Self.editor.utf8.count))
        #expect(harness.sink.calls.isEmpty)
        Self.reply(next, "$ ", start: 950, restore: "\(Self.esc)[?1004h")
        let text = try Self.drawn(harness).text
        #expect(Self.on(Self.modes(Self.editor + text)) == [1004])
        #expect(!Self.modes(Self.editor + text).alternateScreenActive)
    }

    /// Offsets that no output has would overflow with the first byte counted.
    @Test(arguments: [(UInt64.max, UInt64.max), (UInt64(Int64.max), UInt64.max), (50, 40)])
    func aPositionThatCannotBeIsIgnored(start: UInt64, end: UInt64) async throws {
        let (harness, open) = try await away(after: "$ ")
        open.events(.frame(.replayPosition(ReplayPosition(start: start, end: end, truncated: true, droppedBytes: 1, restore: Self.editor))))
        open.events(.frame(.replay(Data("text".utf8))))
        open.events(.frame(.replayEnd))
        open.events(.frame(.output(Data("more".utf8))))
        #expect(harness.sink.calls.last == .receive(Data("more".utf8)))
        harness.bridge.reattach(role: .controller)
        #expect(try await harness.nextOpen().since == 0, "as from a server that says nothing about the place")

        let unshown = RemoteTerminalBridgeListenTests.Harness()
        let listened = try await unshown.listen()
        listened.events(.frame(.replayPosition(ReplayPosition(start: start, end: end, truncated: true, droppedBytes: 1))))
        listened.events(.frame(.replay(Data("text".utf8))))
        listened.events(.frame(.replayEnd))
        guard case .live = unshown.connection else {
            Issue.record("\(unshown.connection)")
            return
        }
    }

    // MARK: - As before

    /// A resume that continues what the Tab has carries every change itself.
    @Test func aContinuedReplyIgnoresIt() async throws {
        let (harness, open) = try await away(after: Self.editor)
        Self.reply(open, "text", start: UInt64(Self.editor.utf8.count), restore: "\(Self.esc)[?1049h", truncated: false)
        #expect(harness.sink.calls == [.unseenReplay(Data("text".utf8), from: 0)])
    }

    /// A server that isn't known to follow modes, and a helper that would have dropped what it said.
    @Test(arguments: [false, true])
    func noRestoreStaysAsToday(olderHelper: Bool) async throws {
        let program = "$ \(Self.esc)[?1000h"
        let harness = Harness()
        if olderHelper {
            harness.channel.offer([ServerCapability.streamModes])
            harness.channel.setStatus(.connected(GatewayHelloAck(protocolVersion: GatewayProtocolVersion.current, gatewayVersion: "t", pid: 1, key: GatewayChannelFixtures.readyKey)))
        }
        let first = try await harness.start()
        first.replay(program)
        harness.bridge.reattach(role: .controller)
        harness.sink.reset()
        Self.reply(try await harness.nextOpen(), "text", start: 900)
        #expect(harness.sink.calls == [.unseenReplay(Data((Self.gap + "text").utf8), from: Self.gap.utf8.count)])
        #expect(Self.on(OutputModeTracker(try #require(harness.bridge.persistedModes))) == [1000])

        let restored = try await reopened(saved: Self.editor, start: 100, restore: nil, followed: false)
        #expect(Self.on(Self.modes(try Self.drawn(restored).text)) == [1002, 1006, 2004])
    }

    // MARK: - An observer

    @Test func aFullScreenProgramIsDrawnOnTheAlternateScreen() async throws {
        let harness = Harness(request: .attach(terminalID: "t1", role: .observer))
        let open = try await harness.start()
        let controller = TerminalGrid(columns: 132, rows: 43)
        open.events(.frame(.geometry(controller)))
        Self.reply(open, "text", start: 100, restore: Self.editor)
        #expect(harness.sink.calls.isEmpty, "held for the grid")
        open.events(.frame(.output(Data("live".utf8))))
        harness.bridge.handleResize(controller)
        guard case .replay(let data)? = harness.sink.calls.dropFirst().first else {
            Issue.record("no replay in \(harness.sink.calls)")
            return
        }
        let modes = Self.modes(String(decoding: data, as: UTF8.self))
        #expect(modes.alternateScreenActive)
        #expect(Self.on(modes) == [1002, 1006, 2004])
        #expect(harness.sink.calls.last == .receive(Data("live".utf8)))
        harness.bridge.handleWrite(Data("x".utf8))
        #expect(open.handle.sent.buffered.isEmpty)
        harness.bridge.reattach(role: .observer)
        #expect(try await harness.nextOpen().since == 108)
    }

    // MARK: - A Tab that isn't shown yet

    @Test(arguments: [editor, "", nil])
    func anUnshownTabKnowsTheRestoredModes(restore: String?) async throws {
        let harness = RemoteTerminalBridgeListenTests.Harness(savedModes: Self.modes("\(Self.esc)[?1000h").savedModes)
        harness.channel.offer([ServerCapability.streamModes])
        let open = try await harness.listen()
        Self.reply(open, "text\(Self.esc)[?1002l", start: 100, restore: restore)
        open.events(.frame(.output(Data("\(Self.esc)[?1004h".utf8))))
        let modes = OutputModeTracker(try #require(harness.bridge.persistedModes))
        #expect(Self.on(modes) == (restore == Self.editor ? [1004, 1006, 2004] : [1004]))
        #expect(modes.alternateScreenActive == (restore == Self.editor))
        #expect(harness.bridge.persistedModes?.offset == 120)
        #expect(harness.sink.calls.isEmpty)

        // Its first showing fetches the history with a second stream, which starts later still.
        harness.show()
        let history = try await harness.nextOpen()
        Self.reply(history, "\(Self.esc)[?1004h", start: 112, restore: restore)
        guard case .replay(let data)? = harness.sink.calls.last else {
            Issue.record("no replay in \(harness.sink.calls)")
            return
        }
        let shown = Self.modes(String(decoding: data, as: UTF8.self))
        #expect(shown.alternateScreenActive == (restore == Self.editor))
        #expect(shown.modes[1004] == true)
        #expect(data.suffix(8) == Data("\(Self.esc)[?1004h".utf8) || restore == nil)
    }

    /// Its next stream continues what it has read.
    @Test(arguments: [editor, "", nil])
    func anUnshownTabsContinuedReplyChangesNoMode(restore: String?) async throws {
        let harness = RemoteTerminalBridgeListenTests.Harness()
        harness.channel.offer([ServerCapability.streamModes])
        let program = "\(Self.esc)[?1000h$ "
        let next = try await harness.reopened(try await harness.listening(program))
        #expect(next.since == UInt64(program.utf8.count))
        Self.reply(next, "\(Self.esc)[?1004h", start: UInt64(program.utf8.count), restore: restore, truncated: false)
        let modes = OutputModeTracker(try #require(harness.bridge.persistedModes))
        #expect(Self.on(modes) == [1000, 1004])
        #expect(!modes.alternateScreenActive)
    }
}
