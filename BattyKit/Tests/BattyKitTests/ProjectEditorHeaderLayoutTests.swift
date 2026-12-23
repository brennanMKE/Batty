// ProjectEditorHeaderLayoutTests.swift

import AppKit
import BattyXPCCore
import Foundation
import SwiftUI
import Testing
@testable import BattyKit

enum HeaderCase: String, CaseIterable, CustomTestStringConvertible {
    case noPairedServer, noneChosen, serverChosen, notPaired, longNames, sessionDraftWithErrors

    var testDescription: String { rawValue }
    var isLongOrUnpaired: Bool { self == .notPaired || self == .longNames || self == .sessionDraftWithErrors }
}

/// The laid-out header (or whole editor): its texts, and the AppKit controls
/// below the host, in the host's top-left coordinates. Which SwiftUI controls
/// have an `NSControl` depends on the macOS version; the others are measured
/// by their texts.
@MainActor
final class HeaderSnapshot {
    struct TextItem: CustomStringConvertible {
        let frame: CGRect
        let lines: Int
        let isTruncated: Bool
        let characters: Int

        var description: String { "text \(frame.integral) lines=\(lines) truncated=\(isTruncated) characters=\(characters)" }
    }

    struct ControlItem: CustomStringConvertible {
        let control: NSControl
        let frame: CGRect

        var description: String { "\(type(of: control)) \(frame.integral) \u{201C}\(control.stringValue)\u{201D}" }
    }

    /// Not observable, so filling it while SwiftUI lays out writes no
    /// observed state.
    private final class Box {
        var texts: [TextItem] = []
    }

    let probe: LayoutConvergenceProbe
    private let box = Box()

    init(_ content: some View, size: CGSize) {
        let box = box
        probe = LayoutConvergenceProbe(
            content
                .frame(width: size.width, height: size.height, alignment: .top)
                .overlayPreferenceValue(Text.LayoutKey.self) { layouts in
                    GeometryReader { proxy in
                        let _ = (box.texts = layouts.compactMap { item in
                            guard !item.layout.isEmpty else { return nil }
                            let origin = proxy[item.origin]
                            let rect = item.layout.reduce(CGRect.null) { $0.union($1.typographicBounds.rect) }
                            return TextItem(
                                frame: rect.offsetBy(dx: origin.x, dy: origin.y),
                                lines: item.layout.count, isTruncated: item.layout.isTruncated,
                                characters: item.layout.reduce(0) { $0 + $1.reduce(0) { $0 + $1.characterIndices.count } })
                        })
                        Color.clear
                    }
                },
            size: size)
    }

    var texts: [TextItem] { box.texts }

    var controls: [ControlItem] {
        probe.allViews().compactMap { view in
            guard let control = view as? NSControl, !control.isHiddenOrHasHiddenAncestor, control.bounds.width > 0 else { return nil }
            // A control inside another one (a field's own parts) isn't laid out by the header.
            var parent = control.superview
            while let current = parent {
                if current is NSControl { return nil }
                parent = current.superview
            }
            return ControlItem(control: control, frame: probe.root.convert(control.alignmentRect(forFrame: control.frame), from: control.superview))
        }
    }

    func field(_ value: String) throws -> CGRect {
        try #require(controls.first { $0.control is NSTextField && $0.control.stringValue == value }?.frame, "no field shows \(value)")
    }

    func openOn() throws -> CGRect {
        try #require(controls.first { $0.control is NSSegmentedControl }?.frame)
    }
}

/// The Project Editor's header at the widths the window's minimum (960) and
/// default (1,120) sizes give it.
@MainActor
struct ProjectEditorHeaderLayoutTests {
    nonisolated static let widths: [CGFloat] = [739, 899]

    static let name = "Website"
    static let folder = "/Users/sam/Developer/Website"
    static let serverFolder = "~/Developer/Website"
    static let longName = "Customer support website for the northern region"
    static let longFolder = "/Users/sam/Developer/" + String(repeating: "customer-support-website/", count: 7) + "app"
    static let longServerFolder = "~/Developer/" + String(repeating: "customer-support-website/", count: 7) + "app"
    static let shortServer = RemoteServerRef(pin: "aa11", name: "harbor")
    static let longServer = RemoteServerRef(pin: "bb22", name: "harbor-build-machine-in-the-north-office")

