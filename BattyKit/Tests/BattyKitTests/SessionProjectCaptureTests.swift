// SessionProjectCaptureTests.swift

import BattyXPCCore
import Foundation
import Testing
@testable import BattyKit

private let noContent: @MainActor (PaneContentKind) -> (any PaneContentLifecycle)? = { _ in nil }
private let home = "/Users/test"
private let root = "/Users/test/proj"

@MainActor
private func tab(_ cwd: String? = nil, title: String? = nil) -> TabRuntime {
    TabRuntime(titleOverride: title, workingDirectory: cwd)
}

@MainActor
private func pane(_ kind: PaneContentKind = .terminal, tabs: [TabRuntime]? = nil, hidden: Bool = false) -> PaneRuntime {
    PaneRuntime(tabs: tabs, isHidden: hidden, kind: kind, contentFactory: noContent)
}

private func split(_ direction: SplitDirection, _ ratio: Double, _ left: SplitTreeNode, _ right: SplitTreeNode) -> SplitTreeNode {
    .split(id: UUID(), direction: direction, ratio: SplitRatio(ratio), left: left, right: right)
}

private func split(_ direction: SplitDirection, _ left: SplitTreeNode, _ right: SplitTreeNode) -> SplitTreeNode {
    split(direction, 0.5, left, right)
}

@MainActor
private func session(_ node: SplitTreeNode, title: String = "Session 1", colorIndex: Int = 0) -> SessionRuntime {
    SessionRuntime(title: title, tree: SplitTree(root: node), colorIndex: colorIndex)
}

@MainActor
private func capture(_ node: SplitTreeNode, root requested: String? = nil, git: @escaping @MainActor (PaneRuntime) -> String? = { _ in nil }) -> SessionProjectCapture {
    SessionProjectCapture.capture(session: session(node), root: requested, homeDirectory: home, gitDirectory: git)
}

@MainActor
private func terminals(_ count: Int, cwd: String = root) -> [SplitTreeNode] {
    (0..<count).map { _ in .leaf(pane(tabs: [tab(cwd)])) }
}

@MainActor
struct SessionProjectCaptureHomeRootTests {
    @Test func aSessionAtHomeCapturesHomeRootWithANote() {
        let captured = capture(.leaf(pane(tabs: [tab(home)])))
        #expect(captured.rootPath == home)
        #expect(!captured.rootIsFallback)
        #expect(captured.notes[.root] != nil)
    }

    @Test func aRequestedHomeRootAddsNoNote() {
        let captured = capture(.leaf(pane(tabs: [tab(home)])), root: home)
        #expect(captured.rootPath == home)
        #expect(captured.notes[.root] == nil)
    }

    @Test func privateAndPublicTmpSpellingsOfOneFolderCompareEqual() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("capture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let plain = folder.path.hasPrefix("/private/") ? String(folder.path.dropFirst("/private".count)) : folder.path
        let prefixed = "/private" + plain

        #expect(SessionProjectCapture.relativePath(of: prefixed, in: plain) == ".")
        #expect(SessionProjectCapture.relativePath(of: plain, in: prefixed) == ".")

        for (rootSpelling, gitSpelling) in [(plain, prefixed), (prefixed, plain)] {
            let git = pane(.gitStatus)
            let node = split(.horizontal, .leaf(pane(tabs: [tab(rootSpelling)])), .leaf(git))
            let captured = SessionProjectCapture.capture(session: session(node), root: rootSpelling, homeDirectory: home, gitDirectory: { $0 === git ? gitSpelling : nil })
            #expect(captured.notes[.repository(slot: 1)] == nil)
            #expect(captured.notes.isEmpty)
        }
    }
}

