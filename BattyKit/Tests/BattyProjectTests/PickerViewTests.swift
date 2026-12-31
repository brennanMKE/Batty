// PickerViewTests.swift

import AppKit
import SwiftUI
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

/// The Command Palette and Open Quickly, hosted in a window that is never
/// shown: their rows, their footer, and what typing does to them.
@MainActor
struct PickerViewTests {
    private static let escape = "Esc to dismiss"

    private func show(_ view: some View, size: CGSize, _ read: (HeaderSnapshot) async throws -> Void) async throws {
        let snapshot = HeaderSnapshot(view, size: size)
        defer { snapshot.probe.tearDown() }
        await snapshot.probe.settleConverged()
        try await read(snapshot)
    }

    private func type(_ text: String, in snapshot: HeaderSnapshot) async throws {
        let field = try #require(snapshot.controls.lazy.compactMap { $0.control as? NSTextField }.first { $0.isEditable })
        #expect(snapshot.probe.window.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
        await snapshot.probe.settleConverged()
    }

    /// The trailing text of the footer, below every row.
    private func footer(_ snapshot: HeaderSnapshot) -> HeaderSnapshot.TextItem? {
        snapshot.texts.max { $0.frame.maxY < $1.frame.maxY }
    }

    @Test func thePaletteShowsWhatTheSearchFindsAndTheEscapeHint() async throws {
        let store = AppStateStore(), size = CGSize(width: 580, height: 420)
        try await show(CommandPaletteView(isPresented: .constant(true), store: store), size: size) { snapshot in
            let hint = try #require(footer(snapshot))
            #expect(hint.characters == Self.escape.count && hint.frame.minX > size.width / 2, "\(hint)")
            let first = ShortcutAction.newSession.displayName
            #expect(snapshot.text(first) != nil, "\(snapshot.texts)")

            try await type("about batty", in: snapshot)
            await snapshot.wait { snapshot.texts.count == 2 }
            #expect(snapshot.texts.map(\.characters).sorted() == ["About Batty".count, Self.escape.count], "\(snapshot.texts)")
            try await type("", in: snapshot)
            await snapshot.wait { snapshot.texts.count > 2 }
        }
    }

    @Test func openQuicklyListsEachTabOfEachSessionWithOnlyTheEscapeHint() async throws {
        let store = AppStateStore(), size = CGSize(width: 540, height: 380)
        let first = store.sessions[0]
        store.renameSession(id: first.id, to: "Twelve chars")
        let second = try #require(store.addSession(title: "Fifteen letters"))
        first.tree.allPanes[0].tabs[0].commitRename("Sixsix")
        second.tree.allPanes[0].tabs[0].commitRename("Seven77")
        second.tree.allPanes[0].addTab().commitRename("Eight888")
        let view = OpenQuicklyView(isPresented: .constant(true), windowRuntime: store.windows[0], projectRows: { [] }, onAction: { _ in })
        try await show(view, size: size) { snapshot in
            await snapshot.wait { snapshot.texts.count == 7 }
            let hint = try #require(footer(snapshot))
            #expect(hint.characters == Self.escape.count && hint.frame.minX > size.width / 2, "\(hint)")
            let rows = snapshot.texts.filter { $0.frame != hint.frame }.sorted { ($0.frame.minY, $0.frame.minX) < ($1.frame.minY, $1.frame.minX) }
            #expect(rows.map(\.characters) == [12, 6, 15, 7, 15, 8], "\(rows)")
        }
    }
}
