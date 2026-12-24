// RemoteReconnectModelTests.swift

import AppKit
@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import GhosttyTerminal
import HostProtocol
import Testing

/// Random program output cut at random bytes: however the connection drops,
/// the real surface must end with what an uncut stream gives.
@MainActor
@Suite(.serialized)
struct RemoteReconnectModelTests {
    typealias Hosted = RemoteReconnectScreenTests.Hosted

    struct Generator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// Output like a full-screen agent's. No queries: a missed one is not answered.
    static func program(_ tokens: Int, alternateScreen: Bool = true, _ random: inout Generator) -> Data {
        let words = ["plain ", "né ", "漢字 ", "👩‍💻 ", "│ ─ ╭ ", "0123456789 ", "e\u{301} "]
        var alternate = false
        var text = "\u{1B}[?2004h\u{1B}[?1000h\u{1B}[?1006h\u{1B}[>1u"
        for index in 0 ..< tokens {
            switch Int.random(in: 0 ..< 24, using: &random) {
            case 0 ..< 7: text += words.randomElement(using: &random)!
            case 7, 8, 9: text += "line\(index)\r\n"
            case 10: text += "\u{1B}[38;2;\(index % 256);10;20m"
            case 11: text += "\u{1B}[0;1;38:5:196m"
            case 12: text += "\u{1B}[\(Int.random(in: 1 ... 12, using: &random));\(Int.random(in: 1 ... 60, using: &random))H"
            case 13: text += "\u{1B}[K"
            case 14: text += "\u{1B}[\(Int.random(in: 1 ... 4, using: &random))A"
            case 15: text += "\u{1B}]0;title é \(index)\u{07}"
            case 16: text += "\u{1B}]8;;https://example.com/\(index)\u{1B}\\link\u{1B}]8;;\u{1B}\\"
            case 17: text += "\u{1B}_Ga=t,f=24,s=1,v=2,i=\(index + 1),q=2,m=1;QUJD\u{1B}\\\u{1B}_Gm=0;REVG\u{1B}\\"
            case 18: text += "\u{1B}[?2026h\u{1B}[2;1Hsync\(index)\u{1B}[K\u{1B}[?2026l"
            case 19: text += ["\u{1B}[>5u", "\u{1B}[<u", "\u{1B}[=3;2u"].randomElement(using: &random)!
            case 20: text += ["\u{1B}[?2004l", "\u{1B}[?2004h", "\u{1B}[?1006l", "\u{1B}[?1006h"].randomElement(using: &random)!
            case 21: text += "\u{1B}(0lqqk\u{1B}(B"
            case 22: text += "\u{1B}P0;1q#0;2;0;0;0#0~~\u{1B}\\"
            default:
                if alternateScreen, index % 3 == 0 {
                    alternate.toggle()
                    text += alternate ? "\u{1B}[?1049h\u{1B}[H" : "\u{1B}[?1049l"
                }
            }
        }
        return Data(text.utf8)
    }

    /// Text between random mouse modes, set and reset in any order.
    static func mouseProgram(_ random: inout Generator) -> Data {
        var text = ""
        for index in 0 ..< 40 {
            let modes = ["1000", "1002", "1003", "1005", "1006", "1015", "1016", "1002;1006", "1015;1006"]
            text += "né\(index) \u{1B}[?\(modes.randomElement(using: &random)!)\(Int.random(in: 0 ..< 4, using: &random) == 0 ? "l" : "h")"
        }
        return Data(text.utf8)
    }

    struct Outcome: Equatable {
        var screen: [String]
        var history: String
        var cursor: String
        var modes: [String]
        var click: String
    }

    /// What differs, for a failure's message. Only text missing at the end
    /// means that the surface was read too early; the cursor, the modes and
    /// the click are answered behind the output.
    static func difference(_ result: Outcome, _ expected: Outcome) -> String {
        let rows = zip(result.screen, expected.screen).enumerated().filter { $0.element.0 != $0.element.1 }.map { "\($0.offset): \($0.element.0) != \($0.element.1)" }
        let history = result.history.commonPrefix(with: expected.history).count
        func rest(_ text: String) -> String { String(text.dropFirst(history).prefix(80)).debugDescription }
        return "rows \(rows.prefix(3)) history from \(history) \(rest(result.history)) want \(rest(expected.history)) cursor \(result.cursor) want \(expected.cursor) modes \(result.modes) want \(expected.modes) click \(result.click) want \(expected.click)"
    }

