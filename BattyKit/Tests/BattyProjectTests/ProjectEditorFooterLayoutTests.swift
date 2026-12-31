// ProjectEditorFooterLayoutTests.swift

import Foundation
import SwiftUI
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

/// The whole editor on one stored Project. Texts are told apart by their
/// number of characters.
@MainActor
private struct HostedEditor {
    let fixture: ProjectBackgroundFixture
    let store: ProjectStore
    let model: ProjectEditorViewModel

    init(_ layout: ProjectLayout, runsCommands: Bool = true) throws {
        fixture = try ProjectBackgroundFixture()
        store = ProjectStore(fileURL: fixture.projectsFile)
        var project = fixture.project(name: "Site", background: nil, layout: layout)
        project.runStartupCommandsOnOpen = runsCommands
        try store.upsert(project)
        model = ProjectEditorViewModel(
            store: store, initialSelection: project.id, folders: .allPresent(), backgrounds: fixture.library)
    }

    func show(height: CGFloat, _ read: (HeaderSnapshot) async throws -> Void) async rethrows {
        let snapshot = HeaderSnapshot(ProjectEditorView(model: model), size: CGSize(width: 1024, height: height))
        defer { snapshot.probe.tearDown() }
        await snapshot.probe.settleConverged()
        try await read(snapshot)
    }
}

@MainActor
struct ProjectEditorFooterLayoutTests {
    /// The content of a window on a display that is 768 points high.
    @Test func theFooterFitsAShortWindowWithACustomLayout() async throws {
        let editor = try HostedEditor(ProjectLayout(root: .pane(.terminal()), preset: nil))
        try await editor.show(height: 652) { snapshot in
            let toggle = try #require(snapshot.texts.first { $0.characters == "Run when the Project opens".count })
            #expect(toggle.frame.minY >= 0 && toggle.frame.maxY <= 652)
            // The lowest text of that length, since "Layout" has it too.
            let revert = try #require(snapshot.texts.filter { $0.frame.minX > 800 && $0.characters == "Revert".count }.max { $0.frame.maxY < $1.frame.maxY })
            let openAndSave = snapshot.texts.filter { $0.characters == "Save".count && abs($0.frame.midY - revert.frame.midY) < 4 }
            #expect(openAndSave.count == 2, "\(snapshot.texts)")
            for text in openAndSave + [revert] {
                #expect(text.frame.minX >= 221 && text.frame.maxX <= 1024 && text.frame.minY >= 600 && text.frame.maxY <= 652, "\(text)")
            }
        }
    }
}

@MainActor
struct ProjectEditorShownStateTests {
    private func shows(_ string: String, in snapshot: HeaderSnapshot) -> Bool {
        snapshot.texts.contains { $0.characters == string.count }
    }

    @Test func theCommandsOffHintFollowsTheToggleAndTheCommands() async throws {
        let hint = "Startup commands won't run when this Project opens."
        let editor = try HostedEditor(ProjectLayout(root: .pane(.terminal(tabs: [ProjectTab(startupCommand: "claude")]))), runsCommands: false)
        await editor.show(height: 740) { snapshot in
            #expect(shows(hint, in: snapshot), "\(snapshot.texts)")
            editor.model.setRunStartupCommandsOnOpen(true)
            await snapshot.probe.settleConverged()
            #expect(!shows(hint, in: snapshot))
            editor.model.setRunStartupCommandsOnOpen(false)
            await snapshot.probe.settleConverged()
            #expect(shows(hint, in: snapshot))
            editor.model.setTabCommand(0, "")
            await snapshot.probe.settleConverged()
            #expect(!shows(hint, in: snapshot))
        }
    }

    /// The same change from outside twice: before and after an edit here.
    @Test func onlyAnEditedProjectSaysThatItWasChanged() async throws {
        let line = ProjectEditorViewModel.message(for: .changed)
        let editor = try HostedEditor(.preset(.singlePane))
        try await editor.show(height: 740) { snapshot in
            @MainActor func rename(_ name: String) async throws {
                var theirs = try #require(editor.store.projects.first)
                theirs.name = name
                try editor.store.upsert(theirs)
                await snapshot.probe.settleConverged()
                _ = try snapshot.field(name)
            }
            try await rename("From the CLI")
            #expect(!shows(line, in: snapshot))
            editor.model.setColor(.brown)
            try await rename("Again")
            #expect(shows(line, in: snapshot), "\(snapshot.texts)")
        }
    }
}
