// SplitTreeTargetedSplitTests.swift

import Foundation
import Testing
@testable import BattyKit

/// Covers `SplitTree.splitPane(id:direction:ratio:command:)` (#0282) — the
/// targeted split variant `pane split`'s XPC dispatch calls, as distinct
/// from `splitFocusedPane` which always operates on `focusedPaneID`.
@MainActor
struct SplitTreeTargetedSplitTests {

    private func fraction(of paneID: UUID, in node: SplitTreeNode, available: Double = 1.0) -> Double? {
        switch node {
        case .leaf(let pane):
            return pane.id == paneID ? available : nil
        case .split(_, _, let ratio, let left, let right):
            return fraction(of: paneID, in: left, available: available * ratio.value)
                ?? fraction(of: paneID, in: right, available: available * (1.0 - ratio.value))
        }
    }

    private func isApprox(_ a: Double, _ b: Double, tolerance: Double = 1e-9) -> Bool {
        abs(a - b) < tolerance
    }

    // MARK: - Splits the named pane, not the focused one

    @Test func splitsTheNamedPaneEvenWhenAnotherPaneIsFocused() {
        let tree = SplitTree()
        let paneA = tree.focusedPane
        let paneB = tree.splitFocusedPane(direction: .horizontal)
        // paneB is now focused (splitFocusedPane's existing behavior).
        // Target paneA explicitly instead.
        tree.focusedPaneID = paneB.id

        let newPane = tree.splitPane(id: paneA.id, direction: .vertical, isSessionSelected: true)!

        // `newPane != nil` / `allPanes.count == 3` / `root.contains(...)`
        // would all pass identically if the split had wrongly landed on
        // paneB instead — only position distinguishes "split the named
        // pane" from "split whatever's focused": the new pane must land
        // *below* paneA (1/2), pushing paneB to 2/1. A mis-targeted split
        // (landing on paneB) would instead put the new pane at 2/2 with
        // paneB unchanged at 2/1 — same panePositions.count, same
        // fractions, wrong pane split.
        let positions = tree.panePositions
        #expect(positions[paneA.id]?.label == "1/1")
        #expect(positions[newPane.id]?.label == "1/2")
        #expect(positions[paneB.id]?.label == "2/1")
    }

    @Test func focusStaysOnTheAlreadyFocusedPaneWhenTargetingADifferentPane() {
        let tree = SplitTree()
        let paneA = tree.focusedPane
        let paneB = tree.splitFocusedPane(direction: .horizontal)
        tree.focusedPaneID = paneB.id

        let newPane = tree.splitPane(id: paneA.id, direction: .vertical, isSessionSelected: true)

        // paneA was targeted (not focused); the tree's focus must remain on
        // paneB exactly as it was before the split.
        #expect(tree.focusedPaneID == paneB.id)
        #expect(tree.focusedPaneID != newPane?.id)
    }

    @Test func focusMovesToTheNewPaneWhenTargetingTheCurrentlyFocusedPane() {
        let tree = SplitTree()
        let paneA = tree.focusedPane
        #expect(tree.focusedPaneID == paneA.id)

        let newPane = tree.splitPane(id: paneA.id, direction: .horizontal, isSessionSelected: true)

        #expect(newPane != nil)
        #expect(tree.focusedPaneID == newPane!.id)
    }

    // MARK: - Even 1/n rebalance still holds for the targeted variant

    @Test func rebalancesToThirdsWhenSplittingANonFocusedPane() {
        let tree = SplitTree()
        let paneA = tree.focusedPane
        let paneB = tree.splitFocusedPane(direction: .horizontal)
        tree.focusedPaneID = paneB.id // move focus away from paneA

        let paneC = tree.splitPane(id: paneA.id, direction: .horizontal, isSessionSelected: true)!

        // Splitting paneB instead (a mis-target) would rebalance to thirds
        // identically, so the fractions alone can't prove *which* pane was
        // split — position can: paneC lands adjacent to paneA (slot 2/1),
        // pushing paneB out to 3/1. A mis-targeted split would instead
        // leave paneB at 2/1 and put paneC at 3/1.
        let positions = tree.panePositions
        #expect(positions[paneA.id]?.label == "1/1")
        #expect(positions[paneC.id]?.label == "2/1")
        #expect(positions[paneB.id]?.label == "3/1")
        #expect(isApprox(fraction(of: paneA.id, in: tree.root)!, 1.0 / 3.0))
        #expect(isApprox(fraction(of: paneB.id, in: tree.root)!, 1.0 / 3.0))
        #expect(isApprox(fraction(of: paneC.id, in: tree.root)!, 1.0 / 3.0))
    }

    // MARK: - Unknown id fails visibly rather than silently no-oping

