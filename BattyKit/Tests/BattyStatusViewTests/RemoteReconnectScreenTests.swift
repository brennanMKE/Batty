// RemoteReconnectScreenTests.swift

@testable import BattyHostTestSupport
import AppKit
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import GhosttyTerminal
import HostProtocol
import Testing

/// What the real libghostty surface shows and answers after a remote Tab
/// reconnects: a screen Batty kept is joined to the reply, never rebuilt.
@MainActor
@Suite(.serialized)
struct RemoteReconnectScreenTests {
    /// What a program like Claude Code sets once, at its start.
    nonisolated static let modes = Data("\u{1B}[?2004h\u{1B}[?1000h\u{1B}[?1006h\u{1B}[>1u".utf8)
    nonisolated static let query = Data("\u{1B}[?2004$p\u{1B}[?1006$p\u{1B}[?u".utf8)
    nonisolated static let modesOn = ["ESC[?2004;1$y", "ESC[?1006;1$y", "ESC[?1u"]

    /// A Tab with a real surface over a scripted channel, and every byte the
    /// server has printed.
    final class Hosted {
        let channel = FakeRemoteChannel()
        let bridge: RemoteTerminalBridge
        let session: InMemoryTerminalSession
        let window: NSWindow
        let view: AppTerminalView
        let state: TerminalViewState
        var printed = Data()