    static func model(_ header: HeaderCase, serverFolder: String? = nil) -> ProjectEditorViewModel {
        let server = switch header {
        case .noPairedServer, .noneChosen: RemoteServerRef?.none
        case .serverChosen, .notPaired: shortServer
        case .longNames, .sessionDraftWithErrors: longServer
        }
        let paired: [RemoteServerRef] = switch header {
        case .noPairedServer: []
        case .noneChosen, .serverChosen: [shortServer]
        case .notPaired: [longServer]
        case .longNames, .sessionDraftWithErrors: [shortServer, longServer]
        }
        let isLong = header == .longNames || header == .sessionDraftWithErrors
        let project = Project(
            name: isLong ? longName : name, rootPath: isLong ? longFolder : folder, color: .teal, symbol: .chip,
            isShared: header == .longNames,
            remote: server.map { ProjectRemote(serverKeyHash: $0.pin, serverName: $0.name, rootPath: serverFolder ?? (isLong ? longServerFolder : Self.serverFolder)) },
            opensOn: server == nil ? .thisMac : .remote)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("batty-header-\(UUID().uuidString).json")
        let model = ProjectEditorViewModel(
            store: ProjectStore(fileURL: file),
            directoryExists: { _ in true },
            featureFlags: FeatureFlags(sharedProjectImages: false, remoteTerminals: true),
            remoteServers: { paired },
            remoteGateOpen: { true },
            recentRemoteFolders: { _ in ["~/Developer/Other"] })
        model.requestNavigation(.newDraft(ProjectDraft(project: project)))
        return model
    }

    static func validation(_ header: HeaderCase, _ model: ProjectEditorViewModel) -> ProjectEditorValidation {
        guard header == .sessionDraftWithErrors else { return ProjectEditorValidation() }
        return ProjectEditorValidation(
            errors: [
                .name: "Another Project already has this name. Choose a different one.",
                .root: "Choose the Project's folder on this Mac.",
                .remoteFolder: "Enter a folder on the server that starts with / or ~.",
            ],
            warnings: [
                .remoteServer: "This Session has terminals on more than one computer, so no server was filled in. Choose the server the Project should open on.",
                .opensOn: "3 of this Session's Tabs and views will open on another computer than the one they are on now, because the Project opens on its server.",
            ])
    }