    @Test func returnsNilForAnUnknownPaneID() {
        let tree = SplitTree()
        let before = tree.root
        let focusedBefore = tree.focusedPaneID

        let result = tree.splitPane(id: UUID(), direction: .horizontal, isSessionSelected: true)

        #expect(result == nil)
        #expect(tree.allPanes.count == 1, "an unknown target must not insert a pane")
        #expect(tree.focusedPaneID == focusedBefore)
        if case .leaf(let pane) = before, case .leaf(let paneAfter) = tree.root {
            #expect(pane.id == paneAfter.id)
        } else {
            Issue.record("expected a single-leaf tree before and after a failed split")
        }
    }

    // MARK: - `-c` command threading (#0282)

    @Test func commandOverrideReachesTheNewPanesRenderedConfig() {
        let tree = SplitTree()
        let target = tree.focusedPane

        let newPane = tree.splitPane(id: target.id, direction: .horizontal, command: "htop", isSessionSelected: true)!

        #expect(newPane.tabs[0].terminal.renderedConfig.contains("command = \(CommandPaneLaunch.commandLine(for: "htop", shell: SettingsPreference.resolvedShell(), exitReport: newPane.tabs[0].commandExitReport))"))
        #expect(!newPane.tabs[0].terminal.renderedConfig.contains("command = htop"))
    }

    @Test func nilCommandLeavesTheDefaultShellPreferenceInPlace() {
        let tree = SplitTree()
        let target = tree.focusedPane

        let newPane = tree.splitPane(id: target.id, direction: .horizontal, isSessionSelected: true)!

        // Asserting only the *absence* of "command = htop" would pass even
        // if the command line were dropped entirely — assert the shell
        // preference's own line is genuinely present instead.
        #expect(newPane.tabs[0].terminal.renderedConfig.contains("command = \(SettingsPreference.resolvedShell())"))
    }

    // MARK: - `-c` panes survive their command exiting (#0282 round 3)

    /// Verified against the pinned libghostty
    /// (`b146b73a8ba3ed2678a22a9de5feecfcbf298d48`, tag 1.3.2) via a
    /// standalone harness calling
    /// `ghostty_config_new`/`load_file`/`finalize` directly:
    /// `wait-after-command = true` produces zero config diagnostics, and a
    /// deliberately misspelled `wait-after-comand` key produces
    /// `diagnostics=1 "unknown field"` — the control proving the harness
    /// would have caught it if the directive didn't exist. `ghostty
    /// +show-config --default --docs` (Ghostty.app 1.3.1) documents the
    /// semantic directly: "With this true, the terminal window will stay
    /// open until any keypress is received," default `false`. This test
    /// asserts the same acceptance through Batty's own config pipeline —
    /// `renderedConfig` only reflects a config libghostty's diagnostics
    /// accepted (`prepareConfig` fails closed otherwise), so this is proof
    /// of acceptance, not just string formatting: it runs against the real
    /// bundled binary, so a green result here is itself proof
    /// `wait-after-command` round-trips clean under the pinned version.
    @Test func commandOverridePaneWaitsAfterTheCommandExits() {
        let tree = SplitTree()
        let target = tree.focusedPane

        let newPane = tree.splitPane(id: target.id, direction: .horizontal, command: "htop", isSessionSelected: true)!

        #expect(newPane.tabs[0].terminal.renderedConfig.contains("wait-after-command = true"))
    }

    /// The wait directive must be scoped to `-c` panes only — an ordinary
    /// shell tab (no command override) must keep closing when its shell
    /// exits, since Cmd-D and every existing tab rely on that behavior.
    @Test func nilCommandPaneDoesNotWaitAfterItsShellExits() {
        let tree = SplitTree()
        let target = tree.focusedPane

        let newPane = tree.splitPane(id: target.id, direction: .horizontal, isSessionSelected: true)!

        #expect(!newPane.tabs[0].terminal.renderedConfig.contains("wait-after-command"))
    }

    /// A quick successful `-c` command must not trip libghostty's macOS
    /// abnormal-exit banner (#0450); `renderedConfig` only carries lines the
    /// real `ghostty_config_*` diagnostics accepted, so presence also proves
    /// the key is valid in the pinned build.
    @Test func commandOverridePaneDisablesTheAbnormalExitCheck() {
        let tree = SplitTree()
        let target = tree.focusedPane

        let newPane = tree.splitPane(id: target.id, direction: .horizontal, command: "true", isSessionSelected: true)!
        let config = newPane.tabs[0].terminal.renderedConfig

        #expect(config.contains("abnormal-command-exit-runtime = 0"))
        #expect(config.contains("wait-after-command = true"))
    }

