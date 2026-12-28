// RemoteTerminalFilterTests.swift

@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import SwiftUI
import Testing

/// Which rows the filter of the Remote Terminals popover leaves.
@MainActor
struct RemoteTerminalFilterTests {
    private static let gordon = RemoteServerRef(pin: "aa11", name: "gordon"), joe = RemoteServerRef(pin: "bb22", name: "joe")

    private static func row(_ id: String, on server: RemoteServerRef = gordon, name: String, detail: String? = nil, folder: String? = nil, command: String? = nil) -> RemoteTerminalListModel.Row {
        let terminal = TerminalInfo(
            id: id, title: "a title", workingDirectory: folder, command: command, createdAt: .distantPast, columns: 80, rows: 24,
            controller: nil, state: .running, client: "a client", labels: ["label": "labelled"], tags: ["tagged"])
        return RemoteTerminalListModel.Row(
            server: server, terminalID: id, name: name, detail: detail, status: "a status", creator: "a creator", isRunning: true,
            isStale: false, actions: [], terminal: terminal, asks: "a question", tooltip: "a tooltip", accessibilityLabel: "spoken")
    }

    /// Not sorted by name. The rows of "reviewer" and "plain" don't show their folder and command.
    private static let content = RemoteTerminalListModel.Content(
        servers: [.init(server: joe, status: .unreachable(lastSeen: nil)), .init(server: gordon, status: .connected, error: "It failed.")],
        sections: [
            .init(section: .connected, rows: [
                row("t1", name: "reviewer", detail: "Reads patches", folder: "/src/api", command: "claude --resume"),
                row("t2", name: "zebra", detail: "/src/web · make", folder: "/src/web", command: "make"),
            ]),
            .init(section: .disconnected, rows: [
                row("t3", name: "build", detail: "/src/api · swift", folder: "/src/api", command: "swift"),
                row("t4", name: "Café"),
                row("t5", on: joe, name: "plain", folder: "/home/shop", command: "npm test"),
            ]),
        ])

    private func ids(_ text: String) -> [String] {
        RemoteTerminalFilter.apply(text, to: Self.content).rows.map(\.terminalID)
    }

    @Test(arguments: [("zebra", ["t2"]), ("patches", ["t1"]), ("home/shop", ["t5"]), ("npm", ["t5"]), ("resume", ["t1"]), ("joe", ["t5"])])
    func eachFieldMatches(text: String, left: [String]) {
        #expect(ids(text) == left)
    }

    @Test(arguments: ["status", "t3", "tagged", "labelled", "client", "creator", "question", "tooltip", "spoken", "title", "aa11"])
    func statusIdTagsAndLabelsDontMatch(text: String) {
        #expect(ids(text).isEmpty)
    }

    @Test(arguments: ["cafe", "CAFÉ", "  café \n", "cafe\u{301}"])
    func caseAccentsAndOuterSpacesDontMatter(text: String) {
        #expect(ids(text) == ["t4"])
    }

    @Test func everyWordMustBeFoundButInAnyField() {
        #expect(ids("build api") == ["t3"])
        #expect(ids("api  GORDON") == ["t1", "t3"])
        #expect(ids("build web").isEmpty)
    }

