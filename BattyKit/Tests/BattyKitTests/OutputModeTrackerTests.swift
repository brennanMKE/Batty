// OutputModeTrackerTests.swift

@testable import BattyHostCore
import Foundation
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

    @Test func alternateScreenSnapshotStartsAtTheLastEnter() {
        let stream = "shell\n\u{1B}[?1049hvim screen\u{1B}[?2004h"
        let state = tracker(stream)
        #expect(state.alternateScreenActive)
        let replay = String(decoding: state.replay(of: Data(stream.utf8)), as: UTF8.self)
        #expect(replay == "\u{1B}[?1049hvim screen\u{1B}[?2004h\u{1B}[?2004h")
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
}
