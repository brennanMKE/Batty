// PaneOutputCommandTests.swift

import ArgumentParser
import BattyXPCCore
import Foundation
import Testing
@testable import batty

struct PaneOutputCommandTests {
    private let id = UUID()

    @Test func parsesPaneTabTailAndJSON() throws {
        let tab = UUID()
        let command = try PaneOutputCommand.parse(["--pane", id.uuidString, "--tab", tab.uuidString, "--tail", "20", "--json"])
        #expect(command.pane == id.uuidString)
        #expect(command.tab == tab.uuidString)
        #expect(command.tail == 20)
        #expect(command.json)
    }

    @Test func tailDefaultsTo100() throws {
        let command = try PaneOutputCommand.parse(["--pane", id.uuidString])
        #expect(command.tail == nil)
        #expect(PaneOutputCommand.tailError(nil) == nil)
        #expect(PaneOutputLimits.defaultLines == 100)
    }

    @Test func tailAboveTheCapIsRejected() {
        #expect(PaneOutputCommand.tailError(1001) == "--tail must be between 1 and 1000")
        #expect(PaneOutputCommand.tailError(1000) == nil)
    }

    @Test func tailBelowOneIsRejected() {
        #expect(PaneOutputCommand.tailError(0) == "--tail must be between 1 and 1000")
        #expect(PaneOutputCommand.tailError(1) == nil)
    }

    @Test func requiresPaneOrTab() {
        #expect(throws: PaneCommandTargetCLI.PaneTargetError(message: "pane output needs --pane or --tab")) {
            try PaneCommandTargetCLI.validate(pane: nil, tab: nil, verb: "pane output").get()
        }
    }

    @Test func rejectsAMalformedID() {
        #expect(throws: PaneCommandTargetCLI.PaneTargetError(message: "invalid --tab id: nope")) {
            try PaneCommandTargetCLI.validate(pane: nil, tab: "nope", verb: "pane output").get()
        }
    }

    @Test func plainOutputPrintsOnlyTheLines() {
        #expect(PaneOutputCommand.plainText(["a", "b"]) == "a\nb\n")
        #expect(PaneOutputCommand.plainText([]) == "")
    }
}