    @Test func nilCommandPaneKeepsTheDefaultAbnormalExitCheck() {
        let tree = SplitTree()
        let target = tree.focusedPane

        let newPane = tree.splitPane(id: target.id, direction: .horizontal, isSessionSelected: true)!

        #expect(!newPane.tabs[0].terminal.renderedConfig.contains("abnormal-command-exit-runtime"))
    }

    @Test func newPaneFromTargetedSplitInheritsSourceCWD() {
        let tree = SplitTree()
        let target = tree.focusedPane
        target.activeTab!.terminal.configuration.workingDirectory = "/tmp/example"

        let newPane = tree.splitPane(id: target.id, direction: .horizontal, isSessionSelected: true)!

        #expect(newPane.tabs[0].terminal.configuration.workingDirectory == "/tmp/example")
    }

    // MARK: - Pane kind (#0315)

    @Test func defaultTargetedSplitProducesATerminalKindPane() {
        let tree = SplitTree()
        let target = tree.focusedPane

        let newPane = tree.splitPane(id: target.id, direction: .horizontal, isSessionSelected: true)!

        #expect(newPane.kind == .terminal)
    }

    @Test func explicitKindProducesAPaneOfThatKind() {
        let tree = SplitTree()
        let target = tree.focusedPane

        // `contentFactory: { _ in nil }` (#0313's seam) keeps this
        // split from starting `.gitStatus`'s real conformer (a real
        // `FSEventStream`) as a side effect (review round 3: swapping to
        // a conformer-less kind just moves the hazard onto whichever kind
        // lands next).
        let newPane = tree.splitPane(id: target.id, direction: .horizontal, kind: .gitStatus, contentFactory: { _ in nil }, isSessionSelected: true)!

        #expect(newPane.kind == .gitStatus)
        // Permanent regression check, not just a comment's promise: if a
        // future edit drops the `contentFactory` argument above, this
        // fails loudly instead of silently starting a real FSEventStream
        // (review round 3's own point: "the suite will still pass if you
        // miss one").
        #expect(newPane.content == nil)
    }

    /// A non-terminal kind has no cwd to inherit "in the same sense" a
    /// terminal split does (`docs/pane-kinds.md` §1) — `makePane` skips cwd
    /// inheritance entirely for `kind != .terminal`, unlike the terminal
    /// path `newPaneFromTargetedSplitInheritsSourceCWD` pins above.
    @Test func nonTerminalKindDoesNotInheritSourceCWD() {
        let tree = SplitTree()
        let target = tree.focusedPane
        target.activeTab!.terminal.configuration.workingDirectory = "/tmp/example"

        // contentFactory: { _ in nil } -- this test is about cwd-inheritance
        // being skipped for a non-terminal kind, not .processStatus's own
        // behavior (review round 3, post-#0313-rebase).
        let newPane = tree.splitPane(id: target.id, direction: .horizontal, kind: .processStatus, contentFactory: { _ in nil }, isSessionSelected: true)!
        // Permanent regression check — see CommandPaletteViewActionTests's
        // comment on the same pattern.
        #expect(newPane.content == nil)

        #expect(newPane.tabs[0].terminal.configuration.workingDirectory != "/tmp/example")
    }

    @Test func explicitWorkingDirectoryOverridesTheInheritedCWD() {
        let tree = SplitTree()
        let target = tree.focusedPane
        target.activeTab!.terminal.configuration.workingDirectory = "/tmp/example"

        let newPane = tree.splitPane(id: target.id, direction: .horizontal, workingDirectory: "/tmp/other", isSessionSelected: true)!

        #expect(newPane.tabs[0].terminal.configuration.workingDirectory == "/tmp/other")
    }

    @Test func explicitWorkingDirectoryIsIgnoredForNonTerminalKinds() {
        let tree = SplitTree()
        let target = tree.focusedPane

        let newPane = tree.splitPane(id: target.id, direction: .horizontal, workingDirectory: "/tmp/other", kind: .processStatus, contentFactory: { _ in nil }, isSessionSelected: true)!

        #expect(newPane.content == nil)
        #expect(newPane.tabs[0].terminal.configuration.workingDirectory != "/tmp/other")
    }

    // MARK: - Session attachment carries through the targeted variant too

    @Test func targetedSplitAttachesTheNewPaneToTheOwningSession() {
        let session = SessionRuntime()
        let target = session.tree.root.firstLeafPane

        let newPane = session.tree.splitPane(id: target.id, direction: .vertical, isSessionSelected: true)!

        #expect(newPane.sessionID == session.id)
        #expect(newPane.tabs[0].paneID == newPane.id)
        #expect(newPane.tabs[0].sessionID == session.id)
    }
}