@MainActor
struct SessionProjectCaptureTopologyTests {
    @Test(arguments: PaneLayout.allCases.filter { $0 != .twoByTwoGrid })
    func aSessionArrangedWithAPresetCapturesAsThatPreset(layout: PaneLayout) {
        let tree = SplitTree()
        layout.apply(to: tree)
        let session = SessionRuntime(title: "x", tree: tree)

        let captured = SessionProjectCapture.capture(session: session, homeDirectory: home)

        #expect(captured.layout.preset == layout)
        #expect(captured.layout.paneCount == layout.paneCount)
        #expect(captured.layout.root == ProjectLayout.preset(layout).root)
    }

    @Test func aHandBuiltRowMajorGridIsTheGridPreset() {
        let top = split(.horizontal, terminals(2)[0], terminals(2)[1])
        let bottom = split(.horizontal, terminals(2)[0], terminals(2)[1])
        let captured = capture(split(.vertical, top, bottom))

        #expect(captured.layout.preset == .twoByTwoGrid)
        #expect(captured.layout.root == ProjectLayout.preset(.twoByTwoGrid).root)
    }

    @Test func theGridThatPaneLayoutApplyBuildsIsTheGridPresetInRowMajorSlotOrder() {
        let tree = SplitTree()
        PaneLayout.twoByTwoGrid.apply(to: tree)
        let session = SessionRuntime(title: "x", tree: tree)
        for (index, pane) in tree.allPanes.enumerated() {
            pane.tabs[0].terminal.configuration.workingDirectory = "\(root)/p\(index)"
        }
        // allPanes is column-major here: top-left, bottom-left, top-right, bottom-right.
        let captured = SessionProjectCapture.capture(session: session, root: root, homeDirectory: home)

        #expect(captured.layout.preset == .twoByTwoGrid)
        #expect(captured.layout.root == ProjectLayout.preset(.twoByTwoGrid).root.withPanes(captured.layout.panes))
        #expect(captured.layout.panes.map { $0.tabs[0].workingDirectory } == ["p0", "p2", "p1", "p3"])
    }

    @Test func columnMajorGridNotesFollowTheirPanesToTheirNewSlots() {
        let tree = SplitTree()
        PaneLayout.twoByTwoGrid.apply(to: tree)
        let session = SessionRuntime(title: "x", tree: tree)
        tree.allPanes[1].tabs[0].terminal.configuration.workingDirectory = "/elsewhere"
        let captured = SessionProjectCapture.capture(session: session, root: root, homeDirectory: home)

        #expect(captured.notes.keys.contains(.tabDirectory(slot: 2, tab: 0)))
        #expect(!captured.notes.keys.contains(.tabDirectory(slot: 1, tab: 0)))
    }

