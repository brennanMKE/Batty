// ProjectPickerShownStateTests.swift

import AppKit
import SwiftUI
import Testing
@testable import BattyKit

/// What the Open Project sheet draws. Texts are told apart by their number of
/// characters, so every name here has a length that no other text has.
@MainActor
struct ProjectPickerShownStateTests {
    private static let size = CGSize(width: 860, height: 600)

    /// `length` narrow characters, so that no name is cut.
    private func project(_ length: Int, opened: TimeInterval, root: String = "/Users/test/Developer/work", shared: Bool = false) -> Project {
        Project(name: String(repeating: "i", count: length), rootPath: root, lastOpenedAt: Date(timeIntervalSince1970: opened), isShared: shared)
    }

    private func show(
        _ projects: [Project], open: Set<UUID> = [], folders: LocalFolders = .allPresent(), syncError: String? = nil,
        _ read: (HeaderSnapshot) async throws -> Void
    ) async rethrows {
        let snapshot = HeaderSnapshot(ProjectPickerView(
            projects: { projects }, openProjectIDs: { open }, homeDirectory: "/Users/test", flags: FeatureFlags(sharedProjectImages: false),
            folders: folders, onAction: { _ in }, onSetShared: { _, _ in }, syncError: { syncError }, onCancel: {}), size: Self.size)
        defer { snapshot.probe.tearDown() }
        await snapshot.probe.settleConverged()
        try await read(snapshot)
    }

    private func texts(_ string: String, in snapshot: HeaderSnapshot) -> [CGRect] { texts(string.count, in: snapshot) }

    /// The buttons that only hold the sheet's shortcuts have no width.
    private func texts(_ length: Int, in snapshot: HeaderSnapshot) -> [CGRect] {
        snapshot.texts.filter { $0.characters == length && $0.frame.width > 1 }.map(\.frame)
    }

    /// The headings are the only texts at the sheet's left margin.
    private func headings(_ string: String, in snapshot: HeaderSnapshot) -> [CGRect] { texts(string, in: snapshot).filter { $0.minX < 20 } }

    @Test func theTiersAndTheStripShowTheRankedProjects() async throws {
        // Two rows of cards and one open Project, given in no order.
        let open = project(25, opened: 900)
        let projects = [project(30, opened: 100), project(27, opened: 600), open, project(28, opened: 500), project(26, opened: 700), project(29, opened: 200)]
        try await show(projects, open: [open.id]) { snapshot in
            let names = try (25...30).map { try #require(texts($0, in: snapshot).first, "\($0): \(snapshot.texts)") }
            let all = try #require(headings("All Projects", in: snapshot).first)
            let now = try #require(headings("Open now", in: snapshot).first)
            #expect(headings("Recent", in: snapshot).count == 1)
            let featured = names[1...3], rest = names[4...5]
            #expect(featured.map(\.minX) == featured.map(\.minX).sorted() && Set(featured.map(\.minY)).count == 1, "\(featured)")
            #expect(featured.allSatisfy { $0.maxY < all.minY } && rest.allSatisfy { $0.minY > all.maxY && $0.maxY < now.minY }, "\(names) \(all) \(now)")
            #expect(rest.first!.minX < rest.last!.minX)
            #expect(names[0].minY > now.maxY, "the open Project isn't in the strip")
            for length in 25...30 { #expect(texts(length, in: snapshot).count == 1, "\(length)") }
            #expect(texts("\u{2318}N New Project\u{2026}", in: snapshot).count == 1)
        }
    }

    @Test func fewProjectsHaveTheNewProjectCardBesideThem() async throws {
        let card = "New Project\u{2026}"
        let few = [project(26, opened: 200), project(27, opened: 100)]
        try await show(few) { snapshot in
            let new = try #require(texts(card, in: snapshot).first, "\(snapshot.texts)")
            let second = try #require(texts(27, in: snapshot).first)
            #expect(new.minX > second.maxX && new.minY < second.maxY, "\(new) \(second)")
            #expect(headings("All Projects", in: snapshot).isEmpty && headings("Recent", in: snapshot).isEmpty && headings("Open now", in: snapshot).isEmpty)
        }
        await show(few + [project(28, opened: 50)]) { snapshot in
            #expect(texts(card, in: snapshot).isEmpty, "\(snapshot.texts)")
        }
    }

    /// Typed into the sheet's own field.
    @Test func aFilterShowsOneGridWithTheOpenProjectMarked() async throws {
        let open = project(25, opened: 900)
        let projects = [open, project(26, opened: 700), project(27, opened: 600), project(28, opened: 500), project(29, opened: 200)]
        try await show(projects, open: [open.id]) { snapshot in
            #expect(headings("Open now", in: snapshot).count == 1 && texts("OPEN", in: snapshot).isEmpty)
            let field = try #require(snapshot.controls.lazy.compactMap { $0.control as? NSTextField }.first { $0.isEditable })
            @MainActor func type(_ text: String) async throws {
                #expect(snapshot.probe.window.makeFirstResponder(field))
                let editor = try #require(field.currentEditor() as? NSTextView)
                editor.selectAll(nil)
                editor.insertText(text, replacementRange: editor.selectedRange())
                await snapshot.probe.settleConverged()
            }
            try await type(String(repeating: "i", count: 6))
            #expect(headings("Open now", in: snapshot).isEmpty && headings("All Projects", in: snapshot).isEmpty, "\(snapshot.texts)")
            let name = try #require(texts(25, in: snapshot).first), badge = texts("OPEN", in: snapshot)
            #expect(badge.count == 1 && badge.allSatisfy { abs($0.midY - name.midY) < 4 }, "\(name) \(badge)")
            try await type("")
            #expect(headings("Open now", in: snapshot).count == 1 && texts("OPEN", in: snapshot).isEmpty)
        }
    }

    @Test func everyCardHasTheSharedCheckboxAndOnlyAMissingFolderIsNamed() async throws {
        let held = HeldFolders()
        held.disk.addFolder("/here")
        let projects = [
            project(26, opened: 400, root: "/here"), project(27, opened: 300, root: "/here", shared: true),
            project(28, opened: 200, root: "/gone"), project(29, opened: 100, root: "/here"),
        ]
        try await show(projects, folders: held.folders) { snapshot in
            let missing = "Folder not found"
            await snapshot.probe.pump { !texts(missing, in: snapshot).isEmpty }
            let caption = try #require(texts(missing, in: snapshot).first), name = try #require(texts(28, in: snapshot).first)
            #expect(texts(missing, in: snapshot).count == 1 && abs(caption.midX - name.midX) < 100 && caption.minY > name.minY, "\(caption) \(name)")
            // Each checkbox lies over the hidden one that keeps its place.
            let boxes = Dictionary(grouping: texts("Shared", in: snapshot).filter { $0.minX > 20 }, by: { [$0.minX, $0.minY] })
            #expect(boxes.count == 4 && boxes.values.allSatisfy { $0.count == 2 }, "\(boxes)")
        }
    }

    @Test func aSyncErrorShowsOnlyWhenThereIsOne() async throws {
        let message = "This Project is too large for iCloud, so it stays here."
        let projects = [project(26, opened: 400)]
        await show(projects) { snapshot in #expect(texts(message, in: snapshot).isEmpty) }
        await show(projects, syncError: message) { snapshot in #expect(texts(message, in: snapshot).count == 1, "\(snapshot.texts)") }
    }
}
