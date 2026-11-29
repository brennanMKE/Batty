// ListCommandTests.swift

import BattyXPCCore
import Foundation
import Testing
@testable import batty

struct ListCommandTests {
    nonisolated static let windowA = UUID()
    nonisolated static let windowB = UUID()
    nonisolated static let splitSession = UUID()
    nonisolated static let mutedSession = UUID()
    nonisolated static let otherSession = UUID()
    nonisolated static let leftPane = UUID()
    nonisolated static let hiddenPane = UUID()
    nonisolated static let mutedPane = UUID()
    nonisolated static let otherPane = UUID()
    nonisolated static let tab1 = UUID()
    nonisolated static let tab2 = UUID()
    nonisolated static let tab3 = UUID()
    nonisolated static let tab4 = UUID()
    nonisolated static let tab5 = UUID()

    private static func pane(_ id: UUID, tabs: [UUID], hidden: Bool = false) -> TopologyPanePayload {
        TopologyPanePayload(
            id: id, isHidden: hidden, isFocused: !hidden, activeTabID: tabs[0],
            tabs: tabs.enumerated().map { TopologyTabPayload(id: $1, title: "tab \($0)", workingDirectory: "/tmp", isActive: $0 == 0) },
            kind: .terminal
        )
    }

    static var fixture: TopologyPayload {
        let split = TopologySessionPayload(
            id: splitSession, name: "split", path: "/work", isActive: true, focusedPaneID: leftPane,
            root: .split(id: UUID(), direction: .horizontal, ratio: 0.5,
                         left: .leaf(pane: pane(leftPane, tabs: [tab1, tab2])),
                         right: .leaf(pane: pane(hiddenPane, tabs: [tab3], hidden: true))),
            reminder: TopologyReminderPayload(id: UUID(), dueAt: "2026-11-29T09:00:00Z", note: "check", kind: .tomorrow, createdAt: "2026-11-28T09:00:00Z")
        )
        let muted = TopologySessionPayload(
            id: mutedSession, name: "muted", path: nil, isActive: false, focusedPaneID: mutedPane,
            root: .leaf(pane: pane(mutedPane, tabs: [tab4])), muted: true
        )
        let other = TopologySessionPayload(
            id: otherSession, name: "other", path: "/other", isActive: true, focusedPaneID: otherPane,
            root: .leaf(pane: pane(otherPane, tabs: [tab5]))
        )
        return TopologyPayload(pid: 42, windows: [
            TopologyWindowPayload(id: windowA, selectedSessionID: splitSession, sessions: [split, muted]),
            TopologyWindowPayload(id: windowB, selectedSessionID: otherSession, sessions: [other]),
        ])
    }

    private func object(_ data: Data) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func entries(_ data: Data, key: String) throws -> [[String: Any]] {
        let top = try object(data)
        #expect(Set(top.keys) == [key])
        return try #require(top[key] as? [[String: Any]])
    }

    @Test func jsonWithoutScopeIsTheFullTopology() throws {
        let fixture = Self.fixture
        let data = try ListCommand.jsonData(fixture, scope: nil)
        #expect(try JSONDecoder().decode(TopologyPayload.self, from: data) == fixture)
        #expect(Set(try object(data).keys) == ["pid", "windows"])
    }

    @Test func jsonSessionsScopeIsFlatAndOmitsTheTree() throws {
        let sessions = try entries(try ListCommand.jsonData(Self.fixture, scope: .sessions), key: "sessions")
        #expect(sessions.count == 3)
        for entry in sessions {
            #expect(entry["windowID"] != nil)
            #expect(entry["paneCount"] != nil)
            #expect(entry["root"] == nil)
        }
        let byID = Dictionary(uniqueKeysWithValues: sessions.map { ($0["id"] as! String, $0) })
        let split = try #require(byID[Self.splitSession.uuidString])
        #expect(split["paneCount"] as? Int == 2)
        #expect(split["reminder"] != nil)
        #expect(split["muted"] == nil)
        let muted = try #require(byID[Self.mutedSession.uuidString])
        #expect(muted["muted"] as? Bool == true)
        #expect(muted["reminder"] == nil)
        #expect(byID[Self.otherSession.uuidString]?["windowID"] as? String == Self.windowB.uuidString)
    }