    @Test func originsFollowTheGridOrder() {
        func serverPane(_ kind: PaneContentKind) -> SplitTreeNode {
            .leaf(PaneRuntime(kind: kind, source: .server(RemoteServerRef(pin: "aa11", name: "gordon")), isSessionSelected: false, contentFactory: { _ in nil }))
        }
        let left = split(.vertical, terminals(1)[0], serverPane(.systemMetrics))
        let right = split(.vertical, .leaf(pane(tabs: [tab("/elsewhere"), tab(root)])), .leaf(pane(.gitStatus)))
        let remote = ProjectRemote(serverKeyHash: "aa11", serverName: "gordon", rootPath: "/srv")
        let captured = SessionProjectCapture.capture(
            session: session(split(.horizontal, left, right)), root: root, homeDirectory: home, remote: remote, gitDirectory: { _ in "/elsewhere" })
        #expect(captured.layout.preset == .twoByTwoGrid)
        #expect(captured.layout.panes.map(\.kind) == [.terminal, .terminal, .systemMetrics, .gitStatus])
        #expect(captured.origins == CaptureOrigins(
            tabs: [0: [.thisMac], 1: [.thisMac, .thisMac]], views: [2: .server(pin: "aa11", name: "gordon"), 3: .thisMac], measuredFor: remote))
        #expect(Set(captured.notes.keys) == [.tabDirectory(slot: 1, tab: 0), .repository(slot: 3)])
    }

    @Test func aRemoteTabHasNoFolderOnThisMac() {
        let request = RemoteTerminalRequest.create(workingDirectory: root + "/web", command: nil, labels: [:], tags: [])
        let remote = TabRuntime(remote: RemoteTabSpec(server: RemoteServerRef(pin: "aa11", name: "gordon"), request: request, channel: FakeRemoteChannel(), clock: TestClock()))
        remote.applyReportedWorkingDirectory(root + "/web")
        #expect(SessionProjectCapture.workingDirectory(of: remote) == nil)

        let captured = capture(.leaf(pane(tabs: [remote, tab(root), tab(root + "/src")])))
        #expect(captured.rootPath == root)
        #expect(captured.layout.panes[0].tabs.map(\.workingDirectory) == [".", ".", "src"])
        #expect(Set(captured.notes.keys) == [.tabDirectory(slot: 0, tab: 0)])
    }

    @Test func aDifferentFourPaneNestIsStillCustom() {
        let leaf = terminals(4)
        let captured = capture(split(.horizontal, split(.vertical, leaf[0], leaf[1]), split(.vertical, leaf[2], split(.vertical, leaf[3], terminals(1)[0]))))
        let four = capture(split(.vertical, split(.horizontal, leaf[0], leaf[1]), split(.horizontal, leaf[2], split(.vertical, leaf[3], terminals(1)[0]))))

        #expect(captured.layout.preset == nil)
        #expect(four.layout.preset == nil)
        let mixed = capture(split(.horizontal, split(.vertical, terminals(1)[0], terminals(1)[0]), split(.horizontal, terminals(1)[0], terminals(1)[0])))
        #expect(mixed.layout.preset == nil)
    }

    @Test func aTreeThreeLevelsDeepIsCustomAndKeepsItsTopology() {
        let a = terminals(1)[0], b = terminals(1)[0], c = terminals(1)[0], d = terminals(1)[0]
        let captured = capture(split(.horizontal, split(.vertical, a, split(.horizontal, b, c)), d))

        #expect(captured.layout.preset == nil)
        let leaf = ProjectLayoutNode.pane(.terminal())
        #expect(captured.layout.root == .split(direction: .horizontal, children: [
            .split(direction: .vertical, children: [leaf, .split(direction: .horizontal, children: [leaf, leaf])]),
            leaf,
        ]))
    }

    @Test func sameDirectionNestingOnEitherSideIsOneNarySplit() {
        let a = terminals(3)
        let rightNested = capture(split(.horizontal, a[0], split(.horizontal, a[1], a[2])))
        let b = terminals(3)
        let leftNested = capture(split(.horizontal, split(.horizontal, b[0], b[1]), b[2]))

        #expect(rightNested.layout.preset == .threeColumns)
        #expect(leftNested.layout.preset == .threeColumns)
        #expect(rightNested.layout.root == leftNested.layout.root)
    }

    @Test func capturesFractionsOfAFlattenedChain() {
        // (a | (b | c)) at 0.2, then 0.25 of the rest: a 0.2, b 0.2, c 0.6;
        // the vertical split inside a is its own list.
        let a = split(.vertical, 0.7, terminals(1)[0], terminals(1)[0])
        let captured = capture(split(.horizontal, 0.2, a, split(.horizontal, 0.25, terminals(1)[0], terminals(1)[0])))
        #expect(captured.layout.splitFractions == [[0.2, 0.2, 0.6], [0.7, 0.3]])
        #expect(captured.layout.validFractions() != nil)
    }

    @Test func columnMajorGridPermutesFractions() {
        let left = split(.vertical, 0.3, terminals(1)[0], terminals(1)[0])
        let right = split(.vertical, 0.6, terminals(1)[0], terminals(1)[0])
        let captured = capture(split(.horizontal, 0.4, left, right))
        #expect(captured.layout.preset == .twoByTwoGrid)
        #expect(captured.layout.splitFractions == [[0.3, 0.7], [0.4, 0.6], [0.4, 0.6]])
        #expect(captured.layout.validFractions() != nil)
    }

    @Test func capturesHiddenPanesActiveTabsAndFocus() {
        let first = pane(tabs: [tab(root), tab(root), tab(root)])
        first.activeTabID = first.tabs[2].id
        let second = pane(tabs: [tab(root)], hidden: true)
        let third = pane(tabs: [tab(root)])
        let session = session(split(.horizontal, .leaf(first), split(.horizontal, .leaf(second), .leaf(third))))
        session.tree.focusedPaneID = third.id
        let captured = SessionProjectCapture.capture(session: session, root: root, homeDirectory: home)
        #expect(captured.layout.panes.map(\.isHidden) == [false, true, false])
        #expect(captured.layout.panes.map(\.activeTab) == [2, nil, nil])
        #expect(captured.layout.focusedSlot == 2)
        #expect(captured.paneIDs == [0: first.id, 1: second.id, 2: third.id])
    }

    @Test func eachPanesKindIsCapturedAndANonTerminalPlaceholderTabIsNot() {
        let tree = split(
            .vertical,
            .leaf(pane(tabs: [tab(root)])),
            split(
                .horizontal,
                .leaf(pane(.gitStatus, tabs: [tab("/elsewhere/placeholder")])),
                split(.horizontal, .leaf(pane(.processStatus)), split(.horizontal, .leaf(pane(.systemMetrics)), .leaf(pane(.lmStudioDashboard))))
            )
        )
        let captured = capture(tree, git: { _ in nil })

        #expect(captured.layout.panes.map(\.kind) == [.terminal, .gitStatus, .processStatus, .systemMetrics, .lmStudioDashboard])
        #expect(captured.layout.panes[1...].allSatisfy { $0.tabs.isEmpty })
        #expect(captured.notes.isEmpty, "a placeholder Tab's folder is never examined")
    }

    @Test func leftOutViewsAreListedInPaneOrder() {
        func serverPane(_ kind: PaneContentKind, _ name: String) -> SplitTreeNode {
            .leaf(PaneRuntime(kind: kind, source: .server(RemoteServerRef(pin: name, name: name)), isSessionSelected: false, contentFactory: noContent))
        }
        let live = session(split(
            .horizontal, serverPane(.systemMetrics, "rimu"),
            split(.vertical, terminals(1)[0], split(.horizontal, serverPane(.gitStatus, "gordon"), serverPane(.processStatus, "bass")))))
        let captured = SessionProjectCapture.capture(
            session: live, root: root, homeDirectory: home,
            remote: ProjectRemote(serverKeyHash: "gordon", serverName: "gordon", rootPath: "/srv"), gitDirectory: { _ in "/srv" })
        #expect(captured.leftOutViews == [
            SessionProjectCapture.LeftOutView(kind: .systemMetrics, serverName: "rimu"),
            SessionProjectCapture.LeftOutView(kind: .processStatus, serverName: "bass"),
        ])
        #expect(captured.layout.panes.map(\.kind) == [.terminal, .gitStatus])
        #expect(captured.newDraft(name: "x", existingNames: []).leftOutViews == captured.leftOutViews)
        #expect(capture(terminals(1)[0]).leftOutViews.isEmpty)
    }
}

