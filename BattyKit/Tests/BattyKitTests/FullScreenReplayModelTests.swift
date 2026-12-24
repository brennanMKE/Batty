// FullScreenReplayModelTests.swift

import AppKit
@testable import BattyKit
import Foundation
import GhosttyTerminal
import HostProtocol
import Testing

/// Random programs that use both screens, replayed by BattyHost at random
/// bytes: the real surface must show and answer what an uncut stream gives,
/// on the screen that is up and on the main one once every program has ended.
@MainActor
@Suite(.serialized)
struct FullScreenReplayModelTests {
    typealias Model = RemoteReconnectModelTests
    typealias Hosted = RemoteReconnectScreenTests.Hosted

    /// Every way into and out of the alternate screen, in any order, among
    /// state that each screen or the whole terminal keeps.
    private static func program(_ tokens: Int, resets: Bool, _ random: inout Model.Generator) -> Data {
        let switches = ["47", "1047", "1049", "25;1049", "1049;2004"]
        var text = ""
        for index in 0 ..< tokens {
            switch Int.random(in: 0 ..< 20, using: &random) {
            case 0 ..< 4: text += ["plain ", "né ", "漢字 ", "👩‍💻 ", "lqqk "].randomElement(using: &random)!
            case 4 ..< 7: text += "line\(index)\r\n"
            case 7 ..< 10: text += "\u{1B}[?\(switches.randomElement(using: &random)!)\(Bool.random(using: &random) ? "h" : "l")"
            case 10: text += "\u{1B}[\(Int.random(in: 1 ... 12, using: &random));\(Int.random(in: 1 ... 60, using: &random))H"
            case 11: text += ["\u{1B}7", "\u{1B}8"].randomElement(using: &random)!
            case 12: text += ["\u{1B}[3;9r", "\u{1B}[r"].randomElement(using: &random)!
            case 13: text += ["\u{1B}(0", "\u{1B}(B", "\u{1B})0\u{0E}", "\u{0F}"].randomElement(using: &random)!
            case 14: text += ["\u{1B}[38;2;\(index % 256);10;20m", "\u{1B}[1;4m", "\u{1B}[0m"].randomElement(using: &random)!
            case 15: text += ["\u{1B}[>5u", "\u{1B}[>1u", "\u{1B}[<u", "\u{1B}[=3;2u"].randomElement(using: &random)!
            case 16: text += ["\u{1B}[?2004h", "\u{1B}[?2004l", "\u{1B}[?1000h", "\u{1B}[?1002l", "\u{1B}[?1006h", "\u{1B}[?1006l"].randomElement(using: &random)!
            case 17: text += ["\u{1B}[?6h", "\u{1B}[?6l", "\u{1B}[?7l", "\u{1B}[?7h", "\u{1B}[4h", "\u{1B}[4l"].randomElement(using: &random)!
            case 18: text += ["\u{1B}[J", "\u{1B}[2J", "\u{1B}[K", "\u{1B}M"].randomElement(using: &random)!
            default:
                if resets, index % 4 == 0 { text += ["\u{1B}c", "\u{1B}[!p"].randomElement(using: &random)! }
            }
        }
        return Data(text.utf8)
    }

    struct Outcome: Equatable {
        var program: Model.Outcome
        var programState: [String]
        var main: Model.Outcome
        var mainState: [String]
    }

    /// The colours and the scroll region in force.
    private static func state(_ hosted: Hosted, on open: FakeRemoteChannel.Open) async -> [String] {
        var answers: [String] = []
        for setting in ["m", "r"] {
            hosted.output(Data("\u{1B}P$q\(setting)\u{1B}\\".utf8), on: open)
            let frame = await open.handle.sent.next { RemoteReconnectScreenTests.text($0)?.contains("$r") == true }
            answers.append(frame.flatMap(RemoteReconnectScreenTests.text) ?? "nil")
        }
        #expect(!answers.contains("nil"))
        return answers
    }

    private static func outcome(_ hosted: Hosted, on open: FakeRemoteChannel.Open) async throws -> Outcome {
        let program = try await Model.outcome(hosted, on: open)
        let programState = await state(hosted, on: open)
        // What the program does when it ends, and the shell's prompt.
        hosted.output(Data("\u{1B}[?1049l$ prompt".utf8), on: open)
        let main = try await Model.outcome(hosted, on: open)
        return Outcome(program: program, programState: programState, main: main, mainState: await state(hosted, on: open))
    }