    @Test func aWordDoesntMatchAcrossTwoFields() {
        // Name and folder, folder and command, folder and server.
        for text in ["plain/home", "shopnpm", "testjoe"] { #expect(ids(text).isEmpty, "\(text)") }
    }

    @Test func aServersNameKeepsAllItsRows() {
        #expect(ids("gordon") == ["t1", "t2", "t3", "t4"])
    }

    /// One without a match isn't there.
    @Test func bothSectionsAreSearched() {
        #expect(RemoteTerminalFilter.apply("api", to: Self.content).sections.map(\.section) == [.connected, .disconnected])
        #expect(ids("api") == ["t1", "t3"])
        #expect(RemoteTerminalFilter.apply("swift", to: Self.content).sections.map(\.section) == [.disconnected])
        #expect(RemoteTerminalFilter.apply("zebra", to: Self.content).sections.map(\.section) == [.connected])
    }

    @Test(arguments: ["zebra", "joe", "nowhere"])
    func serverLinesStay(text: String) {
        #expect(RemoteTerminalFilter.apply(text, to: Self.content).servers == Self.content.servers)
    }

    @Test func theOrderStays() {
        #expect(ids("src") == ["t1", "t2", "t3"])
        #expect(ids("e") == ["t1", "t2", "t4", "t5"])
    }

    @Test(arguments: ["", "  ", "\n\t "])
    func withoutWordsNothingChanges(text: String) {
        #expect(RemoteTerminalFilter.apply(text, to: Self.content) == Self.content)
    }

    @Test func noMatchLeavesNoSection() {
        #expect(RemoteTerminalFilter.apply("nowhere", to: Self.content).sections.isEmpty)
    }
}

/// What a key means in the list and in the field.
@MainActor
struct RemoteTerminalsKeyTests {
    @Test func deleteMeansNothingInTheField() {
        let modifiers: [EventModifiers] = [[], .command, .option, .shift, .control, [.command, .shift]]
        for key in [KeyEquivalent.delete, "\u{7F}", .deleteForward, "x", " "] {
            for one in modifiers { #expect(RemoteTerminalsKey.of(key, one, in: .filter) == nil, "\(key.character.unicodeScalars) \(one)") }
        }
    }

    @Test func deleteForgetsAndEndsInTheList() {
        for key in [KeyEquivalent.delete, "\u{7F}"] {
            #expect(RemoteTerminalsKey.of(key, [], in: .list) == .forget)
            #expect(RemoteTerminalsKey.of(key, .command, in: .list) == .end)
            #expect(RemoteTerminalsKey.of(key, .capsLock, in: .list) == .forget)
            for others in [.option, .shift, .control, [.command, .shift], [.command, .option]] as [EventModifiers] {
                #expect(RemoteTerminalsKey.of(key, others, in: .list) == nil)
            }
        }
        #expect(RemoteTerminalsKey.of("x", [], in: .list) == nil)
    }

    @Test func arrowsReturnsAndEscapeAreTheSameInBoth() {
        for focus in [RemoteTerminalsKey.Focus.list, .filter] {
            #expect(RemoteTerminalsKey.of(.upArrow, .numericPad, in: focus) == .up)
            #expect(RemoteTerminalsKey.of(.downArrow, .numericPad, in: focus) == .down)
            #expect(RemoteTerminalsKey.of(.return, [], in: focus) == .open)
            #expect(RemoteTerminalsKey.of(.return, .option, in: focus) == .observe)
            #expect(RemoteTerminalsKey.of(.return, .command, in: focus) == .openInSplit)
            #expect(RemoteTerminalsKey.of(.escape, [], in: focus) == .escape)
        }
    }

    /// In the field they move the cursor.
    @Test func leftAndRightAreTheListsOnly() {
        #expect(RemoteTerminalsKey.of(.leftArrow, .numericPad, in: .list) == .collapse)
        #expect(RemoteTerminalsKey.of(.rightArrow, .numericPad, in: .list) == .expand)
        for key in [KeyEquivalent.leftArrow, .rightArrow] {
            #expect(RemoteTerminalsKey.of(key, .numericPad, in: .filter) == nil)
            for modifiers in [.shift, .control, .option, .command] as [EventModifiers] { #expect(RemoteTerminalsKey.of(key, modifiers, in: .list) == nil) }
        }
        #expect(RemoteTerminalsKey.collapse.isForSelection && RemoteTerminalsKey.expand.isForSelection)
    }

    @Test func tabLeavesTheFieldOnly() {
        #expect(RemoteTerminalsKey.of(.tab, [], in: .filter) == .toList)
        #expect(RemoteTerminalsKey.of(.tab, .shift, in: .filter) == nil)
        #expect(RemoteTerminalsKey.of(.tab, [], in: .list) == nil)
    }
}