    private static func header(_ header: HeaderCase, serverFolder: String? = nil) -> some View {
        let model = model(header, serverFolder: serverFolder)
        return ProjectHeaderFields(model: model, validation: validation(header, model))
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Lays `header` out `width` wide and hands it to `read`.
    private func withHeader(_ header: HeaderCase, width: CGFloat, serverFolder: String? = nil, _ read: (HeaderSnapshot) throws -> Void) async rethrows {
        let snapshot = HeaderSnapshot(Self.header(header, serverFolder: serverFolder), size: CGSize(width: width, height: 740))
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
            #expect(snapshot.texts.count >= 4 && snapshot.controls.count >= 2)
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
            // Only the Server popup, right after its label, shortens a name. It
            // lays out every entry's title in one place to find its width.
            let truncated = snapshot.texts.filter(\.isTruncated)
            #expect(truncated.isEmpty || header.isLongOrUnpaired, "\(truncated)")
            #expect(truncated.allSatisfy { $0.frame.minX < 90 && $0.frame.width <= 170 }, "\(truncated)")
            for control in snapshot.controls where !(control.control is NSTextField) {
                if control.control is NSPopUpButton, header.isLongOrUnpaired { continue }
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
            if let remote = draft.remote {
                let serverFolderWidth = try snapshot.field(remote.rootPath).width
                #expect(serverFolderWidth >= 180)
            }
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

    @Test(arguments: widths)
    func noneAddsAtMostOneRow(width: CGFloat) {
        let extra = size(.noneChosen, width: width).height - size(.noPairedServer, width: width).height
        #expect(extra > 0 && extra <= 40)
    }

    @Test(arguments: widths)
    func noServerRowWithoutAPairedServer(width: CGFloat) async throws {
        try await withHeader(.noPairedServer, width: width) { snapshot in
            let folder = try snapshot.field(Self.folder)
            #expect(snapshot.texts.allSatisfy { $0.frame.minY < folder.maxY })
            #expect(snapshot.controls.allSatisfy { $0.frame.minY < folder.maxY })
            #expect(!snapshot.controls.contains { $0.control is NSPopUpButton || $0.control is NSSegmentedControl })
        }
    }

    @Test func openOnMovesBelowOnlyWhenTheRowIsTooNarrow() async throws {
        func isBelow(_ header: HeaderCase, _ width: CGFloat, folder: String) async throws -> Bool {
            var result = false
            try await withHeader(header, width: width) { snapshot in
                result = try snapshot.openOn().minY >= snapshot.field(folder).maxY
            }
            return result
        }
        #expect(try await !isBelow(.serverChosen, 739, folder: Self.serverFolder))
        #expect(try await isBelow(.longNames, 739, folder: Self.longServerFolder))
        #expect(try await !isBelow(.longNames, 1200, folder: Self.longServerFolder))
    }

    /// The same field, not a new one with the same text: a replaced field
    /// drops the insertion point.
    @Test(arguments: [HeaderCase.longNames, .notPaired])
    func theServersFolderFieldSurvivesOpenOnMoving(header: HeaderCase) async throws {
        let model = Self.model(header)
        let folder = try #require(model.draft?.remote?.rootPath)
        let probe = LayoutConvergenceProbe(
            ProjectHeaderFields(model: model, validation: Self.validation(header, model))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top),
            size: CGSize(width: 1100, height: 400))
        defer { probe.tearDown() }

        func read() throws -> (field: NSTextField, openOn: NSSegmentedControl, isBelow: Bool) {
            let views = probe.allViews()
            let field = try #require(views.compactMap { $0 as? NSTextField }.first { $0.stringValue == folder })
            let openOn = try #require(views.compactMap { $0 as? NSSegmentedControl }.first)
            let fieldFrame = probe.root.convert(field.bounds, from: field)
            return (field, openOn, probe.root.convert(openOn.bounds, from: openOn).minY >= fieldFrame.maxY)
        }

        await probe.settleConverged()
        let wide = try read()
        #expect(!wide.isBelow)
        for (width, isBelow) in [(CGFloat(739), true), (1100, false)] {
            probe.resize(to: CGSize(width: width, height: 400))
            await probe.settleConverged()
            let now = try read()
            #expect(now.isBelow == isBelow, "at \(width)")
            #expect(now.field === wide.field, "at \(width)")
            #expect(now.openOn === wide.openOn, "at \(width)")
        }
    }

    /// SwiftUI writes the unchanged text back when a field loses focus.
    @Test func passingThroughTheFolderFieldIsNotAChoice() async throws {
        let model = Self.model(.noneChosen)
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

    @Test(arguments: [HeaderCase.serverChosen, .longNames], widths)
    func typingALongPathDoesNotMoveOpenOn(header: HeaderCase, width: CGFloat) async throws {
        var frames: [CGRect] = []
        for folder in ["~/a", "~/" + String(repeating: "a", count: 198)] {
            try await withHeader(header, width: width, serverFolder: folder) { frames.append(try $0.openOn()) }
        }
        #expect(frames[0] == frames[1])
    }

    /// Name, Folder, Theme, Startup commands and Layout, in the whole editor.
    @Test(arguments: [CGFloat(960), 1120])
    func rowsShareTheHeadersLeftEdge(width: CGFloat) async throws {
        let snapshot = HeaderSnapshot(ProjectEditorView(model: Self.model(.serverChosen)), size: CGSize(width: width, height: 740))
        await snapshot.probe.settleConverged()
        defer { snapshot.probe.tearDown() }
        let labels = snapshot.texts.filter { $0.frame.minX > 221 && $0.frame.minX < 251 }
        let left = try #require(labels.map(\.frame.minX).min())
        #expect(labels.count >= 6)
        #expect(labels.allSatisfy { $0.frame.minX <= left + 2 }, "\(labels)")
    }

    @Test func shortServerNameKeepsShortNamesAndBothEnds() {
        #expect(shortServerName("") == "")
        #expect(shortServerName("harbor-build-1") == "harbor-build-1")
        #expect(shortServerName("harbor-build-12") == "harbor-\u{2026}ild-12")
        #expect(shortServerName(Self.longServer.name) == "harbor-\u{2026}office")
    }
}
