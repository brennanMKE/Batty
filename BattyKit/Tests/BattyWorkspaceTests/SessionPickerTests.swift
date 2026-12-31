// SessionPickerTests.swift

import Foundation
import Testing
@testable import BattyKit

@MainActor
struct SessionRecencyTests {
    @Test func theLastNotedIsFirstAndIsListedOnce() {
        let (a, b, c) = (UUID(), UUID(), UUID())
        var recency = SessionRecency()
        for id in [a, b, c, a] { recency.note(id) }
        #expect(recency.ids == [a, c, b])
        recency.note(a)
        #expect(recency.ids == [a, c, b])
        recency.remove(c)
        #expect(recency.ids == [a, b])
    }
}

/// The order and the search of the Session picker, without a store.
@MainActor
struct SessionPickerTests {
    private func row(_ title: String, server: String? = nil, folder: String? = nil, tabs: [String] = []) -> SessionPickerRow {
        SessionPickerRow(id: UUID(), title: title, systemName: "circle.fill", color: .blue, server: server, folder: folder, tabTitles: tabs)
    }

    // MARK: - Order

    @Test func lastUsedComesFirstAndTheCurrentOneLast() {
        let ids = (0..<5).map { _ in UUID() }
        let gone = UUID()
        let ordered = SessionPicker.ordered(ids, recency: [ids[3], gone, ids[1]], current: ids[3])
        #expect(ordered == [ids[1], ids[0], ids[2], ids[4], ids[3]])
    }

    @Test func aSingleSessionIsStillListed() {
        let id = UUID()
        #expect(SessionPicker.ordered([id], recency: [id], current: id) == [id])
    }

    // MARK: - Search

    @Test func anEmptyOrBlankQueryKeepsEveryRow() {
        let rows = [row("One"), row("Two")]
        #expect(SessionPicker.filter(rows, query: "") == rows)
        #expect(SessionPicker.filter(rows, query: "  ") == rows)
    }

    @Test func aTitleBeatsServerAndFolderWhichBeatATab() {
        let scattered = row("a-p-i")
        let tab = row("Notes", tabs: ["zsh", "api tests"])
        let parent = row("Docs", folder: "~/api/docs")
        let folder = row("Backend", folder: "~/src/api")
        let server = row("Build", server: "api-host")
        let interior = row("My API")
        let prefix = row("API")
        let found = SessionPicker.filter([scattered, tab, parent, folder, server, interior, prefix, row("Other", folder: "~/other")], query: "api")
        #expect(found.map(\.id) == [prefix, interior, folder, server, parent, tab, scattered].map(\.id))
    }

    @Test func equalMatchesKeepTheOrderOfUse() {
        let rows = [row("Web two"), row("Web one"), row("Web three")]
        #expect(SessionPicker.filter(rows, query: "web") == rows)
    }

    @Test func onlyATabMatchNamesTheTab() {
        let byTab = row("Notes", folder: "~/notes", tabs: ["zsh", "npm run dev"])
        let byTitle = row("npm", folder: "~/npm", tabs: ["npm run dev"])
        let found = SessionPicker.filter([byTab, byTitle], query: "npm")
        #expect(found.map(\.detail) == ["~/npm", "Tab: npm run dev"])
    }

    @Test func lettersScatteredInAPathOrATabAreNoMatch() {
        #expect(SessionPicker.filter([row("Notes", folder: "~/Developer/batty", tabs: ["claude code"])], query: "drby").isEmpty)
        #expect(SessionPicker.filter([row("Notes", tabs: ["claude code"])], query: "clcd").isEmpty)
    }

    // MARK: - Selection

    @Test func returnChoosesTheMovedToRowOrTheFirst() {
        let rows = [row("One"), row("Two"), row("Three")]
        #expect(SessionPicker.selected(nil, in: rows) == rows[0])
        #expect(SessionPicker.selected(rows[2].id, in: rows) == rows[2])
        #expect(SessionPicker.selected(rows[2].id, in: Array(rows.dropLast())) == rows[0], "its Session closed")
        #expect(SessionPicker.selected(rows[0].id, in: []) == nil)
    }

    @Test func movingGoesAroundTheEnds() {
        let rows = [row("One"), row("Two"), row("Three")]
        #expect(SessionPicker.moved(1, from: nil, in: rows) == rows[1])
        #expect(SessionPicker.moved(-1, from: rows[0].id, in: rows) == rows[2])
        #expect(SessionPicker.moved(1, from: rows[2].id, in: rows) == rows[0])
        #expect(SessionPicker.moved(1, from: nil, in: []) == nil)
    }

    // MARK: - Row texts

    @Test func detailNamesTheServerAndTheFolder() {
        #expect(row("A", server: "gordon", folder: "~/src").detail == "gordon \u{00B7} ~/src")
        #expect(row("A", folder: "~/src").detail == "~/src")
        #expect(row("A").detail == nil)
    }

    @Test func voiceOverHearsAllThatTheRowShows() {
        var full = row("A", folder: "~/src")
        full.isCurrent = true
        full.unseenBellCount = 3
        full.windowTitle = "Web"
        #expect(full.accessibilityValue == "Current, ~/src, 3 unread, Window \u{201C}Web\u{201D}")
        #expect(row("A").accessibilityValue.isEmpty)
    }

    @Test func aSelectionCountsOnlyInTheSearchItWasMadeIn() {
        let id = UUID()
        let selection = SessionPicker.Selection(query: "be", id: id)
        #expect(selection.id(for: "be") == id)
        #expect(selection.id(for: "bet") == nil)
    }

    @Test func theMenuShowsTheShortcutOnlyWhileItIsTheItems() {
        let commandK = ShortcutAction.switchSession.defaultBinding
        var snapshot = MenuBarSnapshot()
        #expect(snapshot.uncontestedShortcut(for: .switchSession) == commandK.keyboardShortcut)
        snapshot.bindings = [.newRemoteTerminal: commandK]
        #expect(snapshot.uncontestedShortcut(for: .switchSession) == commandK.keyboardShortcut, "a closed gate runs nothing")
        snapshot.bindings = [.splitVertical: commandK]
        #expect(snapshot.uncontestedShortcut(for: .switchSession) == nil)
        snapshot.bindings = [.switchSession: .unbound]
        #expect(snapshot.uncontestedShortcut(for: .switchSession) == nil)
    }
}