        init(role: TerminalRole = .controller, request: RemoteTerminalRequest? = nil, savedModes: SavedTerminalModes? = nil, beforeShown: (FakeRemoteChannel, RemoteTerminalBridge) async throws -> Void = { _, _ in }) async throws {
            (bridge, session) = RemoteTerminalBridge.makeLive(
                tabID: UUID(), server: RemoteTerminalBridgeFixtures.server, request: request ?? .attach(terminalID: "t1", role: role),
                channel: channel, clock: TestClock(), savedModes: savedModes, onStateChange: { _ in })
            // The surface sends its size as soon as it is there.
            try await beforeShown(channel, bridge)
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800), styleMask: [.borderless], backing: .buffered, defer: true)
            window.contentView = NSView(frame: window.contentLayoutRect)
            // The 800 by 600 pixels a new libghostty surface has: any other
            // size reaches its terminal 25 ms later, on its IO thread, while
            // output is drawn.
            let scale = window.backingScaleFactor
            view = AppTerminalView(frame: NSRect(x: 0, y: 0, width: 800 / scale, height: 600 / scale))
            state = TerminalViewState(controller: TerminalController())
            view.delegate = state
            view.configuration = TerminalSurfaceOptions(backend: .inMemory(session))
            view.controller = state.controller
            window.contentView?.addSubview(view)
            let state = state
            await awaitTerminalStatePublish(maxTurns: 200) { state.surfaceSize != nil }
            try #require(state.surfaceSize != nil, "no surface in the unit host")
            channel.reply(RemoteTerminalBridgeFixtures.serving([RemoteTerminalBridgeFixtures.info()], capabilities: nil))
            bridge.surfaceAttached()
            bridge.start()
            bridge.handleResize(RemoteTerminalBridgeFixtures.grid)
        }

        /// A Tab from before a relaunch that has listened to `heard`, all that was
        /// printed, and is shown now; and the stream it listened on.
        static func shown(afterHearing heard: Data) async throws -> (Hosted, FakeRemoteChannel.Open) {
            var own: FakeRemoteChannel.Open?
            let hosted = try await Hosted(request: .restore(terminalID: "t1", savedRole: .controller)) { channel, bridge in
                let mine = RemoteTerminalBridgeFixtures.info(client: BelfryTerminalTags.currentClientName)
                channel.reply(RemoteTerminalBridgeFixtures.serving([mine], capabilities: RemoteTerminalBridgeFixtures.offered))
                bridge.start()
                bridge.listen { _ in }
                let open = try #require(await channel.opens.next())
                await bridge.pendingAttach?.value
                open.replay("")
                open.events(.frame(.output(heard)))
                own = open
            }
            hosted.printed = heard
            return (hosted, try #require(own))
        }

        func tearDown() {
            bridge.close()
            view.controller = nil
            view.removeFromSuperview()
            window.contentView = nil
        }

        /// The next open, once the bridge has its handle: events sent from
        /// here on are handled before the call returns.
        func nextOpen() async throws -> FakeRemoteChannel.Open {
            let open = try #require(await channel.opens.next())
            await bridge.pendingAttach?.value
            return open
        }

        /// The first attach, to a terminal that has printed nothing yet.
        func firstOpen() async throws -> FakeRemoteChannel.Open {
            let open = try await nextOpen()
            reply(open, start: 0)
            return open
        }

        func output(_ data: Data, on open: FakeRemoteChannel.Open) {
            printed.append(data)
            var offset = 0
            while offset < data.count {
                let end = min(offset + 16384, data.count)
                open.events(.frame(.output(data.subdata(in: offset ..< end))))
                offset = end
            }
        }

        /// The server's reply: everything printed from `start` on.
        func reply(_ open: FakeRemoteChannel.Open, start: Int, truncated: Bool = false, restore: String? = nil) {
            let dropped = truncated ? UInt64(start) - (open.since ?? 0) : 0
            open.events(.frame(.replayPosition(ReplayPosition(start: UInt64(start), end: UInt64(printed.count), truncated: truncated, droppedBytes: dropped, restore: restore))))
            let body = Data(printed.dropFirst(start))
            if !body.isEmpty { open.events(.frame(.replay(body))) }
            open.events(.frame(.replayEnd))
        }

        /// A drop during which the server printed `missed`.
        func reconnect(missed: Data = Data()) async throws -> FakeRemoteChannel.Open {
            bridge.reattach(role: .controller)
            let open = try await nextOpen()
            #expect(open.since == UInt64(printed.count))
            printed.append(missed)
            return open
        }

        func screen() throws -> [String] {
            #expect(session.waitForPendingOutput())
            return try #require(session.readViewportText()).components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        }

        /// The first lines of the scrollback. Read directly: a scroll runs on
        /// Ghostty's IO thread some time after it is asked for.
        func top() throws -> [String] {
            #expect(session.waitForPendingOutput())
            return try #require(state.surface?.readScreenText()).components(separatedBy: "\n").prefix(40).map { $0.trimmingCharacters(in: .whitespaces) }
        }

        /// Scrollback and screen, with the space a line starts with.
        func allLines() throws -> [String] {
            #expect(session.waitForPendingOutput())
            return try #require(state.surface?.readScreenText()).components(separatedBy: "\n").map { line in
                String(line.reversed().drop { $0 == " " }.reversed())
            }
        }

        /// The surface's answers to `query`, sent as live output on `open`.
        func answers(on open: FakeRemoteChannel.Open) async -> [String] {
            output(RemoteReconnectScreenTests.query, on: open)
            var answers: [String] = []
            for part in ["[?2004;", "[?1006;", "u"] {
                let frame = await open.handle.sent.next { RemoteReconnectScreenTests.text($0)?.contains(part) == true }
                answers.append(frame.flatMap(RemoteReconnectScreenTests.text) ?? "nil")
            }
            return answers
        }
    }

    nonisolated static func text(_ frame: StreamFrame) -> String? {
        switch frame {
        case .input(let data), .sequencedInput(_, let data):
            String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\u{1B}", with: "ESC")
        default: nil
        }
    }

    /// Colored lines `L0`, `L1`, …: many bytes for each visible line.
    nonisolated static func history(bytes: Int) -> Data {
        let paint = (0 ..< 24).map { "\u{1B}[38;2;\($0);10;20mab" }.joined()
        var data = Data()
        var index = 0
        while data.count < bytes {
            data.append(Data("L\(index) \(paint)\u{1B}[0m\r\n".utf8))
            index += 1
        }
        return data
    }

    nonisolated static func lines(_ prefix: String, _ count: Int) -> Data {
        Data((0 ..< count).map { "\(prefix)\($0)\r\n" }.joined().utf8)
    }

    /// Batty reopened after a program printed so much that the server lost
    /// the sequences that set its modes.
    private func restored(_ program: Data) async throws -> (Hosted, FakeRemoteChannel.Open) {
        let before = try await Hosted()
        let first = try await before.firstOpen()
        before.output(program + Self.history(bytes: 1_200_000), on: first)
        let saved = try #require(before.bridge.persistedModes)
        let printed = before.printed
        before.tearDown()
        let hosted = try await Hosted(request: .restore(terminalID: "t1", savedRole: .controller), savedModes: saved)
        hosted.printed = printed
        #expect(hosted.bridge.persistedModes == saved)
        let open = try await hosted.nextOpen()
        #expect(open.since == 0)
        hosted.reply(open, start: Self.start(of: printed), truncated: true)
        return (hosted, open)
    }

    /// The first showing of a Tab that listened (#1253), with the end of its
    /// history anywhere in the output: the screen is what one stream would draw,
    /// and only questions that nobody has answered are answered.
    @Test func aTabShownOnTheStreamItListenedOnHasTheWholeScreen() async throws {
        let text = Data("one é\r\n\u{1B}[32mtwo 世\u{1B}[0m 😀\r\nthree".utf8)
        for end in stride(from: 0, through: text.count, by: 4) {
            for arrived in [0, max(0, end - 3), min(text.count, end + 3)] {
                let (hosted, own) = try await Hosted.shown(afterHearing: Self.modes)
                defer { hosted.tearDown() }
                let history = try await hosted.nextOpen()
                hosted.output(text.prefix(arrived), on: own)
                hosted.printed = Self.modes + text.prefix(end)
                hosted.reply(history, start: 0)
                hosted.output(Data(text.dropFirst(arrived)), on: own)
                #expect(try hosted.screen().prefix(3) == ["one é", "two 世 😀", "three"], "\(end), \(arrived)")
                #expect(own.handle.closed.buffered.isEmpty)
                #expect(await hosted.answers(on: own) == Self.modesOn)
            }
        }
    }

    /// Any use of the clipboard fails a test (`GeneralPasteboardGuard`).
    @Test func aRestoredTabLeavesTheClipboardAlone() async throws {
        let copy = Data("\u{1B}]52;c;b2xk\u{07}\u{1B}]1337;Copy=:b2xk\u{07}".utf8)
        let hosted = try await Hosted(request: .restore(terminalID: "t1", savedRole: .controller))
        defer { hosted.tearDown() }
        hosted.printed = Data("one\r\n".utf8) + copy + Data("two\r\n".utf8) + copy + Data("three".utf8)
        let open = try await hosted.nextOpen()
        hosted.reply(open, start: 0)
        hosted.output(Data("\u{1B}]2;live title\u{07}".utf8), on: open)
        #expect(hosted.session.waitForPendingOutput())
        hosted.state.controller.tick()
        await awaitTerminalStatePublish { hosted.state.title == "live title" }
        #expect(hosted.state.title == "live title")
        #expect(try hosted.screen().prefix(3) == ["one", "two", "three"])
    }

    @Test func aRestoredTabGetsItsModesBack() async throws {
        let (hosted, open) = try await restored(Self.modes)
        defer { hosted.tearDown() }
        #expect(await hosted.answers(on: open) == Self.modesOn)
        #expect(hosted.bridge.snapshot.missedOutput == nil)
        #expect(hosted.bridge.persistedModes?.offset == UInt64(Self.modes.count))
    }

    @Test func kittyFlagsPoppedAfterARestoreReturnToTheOuterProgram() async throws {
        let (hosted, open) = try await restored(Self.modes + Data("\u{1B}[>5u".utf8))
        defer { hosted.tearDown() }
        #expect(await hosted.answers(on: open).last == "ESC[?5u")
        hosted.output(Data("\u{1B}[<u".utf8), on: open)
        #expect(await hosted.answers(on: open).last == "ESC[?1u")
    }

    /// What BattyHost's replay asserts gives a fresh surface each screen's
    /// kitty flags and pushes, though the ring lost them.
    @Test func theTrackersReplayRestoresTheKittyFlagsOfBothScreens() async throws {
        let hosted = try await Hosted()
        defer { hosted.tearDown() }
        let stream = Data("\u{1B}[=2u\u{1B}[>1u\u{1B}[?2004h\u{1B}[?1006h\u{1B}[?1049h\u{1B}[>5u\u{1B}[>7u\u{1B}[<u".utf8) + Self.lines("vim", 60)
        var tracker = OutputModeTracker()
        tracker.feed(stream)
        hosted.printed = tracker.replay(of: Data(stream.suffix(100)))
        let open = try await hosted.firstOpen()
        #expect(await hosted.answers(on: open) == ["ESC[?2004;1$y", "ESC[?1006;1$y", "ESC[?5u"])
        hosted.output(Data("\u{1B}[<u".utf8), on: open)
        #expect(await hosted.answers(on: open).last == "ESC[?0u")
        hosted.output(Data("\u{1B}[?1049l".utf8), on: open)
        #expect(await hosted.answers(on: open).last == "ESC[?1u")
        hosted.output(Data("\u{1B}[<u".utf8), on: open)
        #expect(await hosted.answers(on: open).last == "ESC[?2u")
    }

    /// Belfry keeps the last 1 MiB and cuts it at a line.
    static func start(of printed: Data) -> Int {
        let kept = printed.suffix(1 << 20)
        return kept.firstIndex(of: 0x0A)! + 1 - printed.startIndex
    }

    /// The reply starts before `since`, as from a helper that doesn't know `resume`.
    @Test func reconnectWithNothingMissedKeepsModesAndHistory() async throws {
        let hosted = try await Hosted()
        defer { hosted.tearDown() }
        let first = try await hosted.firstOpen()
        hosted.output(Self.modes + Self.history(bytes: 1_500_000), on: first)
        #expect(await hosted.answers(on: first) == Self.modesOn)
        let screen = try hosted.screen()
        #expect(try hosted.top().first?.hasPrefix("L0 ") == true)
        let second = try await hosted.reconnect()
        hosted.reply(second, start: Self.start(of: hosted.printed))
        #expect(hosted.bridge.snapshot.missedOutput == nil)
        #expect(try hosted.screen() == screen)
        #expect(try hosted.top().first?.hasPrefix("L0 ") == true)
        #expect(await hosted.answers(on: second) == Self.modesOn)
    }

    @Test func reconnectWithAnEmptyTailKeepsModesAndHistory() async throws {
        let hosted = try await Hosted()
        defer { hosted.tearDown() }
        let first = try await hosted.firstOpen()
        hosted.output(Self.modes + Self.lines("L", 200), on: first)
        let screen = try hosted.screen()
        let second = try await hosted.reconnect()
        hosted.reply(second, start: hosted.printed.count)
        #expect(try hosted.screen() == screen)
        #expect(try hosted.top().first == "L0")
        #expect(await hosted.answers(on: second) == Self.modesOn)
    }

    @Test func missedOutputIsAppendedOnce() async throws {
        let hosted = try await Hosted()
        defer { hosted.tearDown() }
        let first = try await hosted.firstOpen()
        hosted.output(Self.lines("before", 3), on: first)
        let second = try await hosted.reconnect(missed: Self.lines("missed", 3))
        hosted.reply(second, start: 0)
        hosted.output(Self.lines("after", 2), on: second)
        #expect(try hosted.screen().filter { !$0.isEmpty } == ["before0", "before1", "before2", "missed0", "missed1", "missed2", "after0", "after1"])
    }

    @Test func aCharacterCutByTheDropIsDrawnWhole() async throws {
        let hosted = try await Hosted()
        defer { hosted.tearDown() }
        let first = try await hosted.firstOpen()
        let bytes = Array("né".utf8)
        hosted.output(Data(bytes.prefix(2)), on: first)
        let second = try await hosted.reconnect(missed: Data(bytes.suffix(1)) + Data("e!".utf8))
        hosted.reply(second, start: 2)
        #expect(try hosted.screen().first == "née!")
    }

    /// The missed part starts inside the sequence and holds its end, which
    /// the string rule for a cut buffer would drop.
    @Test(arguments: ["\u{1B}[38;5;196mred", "\u{1B}]0;a title\u{07}red", "\u{1B}]0;a title\u{1B}\\red", "\u{1B}_Ga=q,i=1;QUJD\u{1B}\\red"])
    func anEscapeSequenceCutByTheDropIsNotPrinted(_ sequence: String) async throws {
        let hosted = try await Hosted()
        defer { hosted.tearDown() }
        let first = try await hosted.firstOpen()
        let bytes = Data(sequence.utf8)
        hosted.output(Data("a".utf8) + bytes.prefix(6), on: first)
        let second = try await hosted.reconnect(missed: Data(bytes.dropFirst(6)))
        hosted.reply(second, start: 7)
        #expect(try hosted.screen().first == "ared")
    }

    @Test func theAlternateScreenSurvivesAReconnect() async throws {
        let hosted = try await Hosted()
        defer { hosted.tearDown() }
        let first = try await hosted.firstOpen()
        hosted.output(Self.lines("shell", 3) + Data("\u{1B}[?1049h\u{1B}[H\u{1B}[2Jeditor".utf8), on: first)
        let second = try await hosted.reconnect(missed: Data(" text".utf8))
        hosted.reply(second, start: hosted.printed.count - 5)
        #expect(try hosted.screen().first == "editor text")
        hosted.output(Data("\u{1B}[?1049l".utf8), on: second)
        #expect(try hosted.screen().prefix(3) == ["shell0", "shell1", "shell2"])
    }

    /// The terminal printed its last lines and ended while the Tab was away.
    @Test func theLastOutputFollowsTheOldScreen() async throws {
        let hosted = try await Hosted()
        defer { hosted.tearDown() }
        let first = try await hosted.firstOpen()
        hosted.output(Self.lines("before", 3) + Data("half ".utf8), on: first)
        let kept = hosted.printed + Data("a line\r\n".utf8) + Self.lines("last", 2)
        let info = RemoteTerminalBridgeFixtures.info(state: .exited(code: 3))
        hosted.channel.reply { call in
            switch call {
            case .terminals: .success(.terminals([info]))
            case .rawOutput: .success(.rawOutput(GatewayRawOutput(bytes: kept, truncated: false)))
            case .terminalStatuses:
                .success(.terminalStatuses([TerminalRecordStatus(id: "t1", state: .exited, record: TerminalRecord(info, outputOffset: UInt64(kept.count)), terminal: info)]))
            default: .success(.done)
            }
        }
        hosted.bridge.networkUnavailable()
        first.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        hosted.bridge.networkAvailable(trigger: .wake)
        await hosted.bridge.pendingAttach?.value
        await hosted.bridge.pendingEndedOutput?.value
        #expect(hosted.bridge.snapshot.connection == .ended(exitCode: 3))
        #expect(try hosted.screen().filter { !$0.isEmpty } == ["before0", "before1", "before2", "half a line", "last0", "last1"])
    }

    /// More was missed than the server kept: the old screen goes to the
    /// scrollback and the reply follows it.
    @Test func aGapKeepsModesAndOlderHistory() async throws {
        let hosted = try await Hosted()
        defer { hosted.tearDown() }
        let first = try await hosted.firstOpen()
        hosted.output(Self.modes + Self.lines("L", 5) + Data("half a line \u{1B}[31".utf8), on: first)
        let second = try await hosted.reconnect(missed: Self.lines("lost", 4))
        let start = hosted.printed.count
        hosted.printed.append(Self.lines("kept", 4))
        hosted.reply(second, start: start, truncated: true)
        #expect(hosted.bridge.snapshot.missedOutput != nil)
        #expect(try hosted.screen().prefix(5) == ["kept0", "kept1", "kept2", "kept3", ""])
        #expect(try hosted.top().prefix(6) == ["L0", "L1", "L2", "L3", "L4", "half a line"])
        #expect(await hosted.answers(on: second) == Self.modesOn)
    }

    /// Left and right margins in force at the drop would keep the reply
    /// inside them, and lose what scrolls there.
    @Test(arguments: ["\u{1B}[5;20s", "\u{1B}[3;10r\u{1B}[5;20s", "\u{1B}[?1049h\u{1B}[5;20s"])
    func aGapInsideLeftAndRightMarginsLosesNoLine(_ margins: String) async throws {
        let hosted = try await Hosted()
        defer { hosted.tearDown() }
        let first = try await hosted.firstOpen()
        hosted.output(Self.lines("L", 3) + Data("\u{1B}[?69h\(margins)".utf8), on: first)
        let second = try await hosted.reconnect(missed: Self.lines("lost", 4))
        let start = hosted.printed.count
        hosted.printed.append(Self.lines("kept", 60))
        hosted.reply(second, start: start, truncated: true)
        #expect(hosted.bridge.snapshot.missedOutput != nil)
        let kept = (0 ..< 60).map { "kept\($0)" }
        if margins.contains("1049") {
            // The alternate screen has no scrollback: the last lines fill it.
            #expect(try hosted.screen().first?.hasPrefix("kept") == true)
            let shown = try hosted.allLines().filter { !$0.isEmpty }
            #expect(shown == kept.suffix(shown.count))
        } else {
            #expect(try hosted.allLines().filter { !$0.isEmpty } == ["L0", "L1", "L2"] + kept)
        }
        // The mode is still the program's, and its margins work again.
        hosted.output(Data("\u{1B}[?69$p".utf8), on: second)
        #expect(await second.handle.sent.next { Self.text($0) == "ESC[?69;1$y" } != nil)
        hosted.output(Data("\u{1B}[2J\u{1B}[r\u{1B}[5;20s\u{1B}[1;5H\(String(repeating: "x", count: 17))\u{1B}[6n".utf8), on: second)
        let position = await second.handle.sent.next { Self.text($0)?.hasSuffix("R") == true }
        #expect(position.flatMap(Self.text) == "ESC[2;6R")
    }

    /// With the margins' mode off, `CSI s` saves the cursor: a gap must not.
    @Test func aGapKeepsTheCursorTheProgramSaved() async throws {
        let hosted = try await Hosted()
        defer { hosted.tearDown() }
        let first = try await hosted.firstOpen()
        hosted.output(Data("\u{1B}[4;8H\u{1B}7\u{1B}[H".utf8), on: first)
        let second = try await hosted.reconnect(missed: Self.lines("lost", 4))
        let start = hosted.printed.count
        hosted.printed.append(Data("kept".utf8))
        hosted.reply(second, start: start, truncated: true)
        hosted.output(Data("\u{1B}8\u{1B}[6n".utf8), on: second)
        let position = await second.handle.sent.next { Self.text($0)?.hasSuffix("R") == true }
        #expect(position.flatMap(Self.text) == "ESC[4;8R")
    }
}