@MainActor
struct SessionProjectCaptureTabTests {
    @Test func aTerminalPaneWithThreeTabsKeepsRootSubdirectoryAndOutsideRoot() {
        let node = SplitTreeNode.leaf(pane(tabs: [tab(root), tab(root + "/src/app"), tab("/Users/test/other")]))
        let captured = capture(node)

        #expect(captured.rootPath == root)
        #expect(captured.layout.panes[0].tabs.map(\.workingDirectory) == [".", "src/app", "."])
        #expect(captured.notes.keys.sorted { "\($0)" < "\($1)" } == [.tabDirectory(slot: 0, tab: 2)])
        #expect(captured.layout.panes[0].tabs.allSatisfy { $0.startupCommand == nil })
    }

    @Test func aTrailingSlashAndDotComponentsDoNotMatter() {
        let captured = capture(.leaf(pane(tabs: [tab(root + "/"), tab(root + "/./src/")])))
        #expect(captured.layout.panes[0].tabs.map(\.workingDirectory) == [".", "src"])
    }

    @Test func onlyAUserSetTitleIsCaptured() {
        let node = SplitTreeNode.leaf(pane(tabs: [tab(root, title: "build"), tab(root), tab(root, title: "  "), tab(root, title: " logs ")]))
        let captured = capture(node)
        #expect(captured.layout.panes[0].tabs.map(\.title) == ["build", nil, nil, "logs"])
    }

