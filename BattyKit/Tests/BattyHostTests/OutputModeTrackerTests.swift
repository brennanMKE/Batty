// OutputModeTrackerTests.swift

import Foundation
@testable import HostProtocol
import Testing

nonisolated struct OutputModeTrackerTests {
    private func tracker(_ chunks: String...) -> OutputModeTracker {
        var tracker = OutputModeTracker()
        for chunk in chunks { tracker.feed(Data(chunk.utf8)) }
        return tracker
    }

    @Test func codableResumesMidSequence() throws {
        var before = OutputModeTracker()
        before.feed(Data("hello\u{1B}]2;ti".utf8))
        let data = try PropertyListEncoder().encode(before)
        var after = try PropertyListDecoder().decode(OutputModeTracker.self, from: data)
        #expect(after == before)
        after.feed(Data("tle\u{07}".utf8))
        #expect(after.title == "title")
        #expect(after.position == 15)
    }

    @Test func tracksModeSetAndReset() {
        let modes = tracker("\u{1B}[?2004h\u{1B}[?1000;1006h\u{1B}[?25l\u{1B}[?1000l").modes
        #expect(modes == [2004: true, 1000: false, 1006: true, 25: false])
    }

    @Test func sequenceSplitAcrossChunksIsTracked() {
        let state = tracker("ab\u{1B}", "[?20", "04", "h", "\u{1B}]2;ti", "tle\u{1B}", "\\")
        #expect(state.modes == [2004: true])
        #expect(state.title == "title")
    }

    @Test func untrackedAndNonPrivateSequencesAreIgnored() {
        let state = tracker("\u{1B}[4h\u{1B}[?2026h\u{1B}[?9999h\u{1B}[1;31m")
        #expect(state.modes.isEmpty)
    }

    @Test func titleAndCwdTracked() {
        let state = tracker("\u{1B}]0;first\u{07}\u{1B}]2;second\u{07}\u{1B}]7;file://host/Users/me/My%20Dir\u{07}")
        #expect(state.title == "second")
        #expect(state.workingDirectory == "/Users/me/My Dir")
    }

    @Test func resetClearsModesAndTheAlternateScreen() {
        let state = tracker("\u{1B}[?2004h\u{1B}[?1049h\u{1B}c")
        #expect(state.modes.isEmpty)
        #expect(!state.alternateScreenActive)
    }

    @Test func theReplayKeepsTheOutputBeforeTheProgram() {
        let stream = "shell\n\u{1B}[?1049hvim screen\u{1B}[?2004h"
        let state = tracker(stream)
        #expect(state.alternateScreenActive)
        let replay = String(decoding: state.replay(of: Data(stream.utf8)), as: UTF8.self)
        #expect(replay == "shell\n\u{1B}[?1049hvim screen\u{1B}[?2004h\u{1B}[?2004h")
    }

    @Test func historyBeforeAFullScreenProgramIsReplayed() {
        let stream = Data("$ make\nBUILD LOG\n$ nvim\n\u{1B}[?1049hEDITOR".utf8)
        var state = OutputModeTracker()
        state.feed(stream)
        #expect(state.replay(of: stream) == stream)
    }

    @Test func aCutRingStillStartsAtAWholeLineBeforeTheProgram() {
        func replay(_ stream: String, dropping count: Int) -> String {
            String(decoding: tracker(stream).replay(of: Data(stream.utf8.dropFirst(count))), as: UTF8.self)
        }
        #expect(replay("old\u{1B}[31mline\nnext line\n$ vim\n\u{1B}[?1049hEDITOR\n", dropping: 5) == "next line\n$ vim\n\u{1B}[?1049hEDITOR\n")
        #expect(replay("\u{1B}_Ga=T;QUJDREVG\u{1B}\\$ vim\n\u{1B}[?1049hEDITOR", dropping: 10) == "$ vim\n\u{1B}[?1049hEDITOR")
        // A newline of the program's own never cuts into it.
        #expect(replay("older\n$ vim\u{1B}[?1049hEDITOR\nmore", dropping: 6) == "$ vim\u{1B}[?1049hEDITOR\nmore")
        // The ring starts at the switch, and just inside it.
        #expect(replay("old\n\u{1B}[?1049hEDITOR", dropping: 4) == "\u{1B}[?1049hEDITOR")
        #expect(replay("old\n\u{1B}[?1049hEDITOR\nmore", dropping: 6) == "\u{1B}[?1049hmore")
    }

    @Test func clipboardSequencesAreNotReplayed() {
        func replay(_ stream: String) -> String {
            String(decoding: tracker(stream).replay(of: Data(stream.utf8)), as: UTF8.self)
        }
        #expect(replay("a\u{1B}]52;c;b2xk\u{07}b\u{1B}]52;c;?\u{1B}\\c\u{1B}]5522;type=read;Lg==\u{1B}\\d") == "abcd")
        #expect(replay("log\u{1B}]52;c;b2xk\u{07}\n\u{1B}[?1049hTUI\u{1B}]52;c;b2xk\u{07}!") == "log\n\u{1B}[?1049hTUI!")
        // Ended by the next sequence, which stays.
        #expect(replay("a\u{1B}]52;c;b2xk\u{1B}[1mb") == "a\u{1B}[1mb")
        // Unfinished: the live output ends it, so it is a new copy.
        #expect(replay("a\u{1B}]52;c;b2xk\u{07}b\u{1B}]52;c;bmV3") == "ab\u{1B}]52;c;bmV3")
        #expect(replay("a\u{1B}]52;c;bmV3\u{1B}") == "a\u{1B}]52;c;bmV3\u{1B}")
        #expect(replay("\u{1B}]522;x\u{07}\u{1B}]5;x\u{07}") == "\u{1B}]522;x\u{07}\u{1B}]5;x\u{07}")
    }

    @Test func onlyClipboardSequencesAreTakenOut() {
        func quiet(_ text: String) -> String { String(decoding: ReplayBoundary.withoutClipboard(Data(text.utf8)), as: UTF8.self) }
        #expect(quiet("a\u{1B}]1337;Copy=:b2xk\u{07}b\u{1B}]1337;copy=:b2xk\u{1B}\\c") == "abc")
        #expect(quiet("\u{1B}]1337;SetMark\u{07}") == "\u{1B}]1337;SetMark\u{07}")
        // Ghostty ignores controls inside the sequence.
        #expect(quiet("a\u{1B}]5\u{00}2;c;b2xk\u{07}b") == "ab")
        #expect(quiet("a\u{1B}]52;c;b2xk\u{18}b") == "ab")
        #expect(quiet("\u{1B}Ptmux;\u{1B}\u{1B}]52;c;b2xk\u{07}\u{1B}\\b") == "\u{1B}Ptmux;\u{1B}\u{1B}\\\u{1B}\\b")
        // One that cut another sequence off still ends it: nothing behind it is
        // swallowed, and the pieces around it don't make a new copy.
        #expect(quiet("\u{1B}]2;ti\u{1B}]52;c;b2xk\u{07}text") == "\u{1B}]2;ti\u{1B}\\text")
        #expect(quiet("\u{1B}]5\u{1B}]52;c;b2xk\u{07}2;c;bmV3\u{07}") == "\u{1B}]5\u{1B}\\2;c;bmV3\u{07}")
        #expect(quiet("\u{1B}]2;ti\u{1B}]52;c;b2\u{1B}]52;c;b2xk\u{07}text") == "\u{1B}]2;ti\u{1B}\\text")
    }

    /// Every three of these pieces, with the offset at every byte: text, bells
    /// and notifications stay, each on its side of the offset, and no copy does.
    @Test nonisolated func takingCopiesOutKeepsEverythingElse() {
        let pieces = [
            "\u{1B}]52;c;b2\u{07}", "\u{1B}]5522;x\u{1B}\\", "\u{1B}]52;c;b2", "\u{1B}]9;h", "i\u{07}", "\u{1B}]5", "2;é", "\u{1B}[1", "\u{1B}",
        ].map { Data($0.utf8) }
        func pick(_ number: Int) -> Data {
            var (all, rest) = (Data(), number)
            for _ in 0..<3 {
                all.append(pieces[rest % pieces.count])
                rest /= pieces.count
            }
            return all
        }
        var failures: [String] = []
        for number in 0..<(pieces.count * pieces.count * pieces.count) {
            let all = pick(number)
            for offset in 0...all.count {
                let result = ReplayBoundary.withoutClipboard(all, marking: offset)
                let before = Scan(all, offset: offset), after = Scan(result.data, offset: result.offset)
                if after.copies != 0 || after.text != before.text || after.alerts != before.alerts {
                    failures.append("\(offset) in \(String(decoding: all, as: UTF8.self).debugDescription)")
                }
            }
        }
        #expect(failures.prefix(5) == [])
    }

    /// What a terminal does with some output, by Ghostty's parser states.
    private nonisolated struct Scan {
        var text = Data()
        /// Bells and OSC 9 notifications before an offset, and from it on.
        var alerts = [0, 0]
        var copies = 0

        init(_ data: Data, offset: Int) {
            var state = TerminalParserState.ground
            var payload = Data()
            for (index, byte) in data.enumerated() {
                let next = state.after(byte)
                if state == .osc, next != .osc {
                    // Not one whose ST the live output still has to finish.
                    if index < data.count - 1 || byte != 0x1B, payload.starts(with: Data("52;".utf8)) || payload.starts(with: Data("5522;".utf8)) { copies += 1 }
                    if payload.starts(with: Data("9;".utf8)) { alerts[index < offset ? 0 : 1] += 1 }
                    payload = Data()
                } else if state == .osc {
                    payload.append(byte)
                } else if byte == 0x07, state.executesControls {
                    alerts[index < offset ? 0 : 1] += 1
                } else if state == .ground, next == .ground {
                    text.append(byte)
                }
                state = next
            }
        }
    }

    @Test func aProgramOpenedAndClosedTwiceReplaysInOrder() {
        let closed = "$ less\n\u{1B}[?1049hONE\u{1B}[?1049l$ make\nLOG\n$ vim\n"
        let stream = closed + "\u{1B}[?1049hTWO"
        #expect(tracker(stream).alternateScreenEnteredAt == UInt64(closed.utf8.count))
        #expect(String(decoding: tracker(stream).replay(of: Data(stream.utf8)), as: UTF8.self) == stream)
    }

    @Test func theMainScreensKeyboardFlagsGoBeforeTheSwitch() {
        let stream = "\u{1B}[>1u$ log\n$ vim\n\u{1B}[?1049h\u{1B}[>7uTUI"
        let replay = String(decoding: tracker(stream).replay(of: Data(stream.utf8.dropFirst(5))), as: UTF8.self)
        #expect(replay == "$ vim\n\u{1B}[<8u\u{1B}[>1u\u{1B}[?1049h\u{1B}[>7uTUI\u{1B}[<8u\u{1B}[>7u")
    }

    @Test func alternateScreenEnteredBeforeTheRingIsReentered() {
        let stream = "\u{1B}[?1049h" + String(repeating: "x", count: 20) + "\nredraw"
        let state = tracker(stream)
        let ring = Data(stream.utf8).suffix(10)
        let replay = String(decoding: state.replay(of: Data(ring)), as: UTF8.self)
        #expect(replay == "\u{1B}[?1049hredraw")
    }

    @Test func trimSkipsAPartialLineWhenOlderOutputWasDropped() {
        let stream = "old\u{1B}[31mline\nnext line\n$ "
        let state = tracker(stream)
        let ring = Data(Data(stream.utf8).dropFirst(5))
        #expect(String(decoding: state.replay(of: ring), as: UTF8.self) == "next line\n$ ")
        #expect(String(decoding: state.replay(of: Data(stream.utf8)), as: UTF8.self) == stream)
    }

    @Test func replayReassertsModesWhoseSetFellOutOfTheRing() {
        let stream = "\u{1B}[?2004h\u{1B}[?1004hprompt\nmore\n"
        let state = tracker(stream)
        let ring = Data(Data(stream.utf8).suffix(5))
        #expect(String(decoding: state.replay(of: ring), as: UTF8.self) == "\u{1B}[?1004h\u{1B}[?2004h")
    }

    @Test func trimmedRingInsideApcSkipsToTheTerminator() {
        let stream = "\u{1B}_Ga=T,m=1;" + String(repeating: "Q", count: 2000) + "\u{1B}\\line one\nprompt$ "
        let state = tracker(stream)
        let ring = Data(Data(stream.utf8).dropFirst(100))
        #expect(String(decoding: state.replay(of: ring), as: UTF8.self) == "line one\nprompt$ ")
    }

    @Test func kittyPushPopAndSetAreTracked() {
        #expect(tracker("\u{1B}[>1u").mainKitty.entries == [0, 1])
        #expect(tracker("\u{1B}[>u").mainKitty.entries == [0, 0])
        #expect(tracker("\u{1B}[>1u\u{1B}[>5u\u{1B}[<u").mainKitty.entries == [0, 1])
        #expect(tracker("\u{1B}[>1u\u{1B}[>5u\u{1B}[>3u\u{1B}[<2u").mainKitty.entries == [0, 1])
        #expect(tracker("\u{1B}[>1u\u{1B}[=4u").mainKitty.entries == [0, 4])
        #expect(tracker("\u{1B}[>1u\u{1B}[=4;2u").mainKitty.entries == [0, 5])
        #expect(tracker("\u{1B}[>5u\u{1B}[=4;3u").mainKitty.entries == [0, 1])
        #expect(tracker("\u{1B}[=3;1u").mainKitty.entries == [3])
        #expect(tracker("\u{1B}[>1u\u{1B}c").mainKitty.entries == [0])
        // A cursor restore and a query change nothing.
        #expect(tracker("\u{1B}[>1u\u{1B}[u\u{1B}[?u").mainKitty.entries == [0, 1])
        #expect(!tracker("\u{1B}[u\u{1B}[?u").usesKitty)
        #expect(tracker((1...9).map { "\u{1B}[>\($0)u" }.joined()).mainKitty.entries == [2, 3, 4, 5, 6, 7, 8, 9])
    }

    @Test func popPastTheEndEmptiesTheStack() {
        #expect(tracker("\u{1B}[>1u\u{1B}[>5u\u{1B}[<9u").mainKitty.entries == [0])
        #expect(tracker("\u{1B}[=3;1u\u{1B}[<u").mainKitty.entries == [0])
    }

    @Test func kittyStacksArePerScreen() {
        let state = tracker("\u{1B}[>1u\u{1B}[?1049h\u{1B}[>7u")
        #expect(state.mainKitty.entries == [0, 1])
        #expect(state.alternateKitty.entries == [0, 7])
        #expect(tracker("\u{1B}[>1u\u{1B}[?1049h\u{1B}[>7u\u{1B}[<u\u{1B}[?1049l\u{1B}[<u").mainKitty.entries == [0])
    }

    @Test func replayReassertsKittyFlagsThatFellOutOfTheRing() {
        let stream = "\u{1B}[>1u\u{1B}[>5uprompt\nmore\n"
        let ring = Data(Data(stream.utf8).suffix(5))
        #expect(String(decoding: tracker(stream).replay(of: ring), as: UTF8.self) == "\u{1B}[<8u\u{1B}[>1u\u{1B}[>5u")
    }

    @Test func replayGivesEachScreenItsKittyFlags() {
        let stream = "\u{1B}[=2u\u{1B}[?1049h\u{1B}[>7uvim"
        let replay = String(decoding: tracker(stream).replay(of: Data(stream.utf8)), as: UTF8.self)
        #expect(replay == "\u{1B}[=2u\u{1B}[<8u\u{1B}[=2;1u\u{1B}[?1049h\u{1B}[>7uvim\u{1B}[<8u\u{1B}[>7u")
    }

    @Test func modifyOtherKeysIsTracked() {
        #expect(tracker("\u{1B}[>4;2m").modifyOtherKeys == 2)
        #expect(tracker("\u{1B}[>4;2m\u{1B}[>4m").modifyOtherKeys == 0)
        #expect(tracker("\u{1B}[>1;2m\u{1B}[1;4m").modifyOtherKeys == nil)
        let stream = "\u{1B}[>4;2m\n$ "
        #expect(String(decoding: tracker(stream).replay(of: Data("\n$ ".utf8)), as: UTF8.self) == "$ \u{1B}[>4;2m")
    }

    @Test func savedModesChangeOnlyWithAMode() throws {
        var state = tracker("text\n")
        #expect(state.savedModes == nil)
        state.feed(Data("\u{1B}[?2004h\u{1B}[>1u".utf8))
        let saved = try #require(state.savedModes)
        #expect(saved.offset == 18)
        state.feed(Data("more \u{1B}[?25l\u{1B}[?25h\u{1B}[?2004h\u{1B}[31mred\u{1B}]0;title\u{07}".utf8))
        #expect(state.savedModes == saved)
        state.feed(Data("\u{1B}[<u".utf8))
        #expect(state.savedModes != saved)
        #expect(try JSONDecoder().decode(SavedTerminalModes.self, from: JSONEncoder().encode(saved)) == saved)
    }

    private func restored(_ saved: SavedTerminalModes, _ reply: String, from start: UInt64) -> String {
        var tracker = OutputModeTracker(saved)
        return String(decoding: tracker.restore(over: Data(reply.utf8), from: start), as: UTF8.self)
    }

    @Test func restorePutsModesFromBeforeTheReplyInFront() throws {
        let saved = try #require(tracker("\u{1B}[?2004h").savedModes)
        #expect(restored(saved, "tail", from: 8) == "\u{1B}[?2004htail")
        #expect(restored(saved, "\u{1B}[?2004ltail", from: 100) == "\u{1B}[?2004h\u{1B}[?2004ltail")
    }

    @Test func restoreBringsModesInsideTheReplyUpToDate() throws {
        let stream = "\u{1B}[?2004h\u{1B}[?1004h"
        let saved = try #require(tracker(stream).savedModes)
        #expect(restored(saved, stream + "\u{1B}[?1004lx", from: 0) == stream + "\u{1B}[?1004lx\u{1B}[?1004l\u{1B}[?2004h")
    }

    @Test func restoreEntersTheAlternateScreenLostFromTheReply() throws {
        let stream = "\u{1B}[>1u\u{1B}[?1049h\u{1B}[>5u"
        let saved = try #require(tracker(stream).savedModes)
        let main = "\u{1B}[<8u\u{1B}[>1u", alternate = "\u{1B}[<8u\u{1B}[>5u"
        #expect(restored(saved, "vim", from: 50) == main + "\u{1B}[?1049h" + alternate + "vim")
        #expect(restored(saved, "\u{1B}[>5uvim", from: 13) == main + "\u{1B}[?1049h" + "\u{1B}[>5uvim" + alternate)
        // Entered inside the reply: the shell's screen stays under it.
        #expect(restored(saved, stream, from: 0) == "\u{1B}[>1u" + main + "\u{1B}[?1049h\u{1B}[>5u" + alternate)
    }

    @Test func damagedKittyFlagsAreRepaired() throws {
        func decode(_ json: String) throws -> [Int] {
            try JSONDecoder().decode(OutputModeTracker.KittyFlags.self, from: Data(json.utf8)).entries
        }
        #expect(try decode(#"{"entries":[]}"#) == [0])
        #expect(try decode(#"{"entries":[1,2,3,4,5,6,7,8,9]}"#) == [2, 3, 4, 5, 6, 7, 8, 9])
        #expect(try decode(#"{"entries":[-1,99]}"#) == [31, 3])
    }

    @Test func applicationKeypadIsTracked() {
        #expect(tracker("\u{1B}=").modes == [66: true])
        #expect(tracker("\u{1B}=\u{1B}>").modes == [66: false])
    }

    /// Ghostty stops all mouse reports when any mouse mode is reset, so a
    /// reset that came last goes last.
    @Test func replayPutsEachMouseGroupsLastModeLast() {
        func replay(_ stream: String) -> String { String(decoding: tracker(stream + "\n").replay(of: Data("\n".utf8)), as: UTF8.self) }
        #expect(replay("\u{1B}[?1000h\u{1B}[?1002h\u{1B}[?1002l") == "\u{1B}[?1000h\u{1B}[?1002l")
        #expect(replay("\u{1B}[?1002l\u{1B}[?1000h") == "\u{1B}[?1002l\u{1B}[?1000h")
        #expect(replay("\u{1B}[?1015h\u{1B}[?1006h\u{1B}[?1002h") == "\u{1B}[?1015h\u{1B}[?1002h\u{1B}[?1006h")
        #expect(replay("\u{1B}[?1006h\u{1B}[?1015h\u{1B}[?1006h\u{1B}c") == "")
    }

    @Test func theMouseModesOrderIsSaved() throws {
        var state = tracker("\u{1B}[?1015h\u{1B}[?1006h")
        let saved = try #require(state.savedModes)
        #expect(saved.lastMouseFormatMode == 1006)
        #expect(try JSONDecoder().decode(SavedTerminalModes.self, from: JSONEncoder().encode(saved)) == saved)
        #expect(restored(saved, "tail", from: 16) == "\u{1B}[?1015h\u{1B}[?1006htail")
        state.feed(Data("\u{1B}[?1006h".utf8))
        #expect(state.savedModes == saved)
        // Both were on already; the format changes all the same.
        state.feed(Data("\u{1B}[?1015h".utf8))
        #expect(state.savedModes != saved)
    }

    @Test func savedModesWithoutTheMouseOrderDecode() throws {
        let saved = try #require(tracker("\u{1B}[?1000h\u{1B}[?1006h").savedModes)
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any])
        #expect(json.removeValue(forKey: "lastMouseEventMode") != nil && json.removeValue(forKey: "lastMouseFormatMode") != nil)
        let older = try JSONDecoder().decode(SavedTerminalModes.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(restored(older, "tail", from: 16) == "\u{1B}[?1000h\u{1B}[?1006htail")
    }

    @Test func modesGoBeforeWhatTheOutputEndsInside() throws {
        let stream = "\u{1B}[?2004hprompt\u{1B}[38;5"
        #expect(String(decoding: tracker(stream).replay(of: Data(stream.utf8)), as: UTF8.self) == "\u{1B}[?2004hprompt\u{1B}[?2004h\u{1B}[38;5")
        let saved = try #require(tracker("\u{1B}[?2004h").savedModes)
        #expect(restored(saved, stream, from: 0) == "\u{1B}[?2004hprompt\u{1B}[?2004h\u{1B}[38;5")
    }

    /// The reply starts where the tracker is, inside the sequence that turns
    /// the mode on: a new terminal gets only its end.
    @Test func modesFollowASequenceCutAtTheRepliesStart() {
        var state = tracker("\u{1B}[?1004h\u{1B}[?20")
        #expect(String(decoding: state.restore(over: Data("04hx".utf8), from: state.position), as: UTF8.self) == "04hx\u{1B}[?1004h\u{1B}[?2004h")
    }

    @Test func skippingPlainTextKeepsThePosition() {
        let stream = String(repeating: "plain \u{E9}\n", count: 500) + "\u{1B}[?1049hx"
        let whole = tracker(stream)
        #expect(whole.position == UInt64(stream.utf8.count))
        #expect(whole.alternateScreenEnteredAt == UInt64(stream.utf8.count - 9))
        var bytewise = OutputModeTracker()
        for byte in Data(stream.utf8) { bytewise.feed(Data([byte])) }
        #expect(bytewise == whole)
        var sliced = OutputModeTracker()
        sliced.feed(Data(stream.utf8)[0 ..< 7])
        sliced.feed(Data(stream.utf8)[7...])
        #expect(sliced == whole)
    }

    /// Written by a helper from before the kitty flags were tracked.
    @Test func decodesATrackerFromAnOlderHelper() throws {
        let plist: [String: Any] = [
            "state": "csi", "parameters": [0x3F, 0x32], "intermediate": false, "osc": [Int](), "sequenceStart": 40, "position": 44,
            "modes": ["2004": true, "1000": false], "alternateScreenActive": true, "alternateScreenEnteredAt": 12, "title": "vim",
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        var decoded = try PropertyListDecoder().decode(OutputModeTracker.self, from: data)
        #expect(decoded.modes == [2004: true, 1000: false])
        #expect(decoded.title == "vim")
        #expect(decoded.alternateScreenEnteredAt == 12)
        #expect(decoded.mainKitty.entries == [0] && !decoded.usesKitty && decoded.modifyOtherKeys == nil && decoded.lastMouseEventMode == nil)
        decoded.feed(Data("5h".utf8))
        #expect(decoded.modes[25] == true)
        #expect(decoded.position == 46)
    }
}