    static func outcome(_ hosted: Hosted, on open: FakeRemoteChannel.Open) async throws -> Outcome {
        let screen = try hosted.screen()
        let history = try #require(hosted.state.surface?.readScreenText())
        hosted.output(Data("\u{1B}[6n".utf8), on: open)
        let cursor = await open.handle.sent.next { RemoteReconnectScreenTests.text($0)?.hasSuffix("R") == true }
        let answers = await hosted.answers(on: open)
        return Outcome(screen: screen, history: history, cursor: cursor.flatMap(RemoteReconnectScreenTests.text) ?? "nil", modes: answers, click: try await click(hosted, on: open))
    }

    /// What a click sends to the program. The surface has answered output
    /// sent before this, so its modes are in force. The text typed after the
    /// click takes the same way as its reports, so it ends them.
    static func click(_ hosted: Hosted, on open: FakeRemoteChannel.Open) async throws -> String {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: 200, y: 150), modifierFlags: [], timestamp: 0, windowNumber: hosted.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            type == .leftMouseDown ? hosted.view.mouseDown(with: event) : hosted.view.mouseUp(with: event)
        }
        let end = "after"
        #expect(hosted.state.performBindingAction("text:\(end)"))
        var sent = ""
        while !sent.hasSuffix(end) {
            let frame = try #require(await open.handle.sent.next { RemoteReconnectScreenTests.text($0) != nil })
            sent += RemoteReconnectScreenTests.text(frame) ?? ""
        }
        return String(sent.dropLast(end.count))
    }

    /// Batty reopened: a new surface gets what is known of `stream`'s first
    /// `attach` bytes, then the rest live. `local` is BattyHost's replay of
    /// its ring; else the server's reply from `start` on, joined to the modes
    /// saved when Batty quit at `saved`.
    static func reopened(_ stream: Data, saved: Int, attach: Int, start: Int = 0, local: Bool) async throws -> Outcome {
        var tracker = OutputModeTracker()
        tracker.feed(stream.prefix(local ? attach : saved))
        let hosted = local
            ? try await Hosted()
            : try await Hosted(request: .restore(terminalID: "t1", savedRole: .controller), savedModes: tracker.savedModes)
        defer { hosted.tearDown() }
        hosted.printed = local ? tracker.replay(of: stream.subdata(in: start ..< attach)) : stream.subdata(in: 0 ..< attach)
        let open = try await hosted.nextOpen()
        hosted.reply(open, start: local ? 0 : start, truncated: !local && start > 0)
        hosted.output(stream.subdata(in: attach ..< stream.count), on: open)
        return try await outcome(hosted, on: open)
    }

    static func around(_ stream: Data, _ cut: Int) -> String {
        String(decoding: stream[max(0, cut - 12) ..< cut], as: UTF8.self).debugDescription + " | " + String(decoding: stream[cut ..< min(stream.count, cut + 12)], as: UTF8.self).debugDescription
    }

    static func uncut(_ stream: Data) async throws -> Outcome {
        let hosted = try await Hosted()
        defer { hosted.tearDown() }
        let open = try await hosted.firstOpen()
        hosted.output(stream, on: open)
        return try await outcome(hosted, on: open)
    }

    /// Each drop may repeat before its replay ends, and the reply may start
    /// at any byte the Tab already drew.
    @Test(arguments: 1 ... 16)
    func dropsAnywhereLeaveTheUncutScreen(_ seed: Int) async throws {
        var random = Generator(state: UInt64(seed))
        let stream = Self.program(400, &random)
        let expected = try await Self.uncut(stream)
        let hosted = try await Hosted()
        defer { hosted.tearDown() }
        var open = try await hosted.firstOpen()
        var cuts = (0 ..< 24).map { _ in Int.random(in: 0 ... stream.count, using: &random) }.sorted()
        cuts.append(stream.count)
        var position = 0
        for cut in cuts {
            let live = Int.random(in: position ... cut, using: &random)
            hosted.output(stream.subdata(in: position ..< live), on: open)
            open = try await hosted.reconnect(missed: stream.subdata(in: live ..< cut))
            if Bool.random(using: &random) {
                // Dropped again in the middle of the replay.
                open.events(.frame(.replayPosition(ReplayPosition(start: open.since!, end: UInt64(hosted.printed.count), truncated: false, droppedBytes: 0))))
                open.events(.frame(.replay(Data(hosted.printed.dropFirst(Int(open.since!)).prefix(7)))))
                let since = open.since
                hosted.bridge.reattach(role: .controller)
                open = try await hosted.nextOpen()
                #expect(open.since == since)
            }
            let since = Int(open.since!)
            hosted.reply(open, start: Bool.random(using: &random) ? since : Int.random(in: 0 ... since, using: &random))
            position = cut
        }
        let result = try await Self.outcome(hosted, on: open)
        #expect(result == expected, "SEED \(seed) \(Self.difference(result, expected))")
        #expect(hosted.bridge.snapshot.missedOutput == nil)
    }

    /// Batty reopened while the program prints; the server still has all of
    /// it. The replay ends at any byte and live output goes on from there.
    @Test(arguments: 1 ... 24)
    func aRelaunchAnywhereLeavesTheUncutScreen(_ seed: Int) async throws {
        var random = Generator(state: UInt64(1000 + seed))
        let stream = Self.program(150, &random)
        let expected = try await Self.uncut(stream)
        let saved = Int.random(in: 40 ... stream.count, using: &random)
        let attach = Int.random(in: saved ... stream.count, using: &random)
        let before = try await Hosted()
        let first = try await before.firstOpen()
        before.output(stream.subdata(in: 0 ..< saved), on: first)
        let modes = before.bridge.persistedModes
        before.tearDown()
        let hosted = try await Hosted(request: .restore(terminalID: "t1", savedRole: .controller), savedModes: modes)
        defer { hosted.tearDown() }
        hosted.printed = stream.subdata(in: 0 ..< attach)
        let open = try await hosted.nextOpen()
        hosted.reply(open, start: 0)
        hosted.output(stream.subdata(in: attach ..< stream.count), on: open)
        let result = try await Self.outcome(hosted, on: open)
        #expect(result == expected, "SEED \(seed) cut \(Self.around(stream, attach)) \(Self.difference(result, expected))")
    }

    /// The same for a local terminal: BattyHost replays its ring, which ends
    /// at any byte.
    @Test(arguments: 1 ... 24)
    func aLocalReplayAnywhereLeavesTheUncutScreen(_ seed: Int) async throws {
        var random = Generator(state: UInt64(2000 + seed))
        // Ends on the main screen, whose history a program can hide.
        let stream = Self.program(150, &random) + Data("\u{1B}[?1049l".utf8)
        let attach = Int.random(in: 40 ... stream.count, using: &random)
        let result = try await Self.reopened(stream, saved: attach, attach: attach, local: true)
        let expected = try await Self.uncut(stream)
        #expect(result == expected, "SEED \(seed) cut \(Self.around(stream, attach)) \(Self.difference(result, expected))")
    }

    /// Older output is gone, so the screen can't be the same; the modes and
    /// what a click sends must be. The server and the ring cut at a line.
    @Test(arguments: 1 ... 16, [false, true])
    func aTruncatedReplayKeepsTheModes(_ seed: Int, _ local: Bool) async throws {
        var random = Generator(state: UInt64(3000 + seed))
        let stream = Self.program(200, &random)
        let saved = Int.random(in: stream.count / 2 ... stream.count, using: &random)
        let attach = Int.random(in: saved ... stream.count, using: &random)
        let lines = stream.prefix(saved).indices.filter { stream[$0] == 0x0A }
        let start = try #require(lines.randomElement(using: &random)) + 1
        let result = try await Self.reopened(stream, saved: saved, attach: attach, start: start, local: local)
        let expected = try await Self.uncut(stream)
        // Kitty flags a program left on the alternate screen when it closed it
        // are not given back, so a later visit there may differ.
        var tracker = OutputModeTracker()
        tracker.feed(stream.prefix(attach))
        let leftover = !tracker.alternateScreenActive && tracker.alternateKitty.entries != [0]
        #expect(result.modes.dropLast(leftover ? 1 : 0) == expected.modes.dropLast(leftover ? 1 : 0), "SEED \(seed) from \(start) cut \(Self.around(stream, attach))")
        #expect(result.click == expected.click)
    }

    /// The last mouse mode set or reset decides which clicks are sent and how.
    @Test(arguments: 1 ... 24, [false, true])
    func mouseModesInAnyOrderSurviveAReopen(_ seed: Int, _ local: Bool) async throws {
        var random = Generator(state: UInt64(4000 + seed))
        let stream = Self.mouseProgram(&random)
        let saved = Int.random(in: 0 ... stream.count, using: &random)
        let attach = Int.random(in: saved ... stream.count, using: &random)
        let result = try await Self.reopened(stream, saved: saved, attach: attach, local: local)
        let expected = try await Self.uncut(stream)
        #expect(result == expected, "SEED \(seed) cut \(Self.around(stream, attach)) \(Self.difference(result, expected))")
    }

    /// The smallest form of the same: the reply ends inside a sequence or a
    /// character, which the output after it finishes.
    @Test(arguments: [
        ("\u{1B}[38;5;196mred", 6), ("é!", 1), ("\u{1B}]0;title\u{07}x", 6), ("\u{1B}]0;title\u{1B}\\x", 10), ("漢x", 2), ("👩x", 3),
        ("\u{1B}[?2004lx", 5), ("\u{1B}x", 1), ("\u{1B}(0q\u{1B}(B", 2), ("\u{1B}P1$qé\u{1B}\\x", 6), ("\u{1B}_Gq=2,a=q;QUJD\u{1B}\\x", 8),
    ], [false, true])
    func aReplyCutInsideASequence(_ tail: (String, Int), _ local: Bool) async throws {
        let head = RemoteReconnectScreenTests.modes + Data("a".utf8)
        let stream = head + Data(tail.0.utf8)
        let result = try await Self.reopened(stream, saved: head.count, attach: head.count + tail.1, local: local)
        let expected = try await Self.uncut(stream)
        #expect(result == expected, "\(Self.difference(result, expected))")
    }

    /// btop, Textual and crossterm set 1015 and then 1006, and the last one
    /// decides the format.
    @Test(arguments: [("1015", "1006", "ESC[<0;"), ("1006", "1015", "ESC[32;")], [false, true])
    func theMouseFormatSurvivesAReopen(_ format: (String, String, String), _ local: Bool) async throws {
        let program = Data("\u{1B}[?1002h\u{1B}[?\(format.0)h\u{1B}[?\(format.1)h".utf8)
        let expected = try await Self.uncut(program).click
        #expect(expected.hasPrefix(format.2), "\(expected)")
        #expect(!RemoteInputKind.isTyped(Data(expected.replacingOccurrences(of: "ESC", with: "\u{1B}").utf8)))
        let click = try await Self.reopened(program, saved: program.count, attach: program.count, local: local).click
        #expect(click == expected)
    }

    /// The controller made its window taller while this Tab was away: the
    /// gap is drawn once the surface has the new grid, so it must clear that.
    @Test func aGapHeldForATallerGridKeepsTheOldScreen() async throws {
        let hosted = try await Hosted(role: .observer)
        defer { hosted.tearDown() }
        let size = try #require(hosted.state.surfaceSize)
        let tall = TerminalGrid(columns: size.columns, rows: size.rows)
        let short = TerminalGrid(columns: size.columns, rows: size.rows / 2)
        let first = try await hosted.nextOpen()
        hosted.bridge.handleResize(short)
        first.events(.frame(.geometry(short)))
        hosted.reply(first, start: 0)
        hosted.output(RemoteReconnectScreenTests.lines("L", 5), on: first)
        #expect(try hosted.screen().first == "L0")
        hosted.bridge.reattach(role: .observer)
        let second = try await hosted.nextOpen()
        second.events(.frame(.geometry(tall)))
        hosted.printed.append(RemoteReconnectScreenTests.lines("lost", 4))
        let start = hosted.printed.count
        hosted.printed.append(RemoteReconnectScreenTests.lines("kept", 2))
        hosted.reply(second, start: start, truncated: true)
        hosted.bridge.handleResize(tall)
        let (screen, top) = (try hosted.screen(), try hosted.top())
        #expect(screen.filter { !$0.isEmpty } == ["kept0", "kept1"], "SCREEN \(screen.prefix(8)) TOP \(top.prefix(8))")
        #expect(try hosted.top().prefix(5) == ["L0", "L1", "L2", "L3", "L4"])
    }
}