    private static func uncut(_ stream: Data) async throws -> Outcome {
        let hosted = try await Hosted()
        defer { hosted.tearDown() }
        let open = try await hosted.firstOpen()
        hosted.output(stream, on: open)
        return try await outcome(hosted, on: open)
    }

    /// Replayed into a new surface after `cuts[0]` bytes, and again into the
    /// same one, behind a reset, at each later cut. The ring has lost `dropped`.
    private static func replayed(_ stream: Data, at cuts: [Int], dropped: Int = 0) async throws -> Outcome {
        var tracker = OutputModeTracker()
        tracker.feed(stream.prefix(cuts[0]))
        let hosted = try await Hosted()
        defer { hosted.tearDown() }
        hosted.printed = tracker.replay(of: stream.subdata(in: dropped ..< cuts[0]))
        let open = try await hosted.firstOpen()
        var position = cuts[0]
        for cut in cuts.dropFirst() {
            let live = stream.subdata(in: position ..< cut)
            hosted.output(live, on: open)
            tracker.feed(live)
            #expect(hosted.session.waitForPendingOutput())
            hosted.session.receiveReplay(Data("\u{1B}c".utf8) + tracker.replay(of: stream.subdata(in: dropped ..< cut)))
            position = cut
        }
        hosted.output(stream.subdata(in: position ..< stream.count), on: open)
        return try await outcome(hosted, on: open)
    }

    private static func difference(_ result: Outcome, _ expected: Outcome) -> String {
        [(result.program, expected.program), (result.main, expected.main)].map { one, other in
            let rows = zip(one.screen, other.screen).enumerated().filter { $0.element.0 != $0.element.1 }.map { "\($0.offset): \($0.element.0) != \($0.element.1)" }
            return "rows \(rows.prefix(3)) cursor \(one.cursor) want \(other.cursor) modes \(one.modes) want \(other.modes) click \(one.click) want \(other.click)"
        }.joined(separator: " THEN ") + " state \(result.programState) \(result.mainState) want \(expected.programState) \(expected.mainState)"
    }

    @Test(arguments: 1 ... 40)
    func aReplayAnywhereLeavesBothScreens(_ seed: Int) async throws {
        var random = Model.Generator(state: UInt64(5000 + seed))
        let stream = Self.program(120, resets: seed % 2 == 0, &random)
        let cuts = (0 ..< 2).map { _ in Int.random(in: 1 ... stream.count, using: &random) }.sorted()
        let expected = try await Self.uncut(stream)
        let result = try await Self.replayed(stream, at: cuts)
        #expect(result == expected, "SEED \(seed) cuts \(cuts.map { Model.around(stream, $0) }) \(Self.difference(result, expected)) STREAM \(String(decoding: stream, as: UTF8.self).debugDescription)")
    }

    /// The ring starts inside a line, a sequence or a character of the
    /// shell's output, before the first program: only older lines are missing.
    @Test(arguments: 1 ... 24)
    func aCutRingLosesOnlyTheOldestLines(_ seed: Int) async throws {
        var random = Model.Generator(state: UInt64(6000 + seed))
        let old = Data(("\u{1B}[?2004h\u{1B}[?1002h\u{1B}[?1006h\u{1B}[>1u" + (0 ..< 80).map { "\u{1B}[0;38;5;\($0)mé漢\($0)\u{1B}[0m\r\n" }.joined()).utf8)
        let kept = Data((0 ..< 80).map { "kept\($0)\r\n" }.joined().utf8)
        let stream = old + kept + Self.program(80, resets: false, &random)
        let dropped = Int.random(in: 1 ..< old.count, using: &random)
        let cuts = (0 ..< 2).map { _ in Int.random(in: old.count + kept.count ... stream.count, using: &random) }.sorted()
        var expected = try await Self.uncut(stream)
        var result = try await Self.replayed(stream, at: cuts, dropped: dropped)
        #expect(expected.main.history.hasSuffix(result.main.history))
        #expect(result.main.history.contains("kept0\n"))
        for keyPath in [\Outcome.program.history, \Outcome.main.history] {
            expected[keyPath: keyPath] = ""
            result[keyPath: keyPath] = ""
        }
        #expect(result == expected, "SEED \(seed) dropped \(Model.around(stream, dropped)) cuts \(cuts.map { Model.around(stream, $0) }) \(Self.difference(result, expected))")
    }
}
