// ShownArrangementTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BattyXPCCore
import Foundation
import Testing

@MainActor
struct ShownArrangementTests {
    private static let gordon = RemoteServerRef(pin: "gordon", name: "gordon")

    // MARK: - Fixtures

    private func tab(_ slot: String?, terminal: String? = "t", on server: RemoteServerRef = gordon, title: String? = nil) -> TabRuntime {
        let request: RemoteTerminalRequest = terminal.map { .runMember(terminalID: $0) } ?? .create(workingDirectory: nil, command: nil, labels: [:], tags: [])
        let tab = TabRuntime(titleOverride: title, remote: RemoteTabSpec(server: server, request: request, channel: FakeRemoteChannel(), clock: TestClock()))
        tab.runSlot = slot
        return tab
    }

    private func pane(_ tabs: TabRuntime...) -> SplitTreeNode { .leaf(PaneRuntime(tabs: tabs)) }

    private func view(_ kind: PaneContentKind, on server: RemoteServerRef? = gordon, _ content: (any PaneContentLifecycle)? = nil) -> SplitTreeNode {
        .leaf(PaneRuntime(kind: kind, source: server.map(PaneSource.server) ?? .thisMac, isSessionSelected: false, contentFactory: { _ in content }))
    }

    private func restoring(_ kind: PaneContentKind, _ spec: HostLayoutRestorer.ViewSpec) -> SplitTreeNode {
        view(kind, RemoteViewRestoringPaneContent(restored: .init(record: .init(pin: "gordon", kind: kind), spec: spec, pinned: nil), tabLookup: { _ in nil }))
    }

    private func split(_ direction: SplitDirection, _ ratio: Double, _ left: SplitTreeNode, _ right: SplitTreeNode) -> SplitTreeNode {
        .split(id: UUID(), direction: direction, ratio: SplitRatio(ratio), left: left, right: right)
    }

    private func shown(_ root: SplitTreeNode, home: String? = nil) -> ShownArrangement {
        ShownArrangement(tree: SplitTree(root: root), pin: "gordon", folder: "/srv/app", home: home)
    }

    private func text(_ tree: ShownArrangement.Tree?) -> String {
        switch tree {
        case nil: return "-"
        case .leaf(let pane)?:
            switch pane.content {
            case .terminals(let slots): return slots.joined()
            case .view(let view): return [view.kind, view.repositoryPath, view.predicate, view.level].compactMap { $0 }.joined(separator: ":")
            }
        case .split(let split)?:
            return (split.direction == .horizontal ? "H(" : "V(") + zip(split.children, split.shares).map { "\(text($0)) \(Int(($1 * 100).rounded()))" }.joined(separator: " ") + ")"
        }
    }

    // MARK: - What belongs to the run

    @Test func localTabsAndOtherServersAreLeftOut() {
        let local = TabRuntime(workingDirectory: "/tmp", hostBridgeFactory: .disabled)
        let elsewhere = tab("x", on: RemoteServerRef(pin: "rimu", name: "rimu"))
        let arrangement = shown(split(.horizontal, 0.5, pane(tab("a", title: " Tests\n"), local, tab(nil), elsewhere, tab("b")), view(.gitStatus, on: nil)))
        #expect(text(arrangement.root) == "ab")
        #expect(arrangement.titles == ["a": "Tests"])
    }

    @Test func aPaneOfOnlyLocalTabsClosesUp() {
        // Thirds, and this Mac's Pane took as much from each of the others.
        let local = pane(TabRuntime(workingDirectory: "/tmp", hostBridgeFactory: .disabled))
        #expect(text(shown(split(.horizontal, 1 / 3, pane(tab("a")), split(.horizontal, 0.5, local, pane(tab("b"))))).root) == "H(a 50 b 50)")
        #expect(text(shown(split(.horizontal, 0.5, pane(tab("a")), split(.vertical, 0.5, local, split(.horizontal, 0.5, pane(tab("b")), pane(tab("c")))))).root) == "H(a 50 b 25 c 25)")
        #expect(shown(local).root == nil)
    }

    @Test func aGridKeepsAllItsSizes() {
        let grid = split(.horizontal, 0.7, split(.vertical, 0.2, pane(tab("a")), pane(tab("c"))), split(.vertical, 0.6, pane(tab("b")), pane(tab("d"))))
        #expect(text(shown(grid).root) == "H(V(a 20 c 80) 70 V(b 60 d 40) 30)")
    }

    @Test func aTabWithoutATerminalWaits() {
        #expect(text(shown(split(.horizontal, 0.5, pane(tab("a"), tab("b", terminal: nil)), pane(tab("c", terminal: nil)))).root) == "a")
    }

    @Test func aViewSaysWhatAProjectWouldSave() {
        let views = [
            restoring(.gitStatus, .gitStatus(path: "/srv/app")), restoring(.gitStatus, .gitStatus(path: "/srv/app/web/x")), restoring(.gitStatus, .gitStatus(path: "/etc")),
            restoring(.logs, .logs(.init(predicate: "x", level: .debug))), restoring(.logs, .logs(.init(predicate: " "))), view(.processStatus), view(.systemMetrics),
            view(.lmStudioDashboard, on: nil), view(.unavailable, on: nil, UnavailableViewPaneContent(storedPane: ProjectPane(unrecognized: .init(kind: "map", object: ["kind": .string("map")])))),
        ]
        let root = views.dropFirst().reduce(views[0]) { split(.vertical, 0.5, $0, $1) }
        #expect((shown(root).root?.leaves ?? []).map { text(.leaf($0)) }
            == ["git-status", "git-status:web/x", "git-status", "logs:x:debug", "logs", "process-status", "system-metrics", "lm-studio-dashboard", "map"])
        // Views of this Mac or of another server aren't the Project's.
        #expect(shown(view(.systemMetrics, on: nil)).root == nil && shown(view(.logs, on: RemoteServerRef(pin: "rimu", name: "rimu"))).root == nil)
    }

    @Test func focusActiveTabAndHidingChangeNothing() throws {
        let tree = SplitTree(root: split(.horizontal, 0.5, pane(tab("a"), tab("b")), pane(tab("c"))))
        func now() -> ShownArrangement { ShownArrangement(tree: tree, pin: "gordon", folder: "/srv/app") }
        let before = now()
        let panes = tree.allPanes
        tree.focusedPaneID = panes[1].id
        panes[0].activeTabID = panes[0].tabs[1].id
        panes[0].isHidden = true
        #expect(now() == before)
        // A swap is one, by the Panes' own ids.
        tree.swapPanes(id: panes[0].id, with: panes[1].id)
        #expect(now().root?.leaves == before.root?.leaves.reversed())
    }

    @Test func itIsKeptAsText() throws {
        let arrangement = shown(split(.horizontal, 0.25, pane(tab("a", title: "Tests")), split(.vertical, 0.5, restoring(.gitStatus, .gitStatus(path: "/srv/app/web")), pane(tab("b")))))
        #expect(try JSONDecoder().decode(ShownArrangement.self, from: JSONEncoder().encode(arrangement)) == arrangement)
    }
}