    @Test func aTabWithNoKnownFolderIsTheRoot() {
        let captured = capture(.leaf(pane(tabs: [tab(root), tab(nil)])))
        #expect(captured.layout.panes[0].tabs.map(\.workingDirectory) == [".", "."])
        #expect(captured.notes.isEmpty)
    }

    @Test func aGitStatusFolderIsStoredRelativeToTheRoot() {
        let git = pane(.gitStatus)
        let captured = capture(split(.horizontal, .leaf(pane(tabs: [tab(root)])), .leaf(git)), git: { _ in root + "/packages/core" })
        #expect(captured.layout.panes[1].repositoryPath == "packages/core")
        #expect(captured.notes.isEmpty)
    }

    @Test func aGitStatusFolderAtTheRootIsTheDefault() {
        let captured = capture(split(.horizontal, .leaf(pane(tabs: [tab(root)])), .leaf(pane(.gitStatus))), git: { _ in root })
        #expect(captured.layout.panes[1].repositoryPath == nil)
    }

    @Test func aGitStatusFolderOutsideTheRootFallsBackAndIsFlagged() {
        let captured = capture(split(.horizontal, .leaf(pane(tabs: [tab(root)])), .leaf(pane(.gitStatus))), git: { _ in "/Users/test/other-repo" })
        #expect(captured.layout.panes[1].repositoryPath == nil)
        #expect(captured.notes[.repository(slot: 1)] != nil)
    }

    @Test func aRequestedRootMakesTabsRelativeToItInsteadOfTheAnchor() {
        let node = SplitTreeNode.leaf(pane(tabs: [tab(root), tab(root + "/src")]))
        let captured = capture(node, root: root + "/src")

        #expect(captured.rootPath == root + "/src")
        #expect(captured.layout.panes[0].tabs.map(\.workingDirectory) == [".", "."])
        #expect(captured.notes.keys.contains(.tabDirectory(slot: 0, tab: 0)), "the first Tab is outside the requested root")
        #expect(!captured.notes.keys.contains(.tabDirectory(slot: 0, tab: 1)))
    }

    @Test func symlinkedSpellingsOfOneFolderCompareEqual() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("batty-capture-\(UUID().uuidString)")
        let real = base.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: real.appendingPathComponent("src"), withIntermediateDirectories: true)
        let link = base.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        defer { try? FileManager.default.removeItem(at: base) }

        #expect(SessionProjectCapture.relativePath(of: real.appendingPathComponent("src").path, in: link.path) == "src")
        #expect(SessionProjectCapture.relativePath(of: link.path, in: real.path) == ".")
        #expect(SessionProjectCapture.relativePath(of: base.path, in: real.path) == nil)
    }
}

@MainActor
struct SessionProjectCaptureRootTests {
    @Test func theRootIsTheAnchorTabsFolder() {
        let captured = capture(split(.horizontal, .leaf(pane(tabs: [tab(root + "/a"), tab("/x/y")])), .leaf(pane(tabs: [tab("/q")]))))
        #expect(captured.rootPath == root + "/a")
        #expect(!captured.rootIsFallback)
    }

