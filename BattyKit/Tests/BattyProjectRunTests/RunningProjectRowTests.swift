// RunningProjectRowTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import Testing

/// What a server says about its running Projects is cleaned before it is shown (#1133).
@MainActor
struct RunningProjectRowTests {
    private func rows(_ runs: RunSummary..., pin: String = "aa11") -> [RunningProjectRow] { RunningProjectRow.rows(from: RunList(runs: runs), pin: pin) }

    @Test func aRowSaysWhatTheServerSays() throws {
        let row = try #require(rows(RunningProjectRowFixtures.run(
            RunningProjectRowFixtures.id.uppercased(), color: "#7f52ff", icon: RunIcon(symbol: "hammer.fill"),
            connected: [RunConnection(controlledBy: .device(name: "MacBook", keyHash: "k"), name: "MacBook", slots: ["a"])])).first)
        #expect(row.id == ProjectRunKey(projectID: try #require(UUID(uuidString: RunningProjectRowFixtures.id)), pin: "aa11") && row.runID == "run")
        #expect(row.name == "Batty" && row.look.customColorHex == "#7F52FF" && row.runningTerminals == 2 && !row.isEnding)
        #expect(ProjectAppearance.systemName(symbol: row.look.symbol, customName: row.look.customSymbolName) == "hammer.fill")
        #expect(row.controllers == [.init(name: "MacBook", keyHash: "k")])
        #expect(rows(RunningProjectRowFixtures.run(state: .ending)).map(\.isEnding) == [true])
    }

    @Test func serverNamesAreCleaned() {
        let long = String(repeating: "a", count: 5000)
        let names = ["Bat\u{202E}ty\u{7}", " Two\nlines ", "\u{200B}\u{2066}", "", long]
        let shown = names.map { name in
            rows(RunningProjectRowFixtures.run(name: name, connected: [RunConnection(controlledBy: nil, name: name, slots: [])])).map { ($0.name, $0.controllers.map(\.name)) }.first
        }
        #expect(shown.map { $0?.0 } == ["Batty", "Two lines", "Unnamed Project", "Unnamed Project", String(long.prefix(BelfryProject.maxNameCharacters))])
        #expect(shown.map { $0?.1 } == [["Batty"], ["Two lines"], [], [], [String(long.prefix(BelfryProject.maxNameCharacters))]])
    }

    @Test func anIDThatIsNoUUIDIsSkipped() {
        #expect(rows(RunningProjectRowFixtures.run("../../etc"), RunningProjectRowFixtures.run(""), RunningProjectRowFixtures.run(RunningProjectRowFixtures.id + "0"), RunningProjectRowFixtures.run(run: "")).isEmpty)
        // A second run of one Project, also in other letters.
        #expect(rows(RunningProjectRowFixtures.run(run: "one"), RunningProjectRowFixtures.run(RunningProjectRowFixtures.id.uppercased(), run: "two")).map(\.runID) == ["one"])
        #expect(rows(RunningProjectRowFixtures.run(run: "old", state: .ended), RunningProjectRowFixtures.run(run: "new")).map(\.runID) == ["new"])
        let many = RunList(runs: (0..<300).map { _ in RunningProjectRowFixtures.run(UUID().uuidString) })
        #expect(RunningProjectRow.rows(from: many, pin: "aa11").count == 256)
    }

    @Test func anUnknownSymbolOrColorGetsTheDefault() {
        for color in ["7F52FF", "red", "#12345", "#1234567", "#\u{FF11}23456", " #12345", ""] {
            let row = rows(RunningProjectRowFixtures.run(color: color)).first
            #expect(row?.look.color == .blue && row?.look.customColorHex == nil, "\(color)")
        }
        func symbol(_ icon: RunIcon?) -> String? { rows(RunningProjectRowFixtures.run(icon: icon)).first.map { ProjectAppearance.systemName(symbol: $0.look.symbol, customName: $0.look.customSymbolName) } }
        #expect(symbol(RunIcon(symbol: "no.such.symbol", fallback: "bolt.horizontal")) == "bolt.horizontal")
        let standard = ProjectSymbol.default.resolvedSystemName
        #expect(symbol(RunIcon(symbol: "no.such.symbol", fallback: "nor.this")) == standard)
        #expect(symbol(RunIcon(symbol: String(repeating: "x", count: 100_000))) == standard && symbol(nil) == standard)
    }

    @Test func runsThatAreOverHaveNoRow() {
        #expect(rows(RunningProjectRowFixtures.run(state: .ended), RunningProjectRowFixtures.run(UUID().uuidString, state: .lost), RunningProjectRowFixtures.run(UUID().uuidString, state: .unknown("paused")),
                     RunningProjectRowFixtures.run(UUID().uuidString, running: 0), RunningProjectRowFixtures.run(UUID().uuidString, running: -1)).isEmpty)
    }

    @Test func theSameProjectOnTwoServersHasTwoRows() {
        let both = rows(RunningProjectRowFixtures.run()) + rows(RunningProjectRowFixtures.run(), pin: "bb22")
        #expect(Set(both.map(\.id)).count == 2)
    }

    @Test func rowsAreByName() {
        #expect(rows(RunningProjectRowFixtures.run(UUID().uuidString, name: "b 10"), RunningProjectRowFixtures.run(UUID().uuidString, name: "B 9"), RunningProjectRowFixtures.run(name: "a")).map(\.name) == ["a", "B 9", "b 10"])
    }
}
