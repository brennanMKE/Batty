// RunArrangementTests.swift

@testable import BattyKit
import BelfryProtocol
import Foundation
import Testing

@MainActor
struct RunArrangementTests {
    private typealias Fixtures = RunningProjectFixtures

    private func initial(_ layout: ProjectLayout) throws -> (ProjectRunDefinition, RunArrangement) {
        let definition = try ProjectRunDefinition.make(Fixtures.project(layout))
        return (definition, RunArrangement.initial(for: definition, layout: layout))
    }

    @Test(arguments: PaneLayout.allCases) func theInitialOneRoundTripsEveryLayoutPreset(preset: PaneLayout) throws {
        var layout = ProjectLayout.preset(preset)
        layout.root = layout.root.mappingPanes { index, _ in
            index == 1 ? ProjectPane(kind: .gitStatus, repositoryPath: "web", isHidden: true)
                : ProjectPane(kind: .terminal, tabs: [ProjectTab(title: "A\(index)"), ProjectTab(title: "B\(index)")], activeTab: 1)
        }
        layout.focusedSlot = layout.paneCount > 2 ? 2 : nil
        layout.splitFractions = layout.splitShape.map { count in (0..<count).map { $0 == 0 ? 0.6 : 0.4 / Double(count - 1) } }
        let (definition, arrangement) = try initial(layout)
        let text = try #require(arrangement.encoded())
        #expect(RunArrangement(decoding: text) == arrangement)

        // And shows what was saved.
        let run = Fixtures.run(definition.project.tabs.map { Fixtures.running($0.id, $0.title) })
        let plan = RunAttachPlan.make(run: run, terminals: [], arrangement: arrangement, savedLayout: nil)
        let shown = try #require(plan.layout)
        #expect(shown.root == layout.root)
        #expect(shown.focusedSlot == layout.focusedSlot)
        for (shown, saved) in zip(shown.splitFractions ?? [], layout.splitFractions ?? []) {
            for (shown, saved) in zip(shown, saved) { #expect(abs(shown - saved) < 1e-9) }
        }
        #expect(shown.splitFractions?.count == (layout.splitShape.isEmpty ? nil : layout.splitShape.count))
    }

    @Test func splitsInOneDirectionAreOne() throws {
        let inner = ProjectLayoutNode.split(direction: .horizontal, children: [.pane(.terminal()), .pane(.terminal())])
        let layout = ProjectLayout(root: .split(direction: .horizontal, children: [.pane(.terminal()), inner]), splitFractions: [[0.5, 0.5], [0.2, 0.8]])
        guard case .split(let split) = try initial(layout).1.root else { Issue.record("no Split"); return }
        #expect(split.children.count == 3)
        #expect(zip(split.sizes ?? [], [0.5, 0.1, 0.4]).allSatisfy { abs($0 - $1) < 1e-9 })
    }

    @Test func unknownNodesAndMembersSurviveARewrite() throws {
        let text = #"""
        {"v":1,"later":{"a":[1,2.5,null,true]},"titles":{"a":"Tests"},
         "root":{"split":"horizontal","sizes":[0.25,0.5,0.25],"gap":4,"children":[
           {"pane":["a"],"active":"a","zoom":1.5,"hidden":true},
           {"stack":["b",{"c":[]}],"note":"x"},
           {"view":{"kind":"map","place":[1]},"locked":false}]}}
        """#
        let written = try #require(RunArrangement(decoding: text)?.encoded())
        let decoder = JSONDecoder()
        #expect(try decoder.decode(ProjectJSONValue.self, from: Data(written.utf8)) == decoder.decode(ProjectJSONValue.self, from: Data(text.utf8)))
    }

    @Test func aSlotInTwoPlacesIsRefused() {
        #expect(RunArrangement(decoding: #"{"v":1,"root":{"pane":["a","a"]}}"#) == nil)
        #expect(RunArrangement(decoding: #"{"v":1,"root":{"split":"vertical","children":[{"pane":["a"]},{"pane":["b","a"]}]}}"#) == nil)
        #expect(RunArrangement(root: Fixtures.split(.vertical, [Fixtures.terminals("a"), Fixtures.terminals("a")])).encoded() == nil)
    }

    @Test func anotherVersionOrDeepNestingIsIgnored() {
        let good = #"{"v":1,"root":{"pane":["a"]}}"#
        #expect(RunArrangement(decoding: good) != nil)
        let deep = String(repeating: "[", count: 40) + String(repeating: "]", count: 40)
        let panes = (0..<65).map { #"{"pane":["s\#($0)"]}"# }.joined(separator: ",")
        for bad in [
            "", "null", "[]", "nope", good + good, #"{"root":{"pane":["a"]}}"#, #"{"v":2,"root":{"pane":["a"]}}"#, #"{"v":"1","root":{"pane":["a"]}}"#,
            #"{"v":1}"#, #"{"v":1,"root":[]}"#, #"{"v":1,"root":{"pane":["a b"]}}"#, #"{"v":1,"root":{"pane":[""]}}"#,
            #"{"v":1,"root":{"pane":["a"]},"later":\#(deep)}"#, #"{"v":1,"root":{"split":"horizontal","children":[\#(panes)]}}"#,
            #"{"v":1,"root":{"pane":["a"]},"later":"\#(String(repeating: "x", count: 65_536))"}"#,
        ] {
            #expect(RunArrangement(decoding: bad) == nil, "\(bad.prefix(60))")
        }
    }

    @Test func sizesThatMakeNoSenseAreIgnored() throws {
        for sizes in ["[1]", "[0,1]", "[-1,2]", "[1e300,1]", "[\"a\",1]", "3"] {
            let text = #"{"v":1,"root":{"split":"horizontal","sizes":\#(sizes),"children":[{"pane":["a"]},{"pane":["b"]}]}}"#
            guard case .split(let split) = try #require(RunArrangement(decoding: text)).root else { Issue.record("no Split"); return }
            #expect(split.sizes == nil, "\(sizes)")
        }
    }

    @Test func aViewWhoseKindIsNoPlainNameIsNotShown() throws {
        for kind in ["", "a b", "x\\u202ey", String(repeating: "k", count: 65), "terminal"] {
            let text = #"{"root":{"view":{"kind":"\#(kind)"}},"v":1}"#
            let arrangement = try #require(RunArrangement(decoding: text))
            guard case .unknown = arrangement.root else { Issue.record("shown: \(kind)"); continue }
            #expect(RunArrangement(decoding: try #require(arrangement.encoded())) == arrangement)
        }
    }

    @Test func titlesFromAServerAreCleaned() throws {
        let arrangement = try #require(RunArrangement(decoding: #"{"v":1,"root":{"pane":["a"]},"titles":{"a":"x\u202ey\nz","b":"\u200b","c":3}}"#))
        #expect(arrangement.titles == ["a": "xy z"])
    }

    @Test func itHoldsNoPathCommandOrTerminalID() throws {
        var random = RunningProjectRandom(state: 4_711)
        for round in 0..<300 {
            let layout = Fixtures.randomLayout(&random)
            guard let (definition, arrangement) = try? initial(layout) else { continue }
            let text = try #require(arrangement.encoded(), "round \(round)")
            #expect(RunArrangement(decoding: text) == arrangement, "round \(round)")
            for secret in ["/Users", "private", "swift test", "make", "a.png", ".."] { #expect(!text.contains(secret), "round \(round): \(secret)") }
            #expect(arrangement.root.leaves.flatMap(\.slots) == definition.project.tabs.map(\.id), "round \(round)")
        }
    }

    @Test func aTooLargeOneIsNotWritten() {
        var arrangement = RunArrangement(root: Fixtures.terminals("a"))
        #expect(arrangement.encoded() != nil)
        arrangement.others["later"] = .string(String(repeating: "x", count: 65_536))
        #expect(arrangement.encoded() == nil)
        var node = Fixtures.terminals("z")
        for index in 0..<20 { node = Fixtures.split(index % 2 == 0 ? .horizontal : .vertical, [Fixtures.terminals("s\(index)"), node]) }
        #expect(RunArrangement(root: node).encoded() == nil)
    }
}