    @Test func aNonTerminalAnchorFallsBackToTheFirstTerminalTabWithAFolder() {
        let node = split(.horizontal, .leaf(pane(.systemMetrics, tabs: [tab("/placeholder")])), split(.horizontal, .leaf(pane(tabs: [tab(nil)])), .leaf(pane(tabs: [tab(nil), tab(root)]))))
        let captured = capture(node)

        #expect(captured.rootPath == root)
        #expect(captured.layout.panes.map(\.kind) == [.systemMetrics, .terminal, .terminal])
        #expect(captured.layout.panes[2].tabs.map(\.workingDirectory) == [".", "."])
    }

    @Test func aSessionWithNoKnownFolderUsesHomeAndSaysSo() {
        let captured = capture(.leaf(pane(tabs: [tab(nil)])))
        #expect(captured.rootPath == home)
        #expect(captured.rootIsFallback)

        let draft = captured.newDraft(name: "N", existingNames: [])
        #expect(draft.rootNeedsChoosing)
    }

    @Test func nothingIsMeasuredFromThePlaceholderRoot() {
        let captured = capture(split(.horizontal, .leaf(pane(tabs: [tab(nil)])), .leaf(pane(.gitStatus))), git: { _ in home + "/dev/app" })
        #expect(captured.rootIsFallback)
        #expect(captured.layout.panes[1].repositoryPath == nil)
        #expect(captured.notes[.repository(slot: 1)] == CaptureTextTests.viewHere)
    }

    @Test func aSessionWithOnlyNonTerminalPanesUsesHome() {
        let captured = capture(.leaf(pane(.systemMetrics)))
        #expect(captured.rootIsFallback)
        #expect(captured.layout.panes.map(\.kind) == [.systemMetrics])
    }

    @Test func theColorIsTheSessionsCurrentColor() {
        let s = session(.leaf(pane(tabs: [tab(root)])), colorIndex: SessionColor.violet.rawValue)
        #expect(SessionProjectCapture.capture(session: s, homeDirectory: home).color == .violet)
    }

    @Test func capturingChangesNothingInTheSession() {
        let s = session(split(.horizontal, 0.3, .leaf(pane(tabs: [tab(root, title: "t")])), .leaf(pane(tabs: [tab(root + "/src")]))), title: "Keep", colorIndex: 4)
        let before = s.tree.allPanes.map(\.id)
        let first = SessionProjectCapture.capture(session: s, homeDirectory: home)
        let second = SessionProjectCapture.capture(session: s, homeDirectory: home)

        #expect(first == second)
        #expect(s.title == "Keep")
        #expect(s.colorIndex == 4)
        #expect(!s.colorOverride && !s.titleOverride)
        #expect(s.tree.allPanes.map(\.id) == before)
        if case .split(_, _, let ratio, _, _) = s.tree.root { #expect(ratio.value == 0.3) } else { Issue.record("tree changed shape") }
    }
}

@MainActor
struct SessionProjectCaptureNamingTests {
    @Test func aUserSetTitleIsTheName() {
        let s = session(.leaf(pane(tabs: [tab(root)])), title: "Website")
        let captured = SessionProjectCapture.capture(session: s, homeDirectory: home)
        #expect(SessionProjectCapture.suggestedName(session: s, capture: captured, nameForRoot: { _ in "Resolved" }) == "Website")
    }

    @Test func aDefaultTitleYieldsToTheResolvedRootName() {
        let s = session(.leaf(pane(tabs: [tab(root)])), title: "Session 3")
        let captured = SessionProjectCapture.capture(session: s, homeDirectory: home)
        #expect(SessionProjectCapture.suggestedName(session: s, capture: captured, nameForRoot: { $0 == root ? "Resolved" : nil }) == "Resolved")
    }

    @Test func aPlaceholderRootNeverProvidesAName() {
        let s = session(.leaf(pane(tabs: [tab(nil)])), title: "Session 1")
        let captured = SessionProjectCapture.capture(session: s, homeDirectory: home)
        #expect(SessionProjectCapture.suggestedName(session: s, capture: captured, nameForRoot: { _ in "Home" }) == ProjectEditorViewModel.untitledName)
    }