    @Test func jsonPanesScopeIsFlatWithParentIDs() throws {
        let panes = try entries(try ListCommand.jsonData(Self.fixture, scope: .panes), key: "panes")
        #expect(panes.map { $0["id"] as? String } == [Self.leftPane, Self.hiddenPane, Self.mutedPane, Self.otherPane].map(\.uuidString))
        for entry in panes {
            #expect(entry["sessionID"] != nil)
            #expect(entry["windowID"] != nil)
            #expect(entry["kind"] as? String == "terminal")
            #expect(entry["tabs"] is [Any])
        }
        #expect(panes[1]["isHidden"] as? Bool == true)
        #expect(panes[1]["sessionID"] as? String == Self.splitSession.uuidString)
        #expect(panes[3]["windowID"] as? String == Self.windowB.uuidString)
    }

    @Test func jsonTabsScopeIsFlatWithParentIDs() throws {
        let tabs = try entries(try ListCommand.jsonData(Self.fixture, scope: .tabs), key: "tabs")
        #expect(tabs.count == 5)
        for entry in tabs {
            #expect(entry["paneID"] != nil)
            #expect(entry["sessionID"] != nil)
            #expect(entry["windowID"] != nil)
            #expect(entry["title"] is String)
        }
        #expect(tabs[1]["id"] as? String == Self.tab2.uuidString)
        #expect(tabs[1]["paneID"] as? String == Self.leftPane.uuidString)
    }

    @Test func sessionFilterKeepsOnlyThatSessionAndItsWindow() throws {
        let filtered = try #require(ListCommand.filtered(Self.fixture, sessionID: Self.mutedSession))
        #expect(filtered.windows.map(\.id) == [Self.windowA])
        #expect(filtered.windows[0].sessions.map(\.id) == [Self.mutedSession])
        #expect(filtered.pid == 42)
    }

    @Test func sessionFilterReturnsNilForAnUnknownSession() {
        #expect(ListCommand.filtered(Self.fixture, sessionID: UUID()) == nil)
    }

    @Test func sessionFilterThenPanesScopeListsOnlyThatSessionsPanes() throws {
        let filtered = try #require(ListCommand.filtered(Self.fixture, sessionID: Self.splitSession))
        let panes = try entries(try ListCommand.jsonData(filtered, scope: .panes), key: "panes")
        #expect(panes.map { $0["id"] as? String } == [Self.leftPane, Self.hiddenPane].map(\.uuidString))
        #expect(panes.allSatisfy { $0["sessionID"] as? String == Self.splitSession.uuidString })
    }

    @Test func plainTextLinesHonorScopeAndFilter() throws {
        let filtered = try #require(ListCommand.filtered(Self.fixture, sessionID: Self.otherSession))
        let lines = ListCommand.plainTextLines(filtered, scope: .panes, includeDimensions: false)
        #expect(lines.count == 1)
        #expect(lines[0].hasPrefix("pane \(Self.otherPane.uuidString) session=\(Self.otherSession.uuidString)"))
    }

    @Test func parsesSessionAndSelfAndScope() throws {
        let own = try ListCommand.parse(["panes", "--self", "--json"])
        #expect(own.scope == .panes)
        #expect(own.`self`)
        #expect(own.json)
        let id = UUID().uuidString
        let other = try ListCommand.parse(["tabs", "--session", id])
        #expect(other.scope == .tabs)
        #expect(other.session == id)
        #expect(!other.`self`)
    }

    @Test func sessionAndSelfTogetherFailValidation() {
        #expect(throws: (any Error).self) {
            _ = try ListCommand.parse(["--session", UUID().uuidString, "--self"])
        }
    }
}
