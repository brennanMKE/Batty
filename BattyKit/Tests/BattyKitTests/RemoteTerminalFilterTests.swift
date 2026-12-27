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
    typealias Section = RemoteTerminalListModel.Section

    private static func row(_ id: String, name: String, detail: String? = nil, folder: String? = nil, command: String? = nil,
                            group: RemoteTerminalPopoverGroup) -> RemoteTerminalListModel.Row {
        let terminal = TerminalInfo(
            id: id, title: "a title", workingDirectory: folder, command: command, createdAt: .distantPast, columns: 80, rows: 24,
            controller: nil, state: .running, client: "a client", labels: ["label": "labelled"], tags: ["tagged"])
        return RemoteTerminalListModel.Row(
            terminalID: id, name: name, detail: detail, status: "a status", creator: "a creator", isRunning: true, group: group,
            isStale: false, actions: [], terminal: terminal, tooltip: "a tooltip", accessibilityLabel: "spoken")
    }

    /// Not sorted by name. The rows of "reviewer" and "plain" don't show their folder and command.
    private static let sections = [
        Section(server: RemoteServerRef(pin: "aa11", name: "gordon"), status: .connected, groups: [
            .init(group: .agents, rows: [row("t1", name: "reviewer", detail: "Reads patches", folder: "/src/api", command: "claude --resume", group: .agents)]),
            .init(group: .running, rows: [
                row("t2", name: "zebra", detail: "/src/web · make", folder: "/src/web", command: "make", group: .running),
                row("t3", name: "build", detail: "/src/api · swift", folder: "/src/api", command: "swift", group: .running),
                row("t4", name: "Café", group: .running),
            ]),
        ], hiddenCount: 3),
        Section(server: RemoteServerRef(pin: "bb22", name: "joe"), status: .connected, groups: [
            .init(group: .ended, rows: [row("t5", name: "plain", folder: "/home/shop", command: "npm test", group: .ended)]),
        ], hiddenCount: 0),
    ]

    private func ids(_ text: String, _ sections: [Section] = Self.sections) -> [String] {
        RemoteTerminalFilter.apply(text, to: sections).flatMap(\.groups).flatMap(\.rows).map(\.terminalID)
    }

    @Test(arguments: [("zebra", ["t2"]), ("patches", ["t1"]), ("home/shop", ["t5"]), ("npm", ["t5"]), ("resume", ["t1"]), ("joe", ["t5"])])
    func eachFieldMatches(text: String, left: [String]) {
        #expect(ids(text) == left)
    }

    @Test(arguments: ["status", "t3", "tagged", "labelled", "client", "creator", "tooltip", "spoken", "title", "aa11"])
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
        let shown = RemoteTerminalFilter.apply("gordon", to: Self.sections)
        #expect(shown == [Self.sections[0]])
    }

    @Test func emptyGroupsAndServersGo() {
        let shown = RemoteTerminalFilter.apply("swift", to: Self.sections)
        #expect(shown.map(\.id) == ["aa11"])
        #expect(shown.first?.groups.map(\.group) == [.running])
        #expect(shown.first?.hiddenCount == 3)
    }

    @Test(arguments: [(RemoteTerminalRegistry.ServerStatus.unreachable(lastSeen: nil), true), (.unreachable(lastSeen: .distantPast), true),
                      (.signInRequired, true), (.checking, false), (.connected, false)])
    func aServerThatCantBeReachedOrNeedsASignInStays(status: RemoteTerminalRegistry.ServerStatus, stays: Bool) {
        var sections = Self.sections
        sections[1].status = status
        let shown = RemoteTerminalFilter.apply("zebra", to: sections)
        #expect(shown.map(\.id) == (stays ? ["aa11", "bb22"] : ["aa11"]))
        #expect(shown.dropFirst().allSatisfy { $0.groups.isEmpty })
    }

    @Test func theOrderStays() {
        #expect(ids("src") == ["t1", "t2", "t3"])
        #expect(ids("e") == ["t1", "t2", "t4", "t5"])
    }

    @Test(arguments: ["", "  ", "\n\t "])
    func withoutWordsNothingChanges(text: String) {
        var sections = Self.sections
        sections.append(Section(server: RemoteServerRef(pin: "cc33", name: "empty"), status: .connected, groups: [], hiddenCount: 2))
        #expect(RemoteTerminalFilter.apply(text, to: sections) == sections)
    }

    @Test func noMatchLeavesNoRow() {
        #expect(RemoteTerminalFilter.apply("nowhere", to: Self.sections).isEmpty)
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

    @Test func tabLeavesTheFieldOnly() {
        #expect(RemoteTerminalsKey.of(.tab, [], in: .filter) == .toList)
        #expect(RemoteTerminalsKey.of(.tab, .shift, in: .filter) == nil)
        #expect(RemoteTerminalsKey.of(.tab, [], in: .list) == nil)
    }
}
