// CloseRefusalTests.swift

import Foundation
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

struct CloseRefusalTests {

    @Test func namesTheOneRunningCommand() {
        #expect(CloseRefusal.message(scope: "tab", commands: ["make watch"]) == "tab is running make watch; pass --force (MCP force: true) to end it and close")
    }

    @Test func fallsBackToACommandWhenNoneIsKnown() {
        #expect(CloseRefusal.message(scope: "pane", commands: []) == "pane is running a command; pass --force (MCP force: true) to end it and close")
    }

    @Test func countsTheOtherCommands() {
        #expect(CloseRefusal.message(scope: "session", commands: ["make watch", "npm test"]) == "session is running make watch and 1 more command; pass --force (MCP force: true) to end them and close")
        #expect(CloseRefusal.message(scope: "session", commands: ["make watch", "a", "b"]) == "session is running make watch and 2 more commands; pass --force (MCP force: true) to end them and close")
    }

    @Test func showsALongOrMultilineCommandAsItsCutFirstLine() {
        let long = String(repeating: "x", count: 70)
        #expect(CloseRefusal.display(long) == String(repeating: "x", count: 60) + "…")
        #expect(CloseRefusal.display(String(repeating: "y", count: 60)) == String(repeating: "y", count: 60))
        #expect(CloseRefusal.display("echo one\necho two") == "echo one")
    }

    /// Only the closes in the app ask about it (#1331).
    @MainActor
    @Test func aTypedProgramDoesNotChangeTheRefusals() {
        let defaults = TestDefaults()
        func session() -> SessionRuntime {
            SessionRuntime(tree: SplitTree(root: .leaf(PaneRuntime(tabs: [TypedProgram.tab(program: "vim"), TypedProgram.tab(program: "vim")]))))
        }
        let store = AppStateStore(sessions: [session(), session(), session()], preferences: defaults.defaults)
        store.isBattyActiveProvider = { false }
        let window = store.windows[0]
        #expect(window.sessions.flatMap(\.tree.allPanes).flatMap(\.tabs).allSatisfy { $0.localActivity == .running(program: "vim") })
        #expect(WindowDelegate.busyTabCount(in: window) == 0)
        #expect(!QuitConfirmation.windowNeedsConfirmClose(window: window, defaults: defaults.defaults))

        let tab = window.sessions[0].tree.allPanes[0].tabs[0].id
        #expect(store.closeTabForXPC(id: tab) == .closed(paneClosed: false, sessionClosed: false))
        #expect(store.closePane(id: window.sessions[1].tree.allPanes[0].id) == .closed)
        #expect(store.closeSessionForXPC(id: window.sessions[1].id) == .closed)
        #expect(window.sessions.count == 1 && window.pendingCloseRequest == nil)
    }
}