    @Test func aTakenNameGetsANumber() {
        #expect(SessionProjectCapture.uniqueName("Batty", among: ["Other"]) == "Batty")
        #expect(SessionProjectCapture.uniqueName("Batty", among: ["batty"]) == "Batty 2")
        #expect(SessionProjectCapture.uniqueName("Batty", among: ["Batty", " BATTY 2 "]) == "Batty 3")
    }

    @Test func aNewDraftHasTheRunToggleOnAndTheCaptureNotes() {
        let node = SplitTreeNode.leaf(pane(tabs: [tab(root), tab("/Users/test/other")]))
        let draft = capture(node).newDraft(name: "N", existingNames: [])
        #expect(draft.runStartupCommandsOnOpen)
        #expect(draft.captureNotes.keys.contains(.tabDirectory(slot: 0, tab: 1)))
        #expect(!draft.rootNeedsChoosing)
        #expect(draft.makeProject().startupCommands.isEmpty)
    }
}

@MainActor
struct SessionProjectUpdateDraftTests {
    private func stored() -> Project {
        let layout = ProjectLayout(
            root: .split(direction: .horizontal, children: [
                .pane(.terminal(tabs: [ProjectTab(title: "old", workingDirectory: "docs", startupCommand: "make"), ProjectTab(workingDirectory: ".", startupCommand: "tail -f log")])),
                .pane(ProjectPane(kind: .gitStatus)),
            ])
        )
        return Project(name: "Stored", rootPath: root, color: .teal, layout: layout, runStartupCommandsOnOpen: true, approvedCommandsHash: "abc")
    }

    @Test func updateTakesTheLayoutWholeAndKeepsIdentityFields() {
        let project = stored()
        let node = split(.horizontal, .leaf(pane(tabs: [tab(root + "/src"), tab(root), tab(root + "/new")])), .leaf(pane(tabs: [tab(root)])))
        let captured = capture(node, root: root)
        let draft = captured.updateDraft(of: project)
        #expect(draft.layout == captured.layout)
        #expect(draft.makeProject().layout.panes[0].tabs.map(\.startupCommand) == [nil, nil, nil], "commands come from the Tabs, not the old slots")
        #expect(draft.id == project.id)
        #expect(draft.name == "Stored")
        #expect(draft.approvedCommandsHash == "abc")
    }

    @Test func nameRootColorToggleAndApprovalCarryOver() {
        let project = stored()
        let draft = capture(.leaf(pane(tabs: [tab(root)])), root: root).updateDraft(of: project)

        #expect(draft.id == project.id)
        #expect(draft.name == "Stored")
        #expect(draft.rootPath == root)
        #expect(draft.color == .teal)
        #expect(draft.runStartupCommandsOnOpen)
        #expect(draft.approvedCommandsHash == "abc")
        #expect(draft.layout.preset == .singlePane)
    }
}

struct CapturedProjectStartupTests {
    private func draftWith(command: String?) -> ProjectDraft {
        var draft = capture(.leaf(pane(tabs: [tab(root)])), root: root).newDraft(name: "N", existingNames: [])
        draft.layout = ProjectLayout(root: .pane(.terminal(tabs: [ProjectTab(workingDirectory: ".", startupCommand: command)])))
        return draft
    }

    @Test func updateDraftKeepsAStoredToggleThatIsOff() {
        var project = Project(name: "Stored", rootPath: root, color: .teal, runStartupCommandsOnOpen: false)
        project.approvedCommandsHash = "abc"
        let draft = capture(.leaf(pane(tabs: [tab(root)])), root: root).updateDraft(of: project)
        #expect(!draft.runStartupCommandsOnOpen)
    }

    @Test func aCapturedProjectWithACommandPromptsAndWithoutOneSkips() {
        #expect(ProjectStartupTrust.decide(draftWith(command: "claude").makeProject()) == .prompt)
        #expect(ProjectStartupTrust.decide(draftWith(command: nil).makeProject()) == .skip)
    }

