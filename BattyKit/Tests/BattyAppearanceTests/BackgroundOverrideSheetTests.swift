// BackgroundOverrideSheetTests.swift

import AppKit
import SwiftUI
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

/// The Pane's background sheet over a Tab that has a background of its own.
@MainActor
struct BackgroundOverrideSheetTests {
    private static let own = TerminalBackgroundSettings(
        imagePath: "/tmp/batty-background-sheet-tests/tab.png", fit: .contain, position: .topLeft, imageOpacity: 0.35, terminalOpacity: 0.8)

    private func show(_ pane: PaneRuntime, _ f: ProjectBackgroundFixture, _ read: (HeaderSnapshot) async throws -> Void) async throws {
        let store = f.appStore()
        let snapshot = HeaderSnapshot(
            BackgroundOverrideSettingsView(
                isPresented: .constant(true), target: pane, scope: .pane(pane), appWide: .off,
                importer: store.backgroundImageImporter, images: store.backgroundImages),
            size: CGSize(width: 380, height: 520))
        defer { snapshot.probe.tearDown() }
        await snapshot.probe.settleConverged()
        try await read(snapshot)
    }

    /// The percent beside a slider. SwiftUI's slider is no control here; both
    /// write through the same closure.
    private func field(beside title: String, in snapshot: HeaderSnapshot) throws -> NSTextField {
        let labels = snapshot.frames(of: title)
        let control = snapshot.controls.first { control in
            labels.contains { control.frame.minX > $0.maxX && abs(control.frame.midY - $0.midY) < 6 }
        }
        return try #require(control?.control as? NSTextField, "no field beside \(title): \(snapshot.texts) \(snapshot.controls)")
    }

    @Test func thePanesSheetSaysThatTheTabHasItsOwn() async throws {
        let f = try ProjectBackgroundFixture()
        let pane = f.session().tree.allPanes[0]
        try await show(pane, f) { snapshot in
            #expect(snapshot.frames(of: BackgroundSource.settings.caption).count == 1, "\(snapshot.texts)")
            #expect(try !field(beside: "Terminal Opacity", in: snapshot).isEnabled)
            pane.tabs[0].setBackgroundOverride(Self.own)
            await snapshot.wait { snapshot.frames(of: BackgroundSource.tab.caption).count == 1 }
            #expect(snapshot.frames(of: BackgroundSource.settings.caption).isEmpty, "\(snapshot.texts)")
            for (title, value) in [("Terminal Opacity", "80"), ("Image Opacity", "35")] {
                let field = try field(beside: title, in: snapshot)
                await snapshot.wait { field.isEnabled && field.stringValue == value }
            }
        }
    }

    /// Typed into the sheet, not written to the editor behind it.
    @Test func aChangeInThePanesSheetReplacesTheTabsOwn() async throws {
        let f = try ProjectBackgroundFixture()
        let pane = f.session().tree.allPanes[0]
        pane.addTab()
        for tab in pane.tabs { tab.setBackgroundOverride(Self.own) }
        try await show(pane, f) { snapshot in
            let field = try field(beside: "Terminal Opacity", in: snapshot)
            #expect(field.isEnabled && field.stringValue == "80")
            #expect(snapshot.probe.window.makeFirstResponder(field))
            let editor = try #require(field.currentEditor() as? NSTextView)
            editor.selectAll(nil)
            editor.insertText("50", replacementRange: editor.selectedRange())
            #expect(snapshot.probe.window.makeFirstResponder(nil))
            #expect(pane.backgroundOverride == Self.own.withTerminalOpacity(0.5))
            #expect(pane.tabs.allSatisfy { $0.backgroundOverride == nil })
            await snapshot.wait { snapshot.frames(of: BackgroundSource.pane.caption).count == 1 }
        }
    }
}
