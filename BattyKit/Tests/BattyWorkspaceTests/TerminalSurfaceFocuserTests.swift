// TerminalSurfaceFocuserTests.swift

import AppKit
import Foundation
import GhosttyTerminal
import Testing
@testable import BattyKit

/// Smoke tests for ``TerminalSurfaceFocuser/focus(tab:)``. The real focus
/// path requires an attached NSWindow and a working layout pass — neither
/// is available in the test runner — so these tests cover only the early-
/// return predicates: no NSView, no window, hidden view. They guard
/// against regressing the lookup back to a `delegate === terminal`
/// comparison (which broke once `TerminalDelegateProxy` was introduced
/// in `#0125` and silently caused every focus call to no-op until
/// `#0132` re-resolution swapped to a tab-keyed lookup).
@MainActor
struct TerminalSurfaceFocuserTests {

    @Test func focusReturnsFalseWhenTabHasNoTerminalNSView() {
        let tab = TabRuntime()
        #expect(tab.terminalNSView == nil)
        #expect(TerminalSurfaceFocuser.focus(tab: tab) == false)
    }

    @Test func focusReturnsFalseWhenTerminalNSViewHasNoWindow() {
        let tab = TabRuntime()
        let view = AppTerminalView(frame: .zero)
        tab.terminalNSView = view
        #expect(view.window == nil)
        #expect(TerminalSurfaceFocuser.focus(tab: tab) == false)
    }

    @Test func focusReturnsFalseWhenViewIsHidden() {
        let tab = TabRuntime()
        let view = AppTerminalView(frame: .zero)
        view.isHidden = true
        tab.terminalNSView = view
        #expect(TerminalSurfaceFocuser.focus(tab: tab) == false)
    }

    // MARK: - Per-window generation

    @Test func aRequestInAnotherWindowDoesNotAdvanceThisWindowsGeneration() {
        let a = WindowID()
        let b = WindowID()
        defer {
            TerminalSurfaceFocuser.forgetWindow(a)
            TerminalSurfaceFocuser.forgetWindow(b)
        }
        TerminalSurfaceFocuser.focusWhenReady(tab: TabRuntime(), in: a)
        let before = TerminalSurfaceFocuser.generation(for: a)

        TerminalSurfaceFocuser.focusWhenReady(tab: TabRuntime(), in: b)

        #expect(before == 1)
        #expect(TerminalSurfaceFocuser.generation(for: a) == before)
        #expect(TerminalSurfaceFocuser.generation(for: b) == 1)
    }

    @Test func aNewerRequestInTheSameWindowAdvancesItsGeneration() {
        let a = WindowID()
        defer { TerminalSurfaceFocuser.forgetWindow(a) }
        TerminalSurfaceFocuser.focusWhenReady(tab: TabRuntime(), in: a)
        let before = TerminalSurfaceFocuser.generation(for: a)

        TerminalSurfaceFocuser.focusWhenReady(tab: TabRuntime(), in: a)

        #expect(TerminalSurfaceFocuser.generation(for: a) == before + 1)
    }

    @Test func forgettingAWindowDropsItsGeneration() {
        let a = WindowID()
        TerminalSurfaceFocuser.focusWhenReady(tab: TabRuntime(), in: a)
        #expect(TerminalSurfaceFocuser.generation(for: a) == 1)

        TerminalSurfaceFocuser.forgetWindow(a)

        #expect(TerminalSurfaceFocuser.generation(for: a) == 0)
    }

    // MARK: - Giving the keyboard up

    /// A Window with a visible terminal that has the keyboard, and a text
    /// view outside the terminal host.
    @MainActor
    private final class Keyboard {
        let hosts = TerminalHostStore()
        let id = WindowID()
        let tab = TabRuntime()
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: true)
        let terminal: AppTerminalView
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 20))

        init() {
            window.isReleasedWhenClosed = false
            let host = hosts.hostView(forWindowID: id)
            host.frame = NSRect(x: 0, y: 40, width: 200, height: 100)
            window.contentView!.addSubview(host)
            window.contentView!.addSubview(text)
            // Without a controller it has a size but starts no shell.
            terminal = HostedTerminalView(frame: host.bounds)
            host.addSubview(terminal)
            tab.terminalNSView = terminal
            #expect(TerminalSurfaceFocuser.focus(tab: tab))
            #expect(window.firstResponder === terminal)
        }

        func done() {
            TerminalSurfaceFocuser.forgetWindow(id)
            terminal.removeFromSuperview()
            hosts.releaseHost(forWindowID: id)
            window.close()
        }
    }

    @Test func releasingTakesTheKeyboardFromTheTerminal() async throws {
        let f = Keyboard()
        defer { f.done() }
        await TerminalSurfaceFocuser.releaseKeyboard(in: f.id, hosts: f.hosts).value
        #expect(f.window.firstResponder === f.window)
    }

    @Test func releasingChangesNothingBeforeTheNextTurn() async throws {
        let f = Keyboard()
        defer { f.done() }
        let release = TerminalSurfaceFocuser.releaseKeyboard(in: f.id, hosts: f.hosts)
        #expect(f.window.firstResponder === f.terminal)
        await release.value
        #expect(f.window.firstResponder === f.window)
    }

    @Test func releasingLeavesATextViewAlone() async throws {
        let f = Keyboard()
        defer { f.done() }
        let release = TerminalSurfaceFocuser.releaseKeyboard(in: f.id, hosts: f.hosts)
        f.window.makeFirstResponder(f.text)
        await release.value
        #expect(f.window.firstResponder === f.text)
    }

    @Test func aNewerFocusRequestCancelsARelease() async throws {
        let f = Keyboard()
        defer { f.done() }
        let release = TerminalSurfaceFocuser.releaseKeyboard(in: f.id, hosts: f.hosts)
        TerminalSurfaceFocuser.focusWhenReady(tab: f.tab, in: f.id)
        await release.value
        #expect(f.window.firstResponder === f.terminal)
    }

    @Test func aReleaseCancelsAnOlderFocusRequest() async throws {
        let f = Keyboard()
        defer { f.done() }
        f.window.makeFirstResponder(nil)
        let focus = TerminalSurfaceFocuser.focusWhenReady(tab: f.tab, in: f.id)
        let release = TerminalSurfaceFocuser.releaseKeyboard(in: f.id, hosts: f.hosts)
        await focus.value
        await release.value
        #expect(f.window.firstResponder === f.window)
    }

    /// The Tab key goes along the key view loop.
    @Test func theKeyViewLoopSkipsTheTerminal() throws {
        let f = Keyboard()
        defer { f.done() }
        let second = NSTextView(frame: NSRect(x: 100, y: 0, width: 100, height: 20))
        f.window.contentView!.addSubview(second)
        f.window.autorecalculatesKeyViewLoop = false
        f.text.nextKeyView = f.terminal
        f.terminal.nextKeyView = second
        #expect(f.text.nextValidKeyView === second)
        #expect(second.previousValidKeyView === f.text)

        // Asking for the terminal itself still works.
        f.window.makeFirstResponder(f.text)
        #expect(f.window.makeFirstResponder(f.terminal))
        #expect(f.window.firstResponder === f.terminal)
    }

    /// As VoiceOver and Full Keyboard Access do.
    @Test func accessibilityCanFocusTheTerminal() throws {
        let f = Keyboard()
        defer { f.done() }
        f.window.makeFirstResponder(nil)
        f.terminal.setAccessibilityFocused(true)
        #expect(f.window.firstResponder === f.terminal)
    }
}
