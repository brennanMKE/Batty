// ProjectEndSummaryTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import Testing

/// What End Project shows before it ends anything (#1022).
struct ProjectEndSummaryTests {
    private static let me = TerminalCreator.device(name: "Mac", keyHash: "me")
    private static let other = TerminalCreator.device(name: "MacBook", keyHash: "other")

    private static func info(_ id: String, title: String = "zsh", creator: TerminalCreator = me, front: Int32? = 10, _ change: (inout TerminalInfo) -> Void = { _ in }) -> TerminalInfo {
        var info = TerminalInfo(id: id, title: title, pid: 10, createdAt: .distantPast, columns: 80, rows: 24, creator: creator)
        info.foregroundPid = front
        change(&info)
        return info
    }

    private static func slot(_ id: String, _ title: String? = nil, creator: TerminalCreator = me, state: RunSlotState = .running, visible: Bool = true) -> RunSlot {
        RunSlot(slot: "s-\(id)", terminal: visible ? id : nil, state: state, title: title, creator: creator, visible: visible)
    }

    private static func summary(_ slots: [RunSlot], _ terminals: [TerminalInfo], notJoined: [String] = [], _ permissions: RemoteDevicePermissions = [.controlOwn], own: ProjectEndSummary.Own = .init()) -> ProjectEndSummary {
        ProjectEndSummary.make(run: RunningProjectFixtures.run(slots), terminals: terminals, notJoined: notJoined,
                               rights: .init(keyHash: "me", permissions: permissions), own: own, project: "Batty", server: "cameron")
    }

    @Test func agentsAndSharedTerminalsComeFirst() {
        let s = Self.summary(
            [Self.slot("a", "Shell"), Self.slot("b", "Server"), Self.slot("c", "Logs"), Self.slot("d", "Tests"), Self.slot("e", "Review")],
            [Self.info("a"), Self.info("b", title: "npm run dev", front: 20), Self.info("c") { ($0.controller, $0.observerCount) = ("MacBook", 2) },
             Self.info("d") { $0.observerCount = 1 }, Self.info("e") { $0.purpose = .agent }])
        #expect(s.rows.map(\.name) == ["Review", "Logs", "Tests", "Server", "Shell"])
        #expect(s.rows.map(\.detail) == ["An agent is working in it", "Controlled from MacBook \u{00B7} 2 other viewers", "1 other viewer", "Something is running: npm run dev", nil])
        #expect(s.title == "End \u{201C}Batty\u{201D} on cameron?" && s.message == "5 terminals end, with everything that runs in them." && s.confirmTitle == "End 5 Terminals")
        #expect(s.remarks.isEmpty && s.runID == "run" && s.revision == 3)
    }

    @Test func aProgramInFrontIsNamedByItsTitle() {
        let s = Self.summary([Self.slot("a", "Server"), Self.slot("b", "vim"), Self.slot("c", "Odd")],
                             [Self.info("a", title: "npm run dev", front: 20), Self.info("b", title: "vim", front: 20), Self.info("c", title: "\u{7}", front: 20)])
        #expect(s.rows.map(\.detail) == ["Something is running: npm run dev", "Something is running", "Something is running"])
    }

    @Test func aMissingPidIsNotCalledIdle() {
        let s = Self.summary([Self.slot("a", "A"), Self.slot("b", "B"), Self.slot("c", "C")], [Self.info("a", front: nil), Self.info("b") { $0.pid = nil }])
        #expect(s.rows.map(\.name) == ["A", "B", "C"], "one that the list lacks is shown too: the server would end it")
        #expect(s.rows.allSatisfy { $0.detail == "Can't tell whether something is running" })
    }

    @Test func ourOwnTabIsNoOtherViewer() {
        func detail(_ own: ProjectEndSummary.Own) -> String? {
            Self.summary([Self.slot("a", "A")], [Self.info("a") { ($0.controller, $0.observerCount) = ("Mac", 1) }], own: own).rows[0].detail
        }
        #expect(detail(.init(controlled: ["a"])) == "1 other viewer")
        #expect(detail(.init(watching: ["a": 1])) == "Controlled from Mac")
        #expect(detail(.init(controlled: ["a"], watching: ["a": 1])) == nil)
        #expect(detail(.init(watching: ["a": 3])) == "Controlled from Mac", "a list that is behind gives no negative number")
        #expect(detail(.init()) == "Controlled from Mac \u{00B7} 1 other viewer")
    }

