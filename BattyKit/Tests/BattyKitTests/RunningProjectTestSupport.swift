// RunningProjectTestSupport.swift

@testable import BattyKit
import BelfryProtocol
import Foundation

/// SplitMix64: the same Projects and runs every time.
nonisolated struct RunningProjectRandom: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func chance(_ percent: Int) -> Bool { Int.random(in: 0..<100, using: &self) < percent }

    mutating func uuid() -> UUID {
        let (a, b) = (next(), next())
        let bytes = (0..<8).map { UInt8(truncatingIfNeeded: a >> ($0 * 8)) } + (0..<8).map { UInt8(truncatingIfNeeded: b >> ($0 * 8)) }
        return bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }
}

@MainActor
enum RunningProjectFixtures {
    static let projectID = UUID(uuidString: "6F1C1D2A-6E43-4C49-9C1B-8F6A3C2E4B10")!

    static func project(_ layout: ProjectLayout, folder: String = "~/Developer/site", runs: Bool = true) -> Project {
        Project(id: projectID, name: "Site", rootPath: "/Users/someone/private/site", color: .violet, symbol: .hammer, layout: layout,
                runStartupCommandsOnOpen: runs, remote: ProjectRemote(serverKeyHash: "pin", serverName: "gordon", rootPath: folder), opensOn: .remote)
    }

    static func project(tabs: [ProjectTab], folder: String = "~/Developer/site", runs: Bool = true) -> Project {
        project(ProjectLayout(root: .pane(.terminal(tabs: tabs))), folder: folder, runs: runs)
    }

    static func run(_ slots: [RunSlot], state: RunState = .running) -> RunStatus {
        RunStatus(id: "run", projectId: projectID.uuidString.lowercased(), state: state, membersRevision: 3,
                  snapshot: RunSnapshotSummary(name: "Site", folder: "~/Developer/site", tabs: 2), slots: slots, connected: [],
                  arrangementRevision: 1, startedAt: Date(timeIntervalSince1970: 1_800_000_000), startedBy: .local("book"))
    }

    static func running(_ slot: String, _ title: String? = nil, terminal: String? = nil) -> RunSlot {
        RunSlot(slot: slot, terminal: terminal ?? "t-\(slot)", state: .running, title: title)
    }

    static func info(_ id: String, title: String = "zsh", description: String? = nil) -> TerminalInfo {
        TerminalInfo(id: id, title: title, createdAt: Date(timeIntervalSince1970: 1_800_000_000), columns: 80, rows: 24, description: description)
    }

    static func terminals(_ slots: String..., active: String? = nil, hidden: Bool = false) -> RunArrangement.Node {
        .terminals(.init(slots: slots, active: active, isHidden: hidden))
    }

    static func gitStatus(_ folder: String = "web") -> RunArrangement.Node {
        .view(.init(kind: "git-status", object: ["kind": .string("git-status"), "repositoryPath": .string(folder)]))
    }

    static func split(_ direction: SplitDirection, _ children: [RunArrangement.Node], _ sizes: [Double]? = nil) -> RunArrangement.Node {
        .split(.init(direction: direction, children: children, sizes: sizes))
    }

    /// The slots of each Pane of the plan, `[]` for a view.
    static func slots(_ plan: RunAttachPlan) -> [[String]] {
        (plan.layout?.panes ?? []).indices.map { pane in plan.tabs.filter { $0.pane == pane }.map(\.slot) }
    }

    /// A saved layout with Splits in Splits, views, hidden Panes and sizes.
    static func randomLayout(_ random: inout RunningProjectRandom, depth: Int = 3) -> ProjectLayout {
        var fractions: [[Double]] = []
        func node(_ depth: Int) -> ProjectLayoutNode {
            if depth > 0, random.chance(55) {
                let count = Int.random(in: 2...3, using: &random)
                let weights = (0..<count).map { _ in Double.random(in: 0.2...1, using: &random) }
                fractions.append(weights.map { $0 / weights.reduce(0, +) })
                return .split(direction: random.chance(50) ? .horizontal : .vertical, children: (0..<count).map { _ in node(depth - 1) })
            }
            var pane: ProjectPane
            switch Int.random(in: 0..<10, using: &random) {
            case 0: pane = ProjectPane(kind: .gitStatus, repositoryPath: ["../../etc", "web", nil].randomElement(using: &random)!)
            case 1: pane = ProjectPane(kind: .logs, logPredicate: "process == \"x\"", logLevel: "debug")
            case 2: pane = ProjectPane(unrecognized: UnrecognizedProjectPane(kind: "map", object: ["kind": .string("map"), "path": .string("/Users/someone/private")]))
            default:
                let tabs = (0..<Int.random(in: 1...3, using: &random)).map { _ in randomTab(&random) }
                pane = ProjectPane(kind: .terminal, tabs: tabs, background: TerminalBackgroundSettings(imagePath: "/Users/someone/private/a.png"),
                                   activeTab: Int.random(in: 0...3, using: &random))
            }
            pane.isHidden = random.chance(20)
            return .pane(pane)
        }
        let root = node(depth)
        return ProjectLayout(root: root, focusedSlot: Int.random(in: 0...3, using: &random),
                             splitFractions: random.chance(70) && !fractions.isEmpty ? fractions : nil)
    }

    static let awkwardText = ["Tests", "", "  ", "a\u{202E}b", "one\r\ntwo\u{2028}three", "\u{0}\u{7}", "\u{200B}\u{2060}", String(repeating: "é", count: 300),
                              String(repeating: "👩‍👩‍👧‍👦", count: 40), "👍🏽 ok", "\"quoted\\\"", "e" + String(repeating: "\u{301}", count: 400)]

    static func randomTab(_ random: inout RunningProjectRandom) -> ProjectTab {
        ProjectTab(title: ([nil] + awkwardText).randomElement(using: &random)!,
                   workingDirectory: [".", "", "web", "../../../etc", "a/./b/../c", "~", "~root/x", "/etc", "web//"].randomElement(using: &random)!,
                   startupCommand: [nil, "", " \n ", "swift test", "a\u{1B}[31m\nb\u{202E}\n\n", "make\r\n"].randomElement(using: &random)!)
    }
}
