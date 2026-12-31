// ProjectEditorHeaderLayoutTests.swift

import AppKit
import Foundation
import SwiftUI
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

enum HeaderCase: String, CaseIterable, CustomTestStringConvertible {
    case plain, longNames, sessionDraftWithErrors

    var testDescription: String { rawValue }
}

/// The Project Editor's header at the widths the window's minimum (960) and
/// default (1,120) sizes give it.
@MainActor
struct ProjectEditorHeaderLayoutTests {
    nonisolated static let widths: [CGFloat] = [739, 899]

    static let name = "Website"
    static let folder = "/Users/sam/Developer/Website"
    static let longName = "Customer support website for the northern region"
    static let longFolder = "/Users/sam/Developer/" + String(repeating: "customer-support-website/", count: 7) + "app"

    static func model(_ header: HeaderCase) -> ProjectEditorViewModel {
        let isLong = header != .plain
        let project = Project(
            name: isLong ? longName : name, rootPath: isLong ? longFolder : folder, color: .teal, symbol: .chip,
            isShared: header == .longNames)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("batty-header-\(UUID().uuidString).json")
        let model = ProjectEditorViewModel(
            store: ProjectStore(fileURL: file),
            folders: .allPresent(),
            featureFlags: FeatureFlags(sharedProjectImages: false, remoteTerminals: true))
        model.requestNavigation(.newDraft(ProjectDraft(stored: project)))
        return model
    }

    static func validation(_ header: HeaderCase, _ model: ProjectEditorViewModel) -> ProjectEditorValidation {
        guard header == .sessionDraftWithErrors else { return ProjectEditorValidation() }
        return ProjectEditorValidation(
            errors: [
                .name: "Another Project already has this name. Choose a different one.",
                .root: "Choose the Project's root folder.",
            ])
    }

    private static func header(_ header: HeaderCase) -> some View {
        let model = model(header)
        return ProjectHeaderFields(model: model, validation: validation(header, model))
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Lays `header` out `width` wide and hands it to `read`.
    private func withHeader(_ header: HeaderCase, width: CGFloat, _ read: (HeaderSnapshot) throws -> Void) async rethrows {
        let snapshot = HeaderSnapshot(Self.header(header), size: CGSize(width: width, height: 740))
        await snapshot.probe.settleConverged()
        defer { snapshot.probe.tearDown() }
        try read(snapshot)
    }

    private func size(_ header: HeaderCase, width: CGFloat) -> CGSize {
        NSHostingController(rootView: Self.header(header)).sizeThatFits(in: CGSize(width: width, height: 740))
    }

    @Test(arguments: HeaderCase.allCases, widths)
    func everythingStaysInsideTheHeader(header: HeaderCase, width: CGFloat) async {
        #expect(size(header, width: width).width <= width)
        await withHeader(header, width: width) { snapshot in
            #expect(snapshot.texts.count >= 2 && snapshot.controls.count >= 2)
            for text in snapshot.texts {
                #expect(text.frame.minX >= 19 && text.frame.maxX <= width - 19, "\(text)")
            }
            for control in snapshot.controls {
                #expect(control.frame.minX >= 19 && control.frame.maxX <= width - 19, "\(control)")
            }
        }
    }

    @Test(arguments: HeaderCase.allCases, widths)
    func noLabelWrapsOrIsCutOff(header: HeaderCase, width: CGFloat) async {
        await withHeader(header, width: width) { snapshot in
            for text in snapshot.texts {
                #expect(text.lines == 1 || text.frame.width >= 400, "\(text)")
            }
            #expect(snapshot.texts.filter(\.isTruncated).isEmpty)
            for control in snapshot.controls where !(control.control is NSTextField) {
                #expect(control.frame.width >= control.control.intrinsicContentSize.width - 1, "\(control)")
            }
        }
    }

    @Test(arguments: HeaderCase.allCases, widths)
    func fieldsKeepAUsableWidth(header: HeaderCase, width: CGFloat) async throws {
        let draft = try #require(Self.model(header).draft)
        try await withHeader(header, width: width) { snapshot in
            let nameWidth = try snapshot.field(draft.name).width
            #expect(nameWidth >= 110)
            let folderWidth = try snapshot.field(draft.rootPath).width
            #expect(folderWidth >= 400)
        }
    }

    @Test(arguments: HeaderCase.allCases, widths)
    func noEmptyBands(header: HeaderCase, width: CGFloat) async throws {
        #expect(size(header, width: width).height <= 260)
        guard header != .sessionDraftWithErrors else { return }
        let draft = try #require(Self.model(header).draft)
        try await withHeader(header, width: width) { snapshot in
            let gap = try snapshot.field(draft.rootPath).minY - snapshot.field(draft.name).minY
            #expect(gap > 0 && gap <= 45)
        }
    }

    /// Name and Folder: nothing asks where the Project opens.
    @Test(arguments: HeaderCase.allCases)
    func theHeaderHasNoServerRow(header: HeaderCase) async throws {
        let draft = try #require(Self.model(header).draft)
        try await withHeader(header, width: 899) { snapshot in
            #expect(!snapshot.controls.contains { $0.control is NSPopUpButton || $0.control is NSSegmentedControl })
            guard header != .sessionDraftWithErrors else { return }
            let folder = try snapshot.field(draft.rootPath)
            #expect(snapshot.texts.allSatisfy { $0.frame.minY < folder.maxY } && snapshot.controls.allSatisfy { $0.frame.minY < folder.maxY })
        }
    }

    /// SwiftUI writes the unchanged text back when a field loses focus.
    @Test func passingThroughTheFolderFieldIsNotAChoice() async throws {
        let model = Self.model(.plain)
        var draft = ProjectDraft(name: Self.name, rootPath: Self.folder, color: .pink)
        draft.rootNeedsChoosing = true
        model.requestNavigation(.newDraft(draft))
        model.resolveUnsaved(.discard)
        try #require(model.draft?.rootNeedsChoosing == true)
        let probe = LayoutConvergenceProbe(
            ProjectHeaderFields(model: model, validation: model.validate()).fixedSize(horizontal: false, vertical: true),
            size: CGSize(width: 899, height: 400))
        defer { probe.tearDown() }
        await probe.settleConverged()
        let field = try #require(probe.allViews().compactMap { $0 as? NSTextField }.first { $0.stringValue == Self.folder })
        #expect(probe.window.makeFirstResponder(field))
        #expect(field.currentEditor() != nil)
        await probe.settleConverged()
        #expect(probe.window.makeFirstResponder(nil))
        await probe.settleConverged()
        #expect(model.draft?.rootNeedsChoosing == true)
        #expect(model.draft?.rootPath == Self.folder)
        #expect(model.save() == nil)
    }

    /// Name, Folder, Theme, Startup commands and Layout, in the whole editor.
    @Test(arguments: [CGFloat(960), 1120])
    func rowsShareTheHeadersLeftEdge(width: CGFloat) async throws {
        let snapshot = HeaderSnapshot(ProjectEditorView(model: Self.model(.plain)), size: CGSize(width: width, height: 740))
        await snapshot.probe.settleConverged()
        defer { snapshot.probe.tearDown() }
        let labels = snapshot.texts.filter { $0.frame.minX > 221 && $0.frame.minX < 251 }
        let left = try #require(labels.map(\.frame.minX).min())
        #expect(labels.count >= 6)
        #expect(labels.allSatisfy { $0.frame.minX <= left + 2 }, "\(labels)")
    }
}