    @Test func whatThisMacMayNotEndIsListedApart() {
        let slots = [Self.slot("own", "Mine"), Self.slot("other", "Deploy", creator: Self.other), Self.slot("agent", "Agent", creator: Self.other), Self.slot("x", visible: false)]
        let terminals = [Self.info("own"), Self.info("other", creator: Self.other), Self.info("agent", creator: Self.other) { $0.controllerPolicy = .creatorOnly }]
        let own = Self.summary(slots, terminals)
        #expect(own.rows.map(\.name) == ["Mine"] && own.staying.map(\.name) == ["Deploy", "Agent"] && own.hidden == 1)
        #expect(own.remarks == ["2 terminals keep running, since cameron doesn't let this Mac end them: Deploy, Agent.", "1 terminal keeps running, since this Mac may not see it."])
        let others = Self.summary(slots, terminals, [.controlOwn, .controlOthers])
        #expect(others.rows.map(\.name) == ["Mine", "Deploy"] && others.staying.map(\.name) == ["Agent"])
        #expect(others.remarks[0] == "1 terminal keeps running, since cameron doesn't let this Mac end it: Agent.")
        #expect(Self.summary(slots, terminals, []).rows.isEmpty, "without controlOwn it may end nothing")
        #expect(Self.summary(slots, terminals, [.controlOthers]).rows.isEmpty)
    }

    /// The server ends what has the run's label too, also when a program there copied it.
    @Test func whatOnlyHasTheRunsLabelIsShown() {
        let stray = Self.info("stray", title: "copy") { $0.labels = ["belfry.run": "run"] }
        let older = Self.info("older", title: "old") { $0.labels = ["batty.project": "x"] }
        let s = Self.summary([Self.slot("a", "A")], [Self.info("a"), stray, older], notJoined: ["older"])
        #expect(s.rows.map(\.id) == ["a", "stray"] && s.rows[1].slot == nil && s.staying.map(\.name) == ["old"])
    }

    @Test func endedAndEmptyPlacesAreNotCounted() {
        let s = Self.summary(
            [Self.slot("a", "A"), Self.slot("b", "B", state: .exited), Self.slot("c", "C", state: .lost), RunSlot(slot: "d", state: .empty), Self.slot("e", "E"), Self.slot("f", state: .exited, visible: false)],
            [Self.info("a"), Self.info("e") { $0.state = .exited(code: 0) }])
        #expect(s.rows.map(\.name) == ["A"] && s.staying.isEmpty && s.hidden == 0)
    }

    @Test func serverTextIsCleaned() {
        let s = Self.summary([Self.slot("a", "a\u{202E}b\nc"), Self.slot("b", "\u{200B}"), Self.slot("c")],
                             [Self.info("a", title: "one\u{1B}[31m\ntwo", front: 20) { $0.controller = "Mac\u{202E}Book" }, Self.info("b", title: "\u{7}") { $0.controller = "\u{7}" }, Self.info("c", title: "")])
        #expect(s.rows.map(\.name) == ["ab c", "Terminal 2", "Terminal 3"])
        #expect(s.rows[0].detail == "Controlled from MacBook \u{00B7} Something is running: one[31m two")
        #expect(s.rows[1].detail == "Controlled from another client")
    }

    @Test func oneTerminalIsSaidAsOne() {
        var s = Self.summary([Self.slot("a", "A")], [Self.info("a")])
        #expect(s.message == "1 terminal ends, with everything that runs in it." && s.confirmTitle == "End 1 Terminal")
        s.otherTabs = 0
        #expect(s.remarks.isEmpty)
        s.otherTabs = 1
        #expect(s.remarks == ["The Session stays open with its other Tab."])
        (s.otherTabs, s.hidden) = (2, 2)
        #expect(s.remarks == ["2 terminals keep running, since this Mac may not see them.", "The Session stays open with its 2 other Tabs."])
        #expect(s.unsavedRemark == nil && s.note(.asked) == nil && s.note(.changed) == "This Project changed." && s.note(.unanswered) == "cameron didn't answer. These still run.")
    }

    @Test func movedPanesAreMentioned() {
        var s = Self.summary([Self.slot("a", "A")], [Self.info("a")])
        s.isRearranged = true
        #expect(s.unsavedRemark == "Its Panes or Tabs were changed since it started, and may not be saved in it.")
    }

    @Test func addedTabsAreSaidFirst() {
        var s = Self.summary([Self.slot("a", "A")], [Self.info("a")])
        (s.isRearranged, s.unsavedTabs) = (true, 1)
        #expect(s.unsavedRemark == "1 Tab was added since the Project started, and may not be saved in it.")
    }
}
