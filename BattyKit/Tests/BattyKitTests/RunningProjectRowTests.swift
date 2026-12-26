// RunningProjectRowTests.swift

@testable import BattyKit
import BelfryProtocol
import Foundation
import Testing

/// What a server says about its running Projects is cleaned before it is shown (#1133).
@MainActor
struct RunningProjectRowTests {
    private static let id = "6f1c1d2a-6e43-4c49-9c1b-8f6a3c2e4b10"

    static func run(_ id: String = id, run: String = "run", name: String = "Batty", color: String? = nil, icon: RunIcon? = nil, state: RunState = .running,
                    running: Int = 2, connected: [RunConnection]? = nil) -> RunSummary {
        RunSummary(id: run, projectId: id, name: name, color: color, icon: icon, state: state, members: RunMemberCounts(total: max(running, 0) + 1, running: running, exited: 1),
                   membersRevision: 1, arrangementRevision: 1, connected: connected)
    }

    private func rows(_ runs: RunSummary..., pin: String = "aa11") -> [RunningProjectRow] { RunningProjectRow.rows(from: RunList(runs: runs), pin: pin) }

    @Test func aRowSaysWhatTheServerSays() throws {
        let row = try #require(rows(Self.run(
            Self.id.uppercased(), color: "#7f52ff", icon: RunIcon(symbol: "hammer.fill"),
            connected: [RunConnection(controlledBy: .device(name: "MacBook", keyHash: "k"), name: "MacBook", slots: ["a"])])).first)
        #expect(row.id == ProjectRunKey(projectID: try #require(UUID(uuidString: Self.id)), pin: "aa11") && row.runID == "run")
        #expect(row.name == "Batty" && row.look.customColorHex == "#7F52FF" && row.runningTerminals == 2 && !row.isEnding)
        #expect(ProjectAppearance.systemName(symbol: row.look.symbol, customName: row.look.customSymbolName) == "hammer.fill")
        #expect(row.controllers == [.init(name: "MacBook", keyHash: "k")])
        #expect(rows(Self.run(state: .ending)).map(\.isEnding) == [true])
    }

    @Test func serverNamesAreCleaned() {
        let long = String(repeating: "a", count: 5000)
        let names = ["Bat\u{202E}ty\u{7}", " Two\nlines ", "\u{200B}\u{2066}", "", long]
        let shown = names.map { name in
            rows(Self.run(name: name, connected: [RunConnection(controlledBy: nil, name: name, slots: [])])).map { ($0.name, $0.controllers.map(\.name)) }.first
        }
        #expect(shown.map { $0?.0 } == ["Batty", "Two lines", "Unnamed Project", "Unnamed Project", String(long.prefix(BelfryProject.maxNameCharacters))])
        #expect(shown.map { $0?.1 } == [["Batty"], ["Two lines"], [], [], [String(long.prefix(BelfryProject.maxNameCharacters))]])
    }

    @Test func anIDThatIsNoUUIDIsSkipped() {
        #expect(rows(Self.run("../../etc"), Self.run(""), Self.run(Self.id + "0"), Self.run(run: "")).isEmpty)
        // A second run of one Project, also in other letters.
        #expect(rows(Self.run(run: "one"), Self.run(Self.id.uppercased(), run: "two")).map(\.runID) == ["one"])
        #expect(rows(Self.run(run: "old", state: .ended), Self.run(run: "new")).map(\.runID) == ["new"])
        let many = RunList(runs: (0..<300).map { _ in Self.run(UUID().uuidString) })
        #expect(RunningProjectRow.rows(from: many, pin: "aa11").count == 256)
    }

    @Test func anUnknownSymbolOrColorGetsTheDefault() {
        for color in ["7F52FF", "red", "#12345", "#1234567", "#\u{FF11}23456", " #12345", ""] {
            let row = rows(Self.run(color: color)).first
            #expect(row?.look.color == .blue && row?.look.customColorHex == nil, "\(color)")
        }
        func symbol(_ icon: RunIcon?) -> String? { rows(Self.run(icon: icon)).first.map { ProjectAppearance.systemName(symbol: $0.look.symbol, customName: $0.look.customSymbolName) } }
        #expect(symbol(RunIcon(symbol: "no.such.symbol", fallback: "bolt.horizontal")) == "bolt.horizontal")
        let standard = ProjectSymbol.default.resolvedSystemName
        #expect(symbol(RunIcon(symbol: "no.such.symbol", fallback: "nor.this")) == standard)
        #expect(symbol(RunIcon(symbol: String(repeating: "x", count: 100_000))) == standard && symbol(nil) == standard)
    }

    @Test func runsThatAreOverHaveNoRow() {
        #expect(rows(Self.run(state: .ended), Self.run(UUID().uuidString, state: .lost), Self.run(UUID().uuidString, state: .unknown("paused")),
                     Self.run(UUID().uuidString, running: 0), Self.run(UUID().uuidString, running: -1)).isEmpty)
    }

    @Test func theSameProjectOnTwoServersHasTwoRows() {
        let both = rows(Self.run()) + rows(Self.run(), pin: "bb22")
        #expect(Set(both.map(\.id)).count == 2)
    }

    @Test func rowsAreByName() {
        #expect(rows(Self.run(UUID().uuidString, name: "b 10"), Self.run(UUID().uuidString, name: "B 9"), Self.run(name: "a")).map(\.name) == ["a", "B 9", "b 10"])
    }
}
