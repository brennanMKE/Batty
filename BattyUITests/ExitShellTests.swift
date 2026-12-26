// ExitShellTests.swift

import XCTest

/// Exit Shell, by its shortcut and from the Tab menu, must end zsh with bracketed paste left
/// at its default, proven by the Tab leaving the CLI topology (#0644). The launch pins `/bin/zsh` and checks the Tab's shell
/// really is zsh with `zle_bracketed_paste` set before exiting, so a failure cannot come
/// from the VM user's login shell. Waits are bounded failure guards, not sleeps. Runs only
/// through `tools/run-ui-tests-vm.sh`.
nonisolated final class ExitShellTests: ProjectsUITestCase {
    private struct Fixture {
        let app: XCUIApplication
        let session: UUID
        let pane: UUID
        let exiting: UUID
    }

    /// Launches under zsh and opens a second Tab in the focused Pane, so closing one leaves
    /// the Pane standing.
    @MainActor
    private func launchZshWithTwoTabs() throws -> Fixture {
        let (app, launched) = try launchApp(extraArguments: ["-co.sstools.Batty.defaultShell", "/bin/zsh"])
        let initial = try XCTUnwrap(launched?.selectedSession ?? launched?.sessions.first, "no Session after launch")
        let pane = initial.focusedPaneID
        return try openZshTab(in: app, session: initial.id, pane: pane)
    }

    /// Opens a second Tab in the Pane and proves its shell is zsh with bracketed paste on.
    @MainActor
    private func openZshTab(in app: XCUIApplication, session: UUID, pane: UUID) throws -> Fixture {
        let initialTabIDs = try XCTUnwrap(BattyCLI.topology()?.session(session)?.pane(pane)?.tabIDs, "the Pane is not in the topology")
        XCTAssertEqual(initialTabIDs.count, 1, "the Pane does not have one Tab")

        app.typeKey("t", modifierFlags: [.command])
        let settled = try XCTUnwrap(
            BattyCLI.waitForTopology { $0.session(session)?.pane(pane)?.tabIDs.count == 2 },
            "Cmd-T did not open a second Tab in the focused Pane"
        )
        let exiting = try XCTUnwrap(settled.session(session)?.pane(pane)?.activeTabID)
        XCTAssertFalse(initialTabIDs.contains(exiting), "the new Tab did not become the active Tab")

        let marker = scratch.appending(path: "zsh-bracketed-paste-\(exiting.uuidString)")
        runInTerminal(
            "[ -n \"$ZSH_VERSION\" ] && (( ${+zle_bracketed_paste} )) && touch \(BattyCLI.shellQuoted(marker.path))",
            pane: pane,
            app: app
        )
        XCTAssertTrue(
            BattyUITestHarness.waitForFile(at: marker.path, timeout: 30),
            "the Tab's shell is not zsh with bracketed paste on (or it did not run a typed command)"
        )
        return Fixture(app: app, session: session, pane: pane, exiting: exiting)
    }

    /// Waits for the exited Tab to leave the Pane. If it does not, presses one extra Return
    /// in the terminal to tell "exit sat in zsh's line editor" apart from any other failure.
    @MainActor
    private func assertExitShellClosed(_ fixture: Fixture, via: String, file: StaticString = #filePath, line: UInt = #line) {
        let session = fixture.session, pane = fixture.pane, exiting = fixture.exiting
        let predicate: (CLITopology) -> Bool = { topology in
            guard let p = topology.session(session)?.pane(pane) else { return false }
            return p.tabIDs.count == 1 && !p.tabIDs.contains(exiting)
        }
        if BattyCLI.waitForTopology(timeout: 15, predicate) != nil { return }

        let terminal = BattyScreen.terminalPane(pane, in: fixture.app)
        if terminal.exists { terminal.click() }
        pressReturn(in: fixture.app)
        if BattyCLI.waitForTopology(timeout: 15, predicate) != nil {
            XCTFail(
                "\(via) did not run exit: the Tab closed only after an extra Return, so exit sat in zsh's line editor (bracketed paste)",
                file: file,
                line: line
            )
        } else {
            let tabs = BattyCLI.topology()?.session(session)?.pane(pane)?.tabIDs ?? []
            XCTFail("\(via) did not end the shell, even after an extra Return; Pane tabs: \(tabs)", file: file, line: line)
        }
    }

    @MainActor
    func testExitShellShortcutEndsZshAndClosesTheTab() throws {
        let fixture = try launchZshWithTwoTabs()
        defer { fixture.app.terminate() }

        fixture.app.typeKey("x", modifierFlags: [.command, .shift])
        assertExitShellClosed(fixture, via: "Shift-Cmd-X")

        let again = try openZshTab(in: fixture.app, session: fixture.session, pane: fixture.pane)
        let menu = openMenu("Tab", in: fixture.app)
        let item = menuItem("Exit Shell", in: menu)
        XCTAssertTrue(item.waitForExistence(timeout: 5), "no Exit Shell item in the Tab menu: \(menuTitles(menu))")
        item.click()
        assertExitShellClosed(again, via: "Tab > Exit Shell")
    }
}