    @Test func hintShowsOnlyForACommandWithTheToggleOff() {
        var draft = draftWith(command: "claude")
        #expect(draft.runStartupCommandsOnOpen)
        #expect(!draft.showsCommandsOffHint)

        draft.runStartupCommandsOnOpen = false
        #expect(draft.showsCommandsOffHint)

        draft.layout = draftWith(command: nil).layout
        #expect(!draft.showsCommandsOffHint)

        draft.layout = draftWith(command: "  \n ").layout
        #expect(!draft.showsCommandsOffHint, "a whitespace-only command is not stored")
    }

    @Test func aCommandFollowsItsTabWhenTabsAreReordered() {
        let first = tab(root)
        first.projectStartupCommand = "make"
        let second = tab(root)
        second.projectStartupCommand = "tail -f log"
        let runtime = pane(tabs: [second, first])
        let captured = capture(.leaf(runtime), root: root)
        #expect(captured.layout.panes[0].tabs.map(\.startupCommand) == ["tail -f log", "make"])
    }

    @Test func aNewTabHasNoCommand() {
        let runtime = pane(tabs: [tab(root)])
        let opened = runtime.tabs[0]
        opened.projectStartupCommand = "make"
        _ = runtime.addTab()
        let captured = capture(.leaf(runtime), root: root)
        #expect(captured.layout.panes[0].tabs.map(\.startupCommand) == ["make", nil])
    }
}

@MainActor
struct SessionProjectCaptureUnavailableTests {
    @Test func anUnavailablePaneIsCapturedAsStored() throws {
        let stored = try #require(try UnknownPaneKindFixture.layout().panes.last)
        let unavailable = PaneRuntime(isHidden: true, kind: .unavailable, contentFactory: { _ in UnavailableViewPaneContent(storedPane: stored) })
        let captured = capture(split(.horizontal, .leaf(pane(tabs: [tab(root)])), .leaf(unavailable)))

        let slot = try #require(captured.layout.panes.last)
        #expect(slot.unrecognized == stored.unrecognized)
        #expect(slot.kind == .unavailable)
        #expect(UnknownPaneKindFixture.object(try ProjectsFile.encoder.encode(slot)) == UnknownPaneKindFixture.paneObject)
    }

    @Test func showingAnUnavailablePaneIsCapturedIntoItsStoredObject() throws {
        let stored = try #require(try UnknownPaneKindFixture.layout().panes.last)
        #expect(stored.isHidden)
        let unavailable = PaneRuntime(isHidden: false, kind: .unavailable, contentFactory: { _ in UnavailableViewPaneContent(storedPane: stored) })
        let captured = capture(split(.horizontal, .leaf(pane(tabs: [tab(root)])), .leaf(unavailable)))

        let slot = try #require(captured.layout.panes.last)
        #expect(!slot.isHidden)
        let data = try ProjectsFile.encoder.encode(slot)
        let expected = UnknownPaneKindFixture.paneObject.mutableCopy() as! NSMutableDictionary
        expected.removeObject(forKey: "isHidden")
        #expect(UnknownPaneKindFixture.object(data) == expected)
        #expect(!(try ProjectsFile.decoder.decode(ProjectPane.self, from: data)).isHidden)
    }

    @Test func aContentlessUnavailablePaneCapturesAsUnknownAndStillDecodes() throws {
        let captured = capture(split(.horizontal, .leaf(pane(tabs: [tab(root)])), .leaf(pane(.unavailable, hidden: true))))

        let slot = try #require(captured.layout.panes.last)
        #expect(slot.kind == .unavailable)
        #expect(slot.unrecognized == nil)
        #expect(slot.isHidden)
        let reread = try ProjectsFile.decoder.decode(ProjectPane.self, from: try ProjectsFile.encoder.encode(slot))
        #expect(reread.kind == .unavailable)
        #expect(reread.unrecognized?.kind == "unavailable")
        #expect(reread.isHidden)
    }
}
