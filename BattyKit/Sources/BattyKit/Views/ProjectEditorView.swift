// ProjectEditorView.swift

import AppKit
import BattyXPCCore
import OSLog
import SwiftUI

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "ProjectEditorView")

extension PaneContentKind {
    var projectEditorGlyph: String {
        switch self {
        case .terminal: ">_"
        case .gitStatus: "\u{2387}"
        case .processStatus: "\u{2261}"
        case .systemMetrics: "\u{25A5}"
        case .lmStudioDashboard: "LM"
        case .logs: "\u{2630}"
        case .unavailable: "?"
        }
    }

    var projectEditorColor: Color {
        let hex: String = switch self {
        case .terminal: "#7AA2F7"
        case .gitStatus: "#F2A65A"
        case .processStatus: "#5CC8B0"
        case .systemMetrics: "#B48EF0"
        case .lmStudioDashboard: "#F07FA8"
        case .logs: "#E0C060"
        case .unavailable: "#9AA0A6"
        }
        return RGBColor(hex: hex)?.swiftUIColor ?? .gray
    }

    var projectEditorBlurb: String {
        switch self {
        case .terminal: ""
        case .gitStatus: String(localized: "Branch, changes and recent commits for a repository.", comment: "Project Editor: Git Status view blurb")
        case .processStatus: String(localized: "Live process list.", comment: "Project Editor: Process Status view blurb")
        case .systemMetrics: String(localized: "CPU, memory and GPU load for this Mac.", comment: "Project Editor: System Metrics view blurb")
        case .lmStudioDashboard: String(localized: "Loaded models and server status from LM Studio.", comment: "Project Editor: LM Studio view blurb")
        case .logs: String(localized: "This Mac's log, filtered by a predicate.", comment: "Project Editor: Logs view blurb")
        case .unavailable: String(localized: "This view needs a newer Batty. It is kept as is.", comment: "Project Editor: blurb for a stored view kind this Batty doesn't know")
        }
    }

    var projectEditorIdentifier: String { rawValue }
}

enum ProjectEditorPanels {
    /// Calls back with the chosen folder, or nil when the panel was cancelled.
    typealias Presenter = (NSOpenPanel, NSWindow, @escaping (URL?) -> Void) -> Void

    static let sheetPresenter: Presenter = { panel, window, completion in
        panel.beginSheetModal(for: window) { response in
            completion(response == .OK ? panel.url : nil)
        }
    }

    /// Presented from a button action only, never from a view update. The panel
    /// is a sheet on the editor so `attachedSheet` is non-nil and the editor's
    /// Cmd-W and Cmd-Q rules for a sheet cover it; `runModal()` would leave
    /// both unexamined. The callers pass the editor's own window, never the key window, so
    /// an accessibility press while another window is key still lands on the
    /// editor. With no editor window nothing is presented.
    /// `completion` runs once from the panel's own completion handler with the
    /// chosen folder, and never for a cancelled panel.
    static func chooseDirectory(
        startingAt url: URL?,
        message: String,
        window: NSWindow?,
        present: Presenter = sheetPresenter,
        completion: @escaping (URL) -> Void
    ) {
        guard let window else {
            logger.error("chooseDirectory: no window to present the open panel on")
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.directoryURL = url
        panel.message = message
        present(panel, window) { chosen in
            guard let chosen else { return }
            completion(chosen)
        }
    }

    static func chooseRoot(
        for model: ProjectEditorViewModel,
        window: NSWindow? = ProjectEditorWindowController.shared.window,
        present: Presenter = sheetPresenter
    ) {
        // An empty path would mean the current directory.
        let current = model.draft.map { ProjectDraft.normalizedRoot($0.rootPath) }.flatMap { $0.isEmpty ? nil : URL(filePath: $0, directoryHint: .isDirectory) }
        chooseDirectory(
            startingAt: current,
            message: String(localized: "Choose the Project's root folder", comment: "Project Editor: open panel message"),
            window: window,
            present: present
        ) { [weak model, id = model.draft?.id] url in
            guard let model, model.draft?.id == id else { return }
            model.applyChosenRoot(url)
        }
    }

    /// `tab` nil is the repository folder of a Git Status Pane.
    static func chooseFolder(
        for model: ProjectEditorViewModel,
        tab: Int?,
        window: NSWindow? = ProjectEditorWindowController.shared.window,
        present: Presenter = sheetPresenter
    ) {
        guard let draft = model.draft, let target = model.folderTarget(tab: tab) else { return }
        let root = URL(filePath: ProjectDraft.normalizedRoot(draft.rootPath), directoryHint: .isDirectory)
        chooseDirectory(
            startingAt: root,
            message: String(localized: "Choose a folder inside the Project's root folder", comment: "Project Editor: open panel message"),
            window: window,
            present: present
        ) { [weak model] url in
            model?.chooseDirectory(url, for: target)
        }
    }
}

private struct PendingPresetChange: Identifiable {
    let id = UUID()
    let preset: PaneLayout
    let droppedSlots: [Int]
    /// `takenArrangements` when it was asked.
    let arrangement: Int
}

struct ProjectEditorView: View {
    let model: ProjectEditorViewModel

    @State private var pendingPreset: PendingPresetChange?
    @State private var pendingCopy = false

    var body: some View {
        HStack(spacing: 0) {
            ProjectListColumn(model: model)
                .frame(width: 220)
            Divider()
            if model.draft != nil {
                ProjectEditorMain(model: model, pendingPreset: $pendingPreset, pendingCopy: $pendingCopy)
            } else {
                ProjectEditorEmptyState(model: model)
            }
        }
        .frame(minWidth: 960, minHeight: 620)
        // A question about one Project's layout isn't for another one.
        .onChange(of: model.selectedID) {
            pendingPreset = nil
            pendingCopy = false
        }
        .confirmationDialog(
            String(localized: "Save changes to this Project?", comment: "Project Editor unsaved-changes question"),
            isPresented: Binding(
                get: { model.pendingNavigation != nil },
                set: { if !$0 { model.resolveUnsaved(.cancel) } }
            )
        ) {
            Button("Save") { model.resolveUnsaved(.save) }
            Button("Discard Changes", role: .destructive) { model.resolveUnsaved(.discard) }
            Button("Cancel", role: .cancel) { model.resolveUnsaved(.cancel) }
        } message: {
            Text("Your changes will be lost if you discard them.")
        }
        .confirmationDialog(
            deletionTitle,
            isPresented: Binding(
                get: { model.pendingDeletion != nil },
                set: { if !$0 { model.cancelDeletion() } }
            )
        ) {
            Button("Delete", role: .destructive) { model.confirmDeletion() }
            Button("Cancel", role: .cancel) { model.cancelDeletion() }
        } message: {
            Text("This removes the Project definition. Sessions already open from it stay open.")
        }
        .confirmationDialog(
            String(localized: "Remove panes?", comment: "Project Editor: changing the layout drops configured Panes"),
            isPresented: Binding(
                get: { pendingPreset != nil },
                set: { if !$0 { pendingPreset = nil } }
            ),
            presenting: pendingPreset
        ) { change in
            Button("Remove Panes", role: .destructive) {
                model.confirmPresetChange(to: change.preset, dropping: change.droppedSlots, arrangement: change.arrangement)
                pendingPreset = nil
            }
            Button("Cancel", role: .cancel) { pendingPreset = nil }
        } message: { change in
            Text(droppedMessage(change.droppedSlots))
        }
        .confirmationDialog(
            String(localized: "Replace this layout?", comment: "Project Editor: Copy from current Session would discard configured Panes"),
            isPresented: $pendingCopy
        ) {
            Button("Replace", role: .destructive) {
                model.copyFromCurrentSession(confirmDiscard: true)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The Tabs, commands and views set up in this Project's Panes will be replaced by those of the current Session.")
        }
    }

    private var deletionTitle: String {
        let name = model.pendingDeletion.flatMap { model.store.project(id: $0)?.name } ?? ""
        return String(localized: "Delete \u{201C}\(name)\u{201D}?", comment: "Project Editor: delete confirmation title")
    }

    private func droppedMessage(_ slots: [Int]) -> String {
        let numbers = slots.map { String($0 + 1) }.formatted(.list(type: .and))
        return String(localized: "The layout has fewer panes. The Tabs, commands and views set up in Pane \(numbers) will be removed.", comment: "Project Editor: panes dropped by a layout change")
    }
}

private struct ProjectEditorEmptyState: View {
    let model: ProjectEditorViewModel

    var body: some View {
        VStack(spacing: 12) {
            switch model.placeholder {
            case .unreadable(let path):
                Text("Batty Can't Read Your Saved Projects")
                    .font(.headline)
                Text("Your Projects haven't been changed. Check that Batty can read this file, then open this window again.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Text(verbatim: path)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("project-editor.empty.unreadable-path")
            case .browse:
                Text("Select a Project to edit it")
                    .font(.headline)
                Text("Choose a Project in the list, or start a new one.", comment: "Project Editor: shown when no Project is selected")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button {
                    model.requestNewProject()
                } label: {
                    Text("New Project\u{2026}", comment: "Project Editor: browse-state button that starts a new Project")
                }
                .accessibilityIdentifier("project-editor.browse.new-project")
            case .noProjects, nil:
                Text("No Projects yet")
                    .font(.headline)
                Text("A Project opens a Session with its folder, color, layout and startup commands already set up.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("New Project\u{2026}") { model.requestNewProject() }
                    .accessibilityIdentifier("project-editor.empty.new-project")
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(model.placeholder == .browse ? "project-editor.browse" : "project-editor.empty")
    }
}

// MARK: - Projects list

private struct ProjectListColumn: View {
    let model: ProjectEditorViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("PROJECTS")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 18)
                .padding(.top, 12)
                .padding(.bottom, 4)
            List(
                selection: Binding<UUID?>(
                    get: { model.selectedID },
                    set: { if let id = $0 { model.requestSelect(id) } }
                )
            ) {
                ForEach(model.listEntries) { entry in
                    ProjectListRow(entry: entry)
                        .tag(entry.id)
                        .contextMenu {
                            if model.offersOnServer {
                                Button("Open on Remote\u{2026}") { model.openOnServer(entry.id) }
                                    .disabled(!model.canOpenOnServer(entry.id))
                                Divider()
                            }
                            Button("Move Up") { model.moveProject(entry.id, by: -1) }
                                .disabled(!model.canMoveProject(entry.id, by: -1))
                            Button("Move Down") { model.moveProject(entry.id, by: 1) }
                                .disabled(!model.canMoveProject(entry.id, by: 1))
                            Divider()
                            Button("Delete\u{2026}", role: .destructive) { model.requestDelete(entry.id) }
                        }
                }
                .onMove { model.moveProjects(from: $0, to: $1) }
            }
            .listStyle(.sidebar)
            .onDeleteCommand {
                if let id = model.selectedID { model.requestDelete(id) }
            }
            .accessibilityIdentifier("project-editor.list")

            Button {
                model.requestNewProject()
            } label: {
                Label("New Project\u{2026}", systemImage: "plus")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(10)
            .accessibilityIdentifier("project-editor.new-project")
        }
        .background(Color(nsColor: .controlBackgroundColor))
    }
}

private struct ProjectListRow: View {
    let entry: ProjectEditorListEntry

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: entry.systemName)
                .foregroundStyle(entry.drawnColor)
                .frame(width: 18)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(entry.name)
                        .fontWeight(.semibold)
                        .lineLimit(1)
                    if entry.isShared {
                        Image(systemName: "icloud")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                }
                Text(entry.path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(entry.isUnsavedNew ? "project-editor.list.row.new" : "project-editor.list.row.\(entry.name)")
    }
}

// MARK: - Main column

private struct ProjectEditorMain: View {
    let model: ProjectEditorViewModel
    @Binding var pendingPreset: PendingPresetChange?
    @Binding var pendingCopy: Bool

    var body: some View {
        let validation = model.validate()
        VStack(spacing: 0) {
            if let notice = model.notice {
                Label(ProjectEditorViewModel.message(for: notice), systemImage: "arrow.triangle.2.circlepath")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.top, 10)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("project-editor.changed")
            }
            ProjectHeaderFields(model: model, validation: validation)
                .fixedSize(horizontal: false, vertical: true)
            ProjectThemeRow(model: model, validation: validation)
                .id(model.selectedID)
                .fixedSize(horizontal: false, vertical: true)
            if model.showsBackground {
                ProjectBackgroundRow(model: model, validation: validation)
                    // A draft swapped in while the sheet is up ends the sheet, so
                    // its Cancel can't write one Project's value onto another.
                    .id(model.selectedID)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ProjectStartupCommandsRow(model: model, validation: validation)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack(spacing: 0) {
                // On a short window the Layout column scrolls instead of pushing
                // the footer below the window's bottom edge.
                ViewThatFits(in: .vertical) {
                    ProjectLayoutSection(model: model, pendingPreset: $pendingPreset, pendingCopy: $pendingCopy)
                    ScrollView(.vertical) {
                        ProjectLayoutSection(model: model, pendingPreset: $pendingPreset, pendingCopy: $pendingCopy)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                }
                Divider()
                PaneInspector(model: model, validation: validation)
                    .frame(width: 340)
            }
            Divider()
            ProjectEditorFooter(model: model, validation: validation)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct ProjectThemeRow: View {
    let model: ProjectEditorViewModel
    let validation: ProjectEditorValidation
    @State private var isEditing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text("Theme").font(.caption).foregroundStyle(.secondary)
                Text(model.themeSummary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .accessibilityIdentifier("project-editor.theme.summary")
                Spacer()
                Button("Edit\u{2026}") { isEditing = true }
                    .accessibilityIdentifier("project-editor.theme.edit")
            }
            FieldMessages(error: nil, warning: validation.warnings[.theme], identifier: "project-editor.theme")
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 8)
        .sheet(isPresented: $isEditing) {
            ProjectThemeSheet(isPresented: $isEditing, model: model)
                .id(model.takenThemes)
        }
    }
}

private struct ProjectStartupCommandsRow: View {
    let model: ProjectEditorViewModel
    let validation: ProjectEditorValidation

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            toggleRow
            FieldMessages(error: nil, warning: validation.warnings[.startupCommands], identifier: "project-editor.startup-commands")
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 8)
    }

    private var toggleRow: some View {
        HStack(spacing: 8) {
            Text("Startup commands").font(.caption).foregroundStyle(.secondary)
            Toggle(
                "Run when the Project opens",
                isOn: Binding(
                    get: { model.draft?.runStartupCommandsOnOpen ?? false },
                    set: { model.setRunStartupCommandsOnOpen($0) }
                )
            )
            .accessibilityIdentifier("project-editor.run-commands")
            if model.draft?.showsCommandsOffHint == true {
                Text("Startup commands won't run when this Project opens.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .accessibilityIdentifier("project-editor.commands-off-hint")
            }
            Spacer()
        }
    }
}

private struct ProjectBackgroundRow: View {
    let model: ProjectEditorViewModel
    let validation: ProjectEditorValidation
    @State private var isEditing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text("Background").font(.caption).foregroundStyle(.secondary)
                Text(model.backgroundSummary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .accessibilityIdentifier("project-editor.background.summary")
                Spacer()
                Button("Edit\u{2026}") { isEditing = true }
                    .accessibilityIdentifier("project-editor.background.edit")
            }
            FieldMessages(error: nil, warning: validation.warnings[.background], identifier: "project-editor.background")
            if let caption = model.sharedImageCaption {
                HStack(spacing: 8) {
                    Text(caption)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("project-editor.background.shared-image")
                    Button("Don't Use This Image") { model.declineSharedImage() }
                        .controlSize(.small)
                        .accessibilityIdentifier("project-editor.background.decline")
                }
            }
            if let message = model.sharedImageMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("project-editor.background.shared-image-message")
            }
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 8)
        .sheet(isPresented: $isEditing) {
            if let library = model.backgrounds, let images = model.imageLibrary {
                BackgroundOverrideSettingsView(
                    isPresented: $isEditing,
                    target: model,
                    scope: .project,
                    appWide: model.appWideBackgroundValue(),
                    importer: library.importer,
                    images: images
                )
                .id(model.takenBackgrounds)
            }
        }
    }
}

private struct FieldMessages: View {
    let error: String?
    let warning: String?
    let identifier: String

    var body: some View {
        if let error {
            Text(error)
                .font(.caption)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("\(identifier).error")
        } else if let warning {
            Text(warning)
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("\(identifier).warning")
        }
    }
}

/// A header label. It never gives way: only the text fields and the Server
/// popup shrink in a narrow window.
private struct HeaderLabel: View {
    let text: LocalizedStringKey

    init(_ text: LocalizedStringKey) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .fixedSize()
    }
}

/// One child at its ideal width, or at `cap` when that is wider. A
/// `maxWidth` frame would stretch a narrow child to the cap.
private struct CappedWidth: Layout {
    let cap: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let ideal = child.sizeThatFits(.unspecified)
        return CGSize(width: min(ideal.width, cap), height: ideal.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }

    func explicitAlignment(of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGFloat? {
        subviews.first.map { bounds.minY + $0.dimensions(in: ProposedViewSize(bounds.size))[guide] }
    }
}

/// A segmented control doesn't shrink, so Open on shows a long server name
/// shortened in the middle.
nonisolated func shortServerName(_ name: String) -> String {
    name.count <= 14 ? name : "\(name.prefix(7))\u{2026}\(name.suffix(6))"
}

/// The Server row: its second child, Open on, goes beside the first when both
/// fit at their ideal widths, else on a line of its own. The folder's text
/// doesn't change its ideal width, so Open on stays put while the user types.
/// Not `ViewThatFits`, which holds a copy of the controls for each choice: a
/// field being edited would lose focus whenever the choice changes.
private struct ServerRowLayout: Layout {
    let spacing: CGFloat
    let lineSpacing: CGFloat

    private struct Arrangement {
        var origins: [CGPoint] = []
        var proposals: [ProposedViewSize] = []
        var size = CGSize.zero
        var firstTextBaseline: CGFloat = 0
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(subviews, width: proposal.width).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let arrangement = arrange(subviews, width: proposal.width)
        for (index, subview) in subviews.enumerated() {
            let origin = arrangement.origins[index]
            subview.place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y), proposal: arrangement.proposals[index])
        }
    }

    func explicitAlignment(of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGFloat? {
        guard guide == .firstTextBaseline, !subviews.isEmpty else { return nil }
        return bounds.minY + arrange(subviews, width: proposal.width).firstTextBaseline
    }

    private func arrange(_ subviews: Subviews, width: CGFloat?) -> Arrangement {
        guard let first = subviews.first else { return Arrangement() }
        let whole = ProposedViewSize(width: width, height: nil)
        guard subviews.count > 1 else {
            let size = first.dimensions(in: whole)
            return Arrangement(
                origins: [.zero], proposals: [whole], size: CGSize(width: size.width, height: size.height),
                firstTextBaseline: size[.firstTextBaseline])
        }
        let second = subviews[1]
        let trailing = second.dimensions(in: .unspecified)
        let isBeside = width.map { first.sizeThatFits(.unspecified).width + spacing + trailing.width <= $0 } ?? true
        let firstProposal = isBeside ? ProposedViewSize(width: width.map { $0 - spacing - trailing.width }, height: nil) : whole
        let leading = first.dimensions(in: firstProposal)
        let leadingBaseline = leading[.firstTextBaseline]
        guard isBeside else {
            return Arrangement(
                origins: [.zero, CGPoint(x: 0, y: leading.height + lineSpacing)],
                proposals: [firstProposal, .unspecified],
                size: CGSize(width: max(leading.width, trailing.width), height: leading.height + lineSpacing + trailing.height),
                firstTextBaseline: leadingBaseline)
        }
        let trailingBaseline = trailing[.firstTextBaseline]
        let baseline = max(leadingBaseline, trailingBaseline)
        return Arrangement(
            origins: [
                CGPoint(x: 0, y: baseline - leadingBaseline),
                CGPoint(x: leading.width + spacing, y: baseline - trailingBaseline),
            ],
            proposals: [firstProposal, .unspecified],
            size: CGSize(
                width: leading.width + spacing + trailing.width,
                height: baseline + max(leading.height - leadingBaseline, trailing.height - trailingBaseline)),
            firstTextBaseline: baseline)
    }
}

struct ProjectHeaderFields: View {
    let model: ProjectEditorViewModel
    let validation: ProjectEditorValidation

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 4) {
            GridRow {
                HeaderLabel("Name")
                nameRow
            }
            messageRow {
                FieldMessages(error: validation.errors[.name], warning: nil, identifier: "project-editor.name")
            }
            GridRow {
                HeaderLabel("Folder")
                folderRow
            }
            messageRow {
                FieldMessages(error: validation.errors[.root], warning: validation.warnings[.root], identifier: "project-editor.root")
            }
            if model.showsRemoteRows {
                GridRow(alignment: .firstTextBaseline) {
                    HeaderLabel("Server")
                    ProjectServerRow(model: model)
                }
            }
            messageRow {
                if model.showsRemoteRows {
                    ProjectServerMessages(model: model, validation: validation)
                }
                FieldMessages(error: nil, warning: validation.warnings[.opensOn], identifier: "project-editor.opens-on")
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var nameRow: some View {
        HStack(spacing: 12) {
            TextField("Name", text: Binding(get: { model.draft?.name ?? "" }, set: { model.setName($0) }), prompt: Text("Project name"))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("project-editor.name")
            HStack(spacing: 6) {
                HeaderLabel("Color")
                ProjectColorSwatches(model: model)
                    .fixedSize()
            }
            HStack(spacing: 6) {
                HeaderLabel("Symbol")
                ProjectSymbolPicker(model: model)
                    .fixedSize()
            }
            Toggle(
                "Shared",
                isOn: Binding(get: { model.draft?.isShared ?? false }, set: { model.setShared($0) })
            )
            .toggleStyle(.checkbox)
            .fixedSize()
            .help(String(localized: "Shared Projects sync with iCloud", comment: "Project Editor and picker: help for the Shared checkbox"))
            .accessibilityIdentifier("project-editor.shared")
        }
    }

    private var folderRow: some View {
        HStack(spacing: 8) {
            TextField("Folder", text: Binding(get: { model.draft?.rootPath ?? "" }, set: { model.setRootPath($0) }), prompt: model.draft?.remote == nil ? Text("/path/to/folder") : Text("Optional", comment: "Project Editor: placeholder of the Folder field when the Project has a server"))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .font(.system(.body, design: .monospaced))
                .accessibilityIdentifier("project-editor.root")
            Button("Choose\u{2026}") { chooseRoot() }
                .fixedSize()
                .accessibilityIdentifier("project-editor.root.choose")
        }
    }

    /// Always in the grid, so a message that comes or goes doesn't rebuild
    /// the rows around it.
    private func messageRow(@ViewBuilder _ messages: () -> some View) -> some View {
        GridRow {
            Color.clear.frame(width: 0, height: 0)
            VStack(alignment: .leading, spacing: 4, content: messages)
                .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    private func chooseRoot() {
        ProjectEditorPanels.chooseRoot(for: model)
    }
}

/// The Server popup and, with a server chosen, its folder and Open on. Shown
/// only when the model's `showsRemoteRows` says so; every write is a user
/// action.
private struct ProjectServerRow: View {
    let model: ProjectEditorViewModel
    @Environment(\.openSettings) private var openSettings

    private var serverPin: Binding<String> {
        Binding(get: { model.draft?.remote?.serverKeyHash ?? "" }, set: { model.setRemoteServer(pin: $0.isEmpty ? nil : $0) })
    }

    private var chosenTitle: String {
        model.remoteServerChoices.first { $0.pin == serverPin.wrappedValue }?.title ?? ""
    }

    var body: some View {
        ServerRowLayout(spacing: 12, lineSpacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                popup
                if let name = model.remoteServerName {
                    folderControls(name)
                }
            }
            if let name = model.remoteServerName {
                opensOn(name)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var popup: some View {
        CappedWidth(cap: 170) {
            Picker("Server", selection: serverPin) {
                Text("None", comment: "Project Editor: Server popup entry for no server").tag("")
                ForEach(model.remoteServerChoices) { choice in
                    Text(choice.title).tag(choice.pin)
                }
            }
            .labelsHidden()
            .accessibilityIdentifier("project-editor.remote.server")
        }
        .help(chosenTitle)
    }

    @ViewBuilder
    private func folderControls(_ name: String) -> some View {
        if !model.remoteServerIsPaired {
            Button("Pair\u{2026}") { openSettings() }
                .fixedSize()
                .accessibilityIdentifier("project-editor.remote.pair")
        }
        TextField(
            String(localized: "Folder on \(name)", comment: "Project Editor: accessibility label of the Project's folder on its server; the argument is the server's name"),
            text: Binding(get: { model.draft?.remote?.rootPath ?? "" }, set: { model.setRemoteRoot($0) }),
            prompt: Text("~/Developer/Batty")
        )
        .labelsHidden()
        .textFieldStyle(.roundedBorder)
        .font(.system(.body, design: .monospaced))
        .frame(minWidth: 180, idealWidth: 180, maxWidth: .infinity)
        .accessibilityIdentifier("project-editor.remote.folder")
        let recent = model.recentRemoteFolderChoices
        if !recent.isEmpty {
            Menu {
                ForEach(recent, id: \.self) { folder in
                    Button(folder) { model.chooseRecentRemoteFolder(folder) }
                }
            } label: {
                Image(systemName: "clock")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help(String(localized: "Recent folders on \(name)", comment: "Project Editor: help for the recent remote folders menu; the argument is the server's name"))
            .accessibilityIdentifier("project-editor.remote.folder.recent")
        }
    }

    private func opensOn(_ name: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            HeaderLabel("Open on")
            Picker("Open on", selection: Binding(get: { model.draft?.opensOn ?? .thisMac }, set: { model.setOpensOn($0) })) {
                Text("This Mac", comment: "Project Editor: Open on choice").tag(ProjectOpensOn.thisMac)
                Text(shortServerName(name)).tag(ProjectOpensOn.remote)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()
            .help(name)
            .accessibilityValue(model.draft?.opensOn == .remote ? Text(name) : Text("This Mac", comment: "Project Editor: Open on choice"))
            .accessibilityIdentifier("project-editor.remote.opensOn")
        }
    }
}

private struct ProjectServerMessages: View {
    let model: ProjectEditorViewModel
    let validation: ProjectEditorValidation

    var body: some View {
        FieldMessages(error: validation.errors[.remoteServer], warning: validation.warnings[.remoteServer], identifier: "project-editor.remote.server")
        if let name = model.remoteServerName {
            FieldMessages(error: validation.errors[.remoteFolder], warning: nil, identifier: "project-editor.remote.folder")
            if model.draft?.opensOn == .remote {
                Text("Tabs open on \(name), and \u{2318}T makes new ones there.", comment: "Project Editor: caption when a Project opens on a server; the argument is its name")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.draft?.isShared == true {
                Text("Shared Projects work best opened on \(name): your other Macs then use the same folder and the same terminals.", comment: "Project Editor: caption for a Shared Project with a server; the argument is its name")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct ProjectColorSwatches: View {
    let model: ProjectEditorViewModel
    @FocusState private var isFocused: Bool

    private var selected: SessionColor { model.draft?.color ?? .blue }
    private var hasCustomColor: Bool { model.draft?.customColorHex != nil }

    private var panelColor: Binding<Color> {
        Binding(
            get: { ProjectAppearance.color(palette: selected, customHex: model.draft?.customColorHex) },
            set: { newValue in
                guard let rgb = NSColor(newValue).usingColorSpace(.sRGB) else { return }
                model.setCustomColor(hex: ProjectAppearance.hex(red: rgb.redComponent, green: rgb.greenComponent, blue: rgb.blueComponent))
            }
        )
    }

    var body: some View {
        HStack(spacing: 0) {
            ColorPicker("Custom color", selection: panelColor, supportsOpacity: false)
                .labelsHidden()
                .padding(.trailing, 6)
                .accessibilityIdentifier("project-editor.color.custom")
            ForEach(SessionColor.allCases, id: \.rawValue) { color in
                Button {
                    model.setColor(color)
                    isFocused = true
                } label: {
                    ZStack {
                        Circle().fill(color.color).frame(width: 18, height: 18)
                        if color == selected && !hasCustomColor {
                            Circle().strokeBorder(Color.primary, lineWidth: 2).frame(width: 24, height: 24)
                        }
                    }
                    .frame(width: 24, height: 26)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(color.displayName))
                .accessibilityAddTraits(color == selected && !hasCustomColor ? .isSelected : [])
                .accessibilityIdentifier("project-editor.color.\(String(describing: color))")
            }
        }
        .focusable()
        .focusEffectDisabled()
        .focused($isFocused)
        .onKeyPress(.leftArrow) { step(-1); return .handled }
        .onKeyPress(.rightArrow) { step(1); return .handled }
    }

    private func step(_ delta: Int) {
        let all = SessionColor.allCases
        guard let index = all.firstIndex(of: selected) else { return }
        let next = index + delta
        if all.indices.contains(next) { model.setColor(all[next]) }
    }
}

// MARK: - Layout strip and pane preview

private struct ProjectLayoutSection: View {
    let model: ProjectEditorViewModel
    @Binding var pendingPreset: PendingPresetChange?
    @Binding var pendingCopy: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Layout").fontWeight(.semibold)
                Spacer()
                Button("Copy from current Session") {
                    if model.copyFromCurrentSession() == .needsConfirmation { pendingCopy = true }
                }
                .disabled(model.isCopyingSession)
                .help(model.showsRemoteRows
                    ? String(localized: "Replace the layout, Pane kinds and Tabs with those of the selected Session. If no server is chosen and all its terminals are on one, fills it in. Pane sizes are not copied.", comment: "Project Editor: Copy from current Session help, with the Server row shown")
                    : String(localized: "Replace the layout, Pane kinds and Tabs with those of the selected Session. Pane sizes are not copied.", comment: "Project Editor: Copy from current Session help"))
                .accessibilityIdentifier("project-editor.copy-from-session")
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 68), spacing: 10)], alignment: .leading, spacing: 10) {
                ForEach(PaneLayout.allCases) { layout in
                    Button {
                        if case .needsConfirmation(let slots) = model.changePreset(to: layout) {
                            pendingPreset = PendingPresetChange(preset: layout, droppedSlots: slots, arrangement: model.takenArrangements)
                        }
                    } label: {
                        LayoutThumbnailView(
                            layout: layout,
                            isSelected: model.draft?.layout.preset == layout,
                            themeChrome: nil,
                            size: CGSize(width: 64, height: 44)
                        )
                    }
                    .buttonStyle(.plain)
                    .help(layout.name)
                    .accessibilityLabel(Text(layout.name))
                    .accessibilityAddTraits(model.draft?.layout.preset == layout ? .isSelected : [])
                    .accessibilityIdentifier("project-editor.layout.\(layout.rawValue)")
                }
                if let draft = model.draft, draft.layout.preset == nil {
                    LayoutThumbnailView(
                        panes: draft.layout.thumbnailPanes,
                        isSelected: true,
                        themeChrome: nil,
                        size: CGSize(width: 64, height: 44)
                    )
                    .help(String(localized: "Custom", comment: "Project Editor: a layout that is not one of the presets"))
                    .accessibilityLabel(Text("Custom"))
                    .accessibilityAddTraits(.isSelected)
                    .accessibilityIdentifier("project-editor.layout.custom")
                }
            }

            PanePreview(model: model)

            Text("Click a pane to set it up. Panes open at equal sizes; resize them freely afterwards.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

private struct PanePreview: View {
    let model: ProjectEditorViewModel
    @FocusState private var isFocused: Bool

    var body: some View {
        GeometryReader { geometry in
            let frames = model.slotFrames
            ZStack(alignment: .topLeading) {
                ForEach(Array(model.panes.enumerated()), id: \.offset) { slot, pane in
                    if frames.indices.contains(slot) {
                        let frame = frames[slot]
                        PaneCard(
                            slot: slot,
                            pane: pane,
                            kind: model.editorKind(of: pane),
                            tabs: model.tabSummaries(slot: slot),
                            isSelected: slot == model.selectedSlot
                        ) {
                            model.selectSlot(slot)
                            isFocused = true
                        }
                        .frame(
                            width: max(frame.width * geometry.size.width - 8, 0),
                            height: max(frame.height * geometry.size.height - 8, 0)
                        )
                        .offset(x: frame.minX * geometry.size.width + 4, y: frame.minY * geometry.size.height + 4)
                    }
                }
            }
        }
        .padding(6)
        .frame(minHeight: 220, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .textBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color(nsColor: .separatorColor)))
        .focusable()
        .focusEffectDisabled()
        .focused($isFocused)
        .onKeyPress(.leftArrow) { model.moveSelection(.left); return .handled }
        .onKeyPress(.rightArrow) { model.moveSelection(.right); return .handled }
        .onKeyPress(.upArrow) { model.moveSelection(.up); return .handled }
        .onKeyPress(.downArrow) { model.moveSelection(.down); return .handled }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("project-editor.preview")
    }
}

private struct KindBadge: View {
    let kind: PaneContentKind
    var compact = false

    var body: some View {
        Text(kind.projectEditorGlyph)
            .font(.system(size: compact ? 10 : 11, weight: .semibold, design: .monospaced))
            .foregroundStyle(Color.black.opacity(0.85))
            .padding(.horizontal, 4)
            .frame(minWidth: compact ? 22 : 24, minHeight: compact ? 18 : 20)
            .background(RoundedRectangle(cornerRadius: 5).fill(kind.projectEditorColor))
            .accessibilityHidden(true)
    }
}

private struct PaneCard: View {
    let slot: Int
    let pane: ProjectPane
    /// `pane.kind`, or `.unavailable` for a stored kind this build doesn't offer.
    let kind: PaneContentKind
    let tabs: [ProjectEditorTabSummary]
    let isSelected: Bool
    let onSelect: () -> Void

    private var storedKindName: String? {
        if let stored = pane.unrecognized?.kind, !stored.isEmpty { return stored }
        return kind != pane.kind ? pane.kind.rawValue : nil
    }

    private var title: String {
        guard let stored = storedKindName else { return kind.displayName }
        return String(localized: "\(kind.displayName) (\(stored))", comment: "Project Editor: Pane card title for a stored view kind this Batty doesn't know; the argument is the stored kind")
    }

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    KindBadge(kind: kind)
                    Text(title).fontWeight(.semibold).lineLimit(1)
                    Spacer(minLength: 4)
                    Text("Pane \(slot + 1)").font(.caption).foregroundStyle(.secondary)
                }
                switch kind {
                case .terminal:
                    HStack(spacing: 4) {
                        ForEach(Array(tabs.enumerated()), id: \.offset) { index, tab in
                            Text(tab.title)
                                .font(.caption)
                                .lineLimit(1)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(RoundedRectangle(cornerRadius: 5).fill(index == 0 ? Color.primary.opacity(0.12) : Color.clear))
                                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(index == 0 ? Color.clear : Color(nsColor: .separatorColor)))
                        }
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(tabs.enumerated()), id: \.offset) { _, tab in
                            (Text(tab.title).foregroundStyle(.secondary) + Text(" ") + Text(tab.line))
                                .font(.system(size: 11.5, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                case .gitStatus:
                    let relative = pane.repositoryPath.map { $0 == "." ? "" : $0 } ?? ""
                    Text(String(localized: "Repository: root/\(relative)", comment: "Project Editor: Git Status Pane card; the argument is the relative folder"))
                        .foregroundStyle(.secondary)
                case .processStatus, .systemMetrics, .lmStudioDashboard, .logs, .unavailable:
                    Text(kind.projectEditorBlurb).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: isSelected ? .controlBackgroundColor : .windowBackgroundColor)))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(isSelected ? Color.accentColor : Color(nsColor: .separatorColor), lineWidth: isSelected ? 2 : 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Pane \(slot + 1): \(title)"))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("project-editor.pane.\(slot + 1)")
    }
}

// MARK: - Inspector

private struct PaneInspector: View {
    let model: ProjectEditorViewModel
    let validation: ProjectEditorValidation

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Pane \(model.selectedSlot + 1)").fontWeight(.semibold)
                    Spacer()
                    Text(model.selectedPosition).font(.caption).foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("Shows").font(.caption).foregroundStyle(.secondary)
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)], spacing: 6) {
                        ForEach(PaneContentKind.projectSlotKinds(flags: model.featureFlags), id: \.self) { kind in
                            KindButton(kind: kind, isSelected: model.selectedPane?.kind == kind) {
                                model.setKind(kind)
                            }
                        }
                    }
                }

                if let pane = model.selectedPane {
                    let kind = model.editorKind(of: pane)
                    switch kind {
                    case .terminal:
                        if model.showsBackground {
                            PaneBackgroundRow(model: model, validation: validation, slot: model.selectedSlot)
                                // Ends the sheet when the slot may hold another Pane.
                                .id(model.takenArrangements)
                        }
                        TabsEditor(model: model, validation: validation, pane: pane)
                    case .gitStatus:
                        let arrangement = model.takenArrangements
                        RelativeFolderField(
                            title: String(localized: "Repository folder", comment: "Project Editor: Git Status Pane setting"),
                            placeholder: ".",
                            text: Binding(get: { model.selectedPane?.repositoryPath ?? "" }, set: { path in model.editPane(in: arrangement) { model.setRepositoryPath(path) } }),
                            error: validation.errors[.repository(slot: model.selectedSlot)],
                            warning: validation.warnings[.repository(slot: model.selectedSlot)],
                            identifier: "project-editor.repository",
                            canChoose: model.hasLocalFolder,
                            choose: { chooseFolder(tab: nil) }
                        )
                        .id(arrangement)
                    case .logs:
                        LogsPaneSettings(model: model, validation: validation, pane: pane, arrangement: model.takenArrangements)
                            .id(model.takenArrangements)
                    case .processStatus, .systemMetrics, .lmStudioDashboard:
                        Text("\(kind.projectEditorBlurb) Nothing to set up for this view.")
                            .foregroundStyle(.secondary)
                    case .unavailable:
                        Text(String(localized: "\(kind.projectEditorBlurb) Choose another view above to replace it.", comment: "Project Editor: inspector for a stored view kind this Batty doesn't know"))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .accessibilityIdentifier("project-editor.inspector")
    }

    private func chooseFolder(tab: Int?) {
        ProjectEditorPanels.chooseFolder(for: model, tab: tab)
    }
}

private struct KindButton: View {
    let kind: PaneContentKind
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                KindBadge(kind: kind, compact: true)
                Text(kind.displayName)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color(nsColor: isSelected ? .selectedControlColor : .windowBackgroundColor).opacity(isSelected ? 0.25 : 1)))
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(isSelected ? Color.accentColor : Color(nsColor: .separatorColor), lineWidth: isSelected ? 2 : 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(kind.displayName))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("project-editor.kind.\(kind.projectEditorIdentifier)")
    }
}

private struct LogsPaneSettings: View {
    let model: ProjectEditorViewModel
    let validation: ProjectEditorValidation
    let pane: ProjectPane
    let arrangement: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(String(localized: "Predicate", comment: "Project Editor: Logs Pane setting")).font(.caption).foregroundStyle(.secondary)
            TextField(
                String(localized: "Predicate", comment: "Project Editor: Logs Pane setting"),
                text: Binding(get: { model.selectedPane?.logPredicate ?? "" }, set: { text in model.editPane(in: arrangement) { model.setLogPredicate(text) } }),
                prompt: Text(verbatim: "subsystem == \"com.example\"")
            )
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .font(.system(.body, design: .monospaced))
            .accessibilityIdentifier("project-editor.log-predicate")
            if let warning = validation.warnings[.logPredicate(slot: model.selectedSlot)] {
                Text(warning).font(.caption).foregroundStyle(.orange)
            }
            Picker(
                String(localized: "Level", comment: "Project Editor: Logs Pane setting"),
                selection: Binding(
                    get: { pane.logLevel.flatMap(LogsQueryLevel.init(rawValue:)) ?? .default },
                    set: { level in model.editPane(in: arrangement) { model.setLogLevel(level) } }
                )
            ) {
                ForEach(LogsQueryLevel.allCases, id: \.self) { level in
                    Text(level.displayName).tag(level)
                }
            }
            .fixedSize()
            .accessibilityIdentifier("project-editor.log-level")
        }
    }
}

private struct RelativeFolderField: View {
    let title: String
    let placeholder: String
    @Binding var text: String
    let error: String?
    let warning: String?
    let identifier: String
    /// The panel can only show a folder on this Mac.
    let canChoose: Bool
    let choose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                HStack(spacing: 0) {
                    Text("root/")
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .padding(.leading, 6)
                    TextField(title, text: $text, prompt: Text(placeholder))
                        .labelsHidden()
                        .textFieldStyle(.plain)
                        .font(.system(.body, design: .monospaced))
                        .padding(.horizontal, 4)
                        .accessibilityIdentifier(identifier)
                }
                .frame(minHeight: 24)
                .background(RoundedRectangle(cornerRadius: 5).fill(Color(nsColor: .textBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(error == nil ? Color(nsColor: .separatorColor) : Color.red))
                Button(action: choose) {
                    Image(systemName: "folder")
                }
                .disabled(!canChoose)
                .help(String(localized: "Choose a folder inside the root", comment: "Project Editor: folder chooser tooltip"))
                .accessibilityLabel(Text("Choose folder"))
                .accessibilityIdentifier("\(identifier).choose")
            }
            FieldMessages(error: error, warning: warning, identifier: identifier)
        }
    }
}

/// The selected Terminal Pane's background, edited like the Sidebar's Pane
/// gear: a change replaces the Tabs' own values in this Pane.
private struct PaneBackgroundRow: View {
    let model: ProjectEditorViewModel
    let validation: ProjectEditorValidation
    let slot: Int

    @State private var isEditing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text("Background").font(.caption).foregroundStyle(.secondary)
                Text(model.paneBackgroundSummary(slot: slot))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .accessibilityIdentifier("project-editor.pane.background.summary")
                Spacer()
                Button("Edit\u{2026}") { isEditing = true }
                    .accessibilityIdentifier("project-editor.pane.background.edit")
            }
            FieldMessages(
                error: nil,
                warning: validation.warnings[.paneBackground(slot: slot)],
                identifier: "project-editor.pane.background"
            )
        }
        .sheet(isPresented: $isEditing) {
            if let library = model.backgrounds, let images = model.imageLibrary {
                BackgroundOverrideSettingsView(
                    isPresented: $isEditing,
                    target: model.projectPaneBackgroundTarget(slot: slot),
                    scope: model.projectPaneBackgroundScope(),
                    appWide: model.appWideBackgroundValue(),
                    importer: library.importer,
                    images: images
                )
                .id(model.takenBackgrounds)
            }
        }
    }
}

private struct TabsEditor: View {
    let model: ProjectEditorViewModel
    let validation: ProjectEditorValidation
    let pane: ProjectPane

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Tabs").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("+ Add Tab") { model.addTab() }
                    .controlSize(.small)
                    .accessibilityIdentifier("project-editor.add-tab")
            }
            ForEach(Array(model.selectedTabIDs.enumerated()), id: \.element) { index, id in
                TabCard(model: model, validation: validation, id: id, index: index, canRemove: pane.tabs.count > 1)
            }
            Text("Each command is typed into its Tab's shell once the shell is ready. When it exits, the Tab stays open at the prompt.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct TabCard: View {
    let model: ProjectEditorViewModel
    let validation: ProjectEditorValidation
    let id: UUID
    let index: Int
    let canRemove: Bool

    @State private var isEditingBackground = false

    private var slot: Int { model.selectedSlot }
    private var number: Int { index + 1 }
    private var tab: ProjectTab? {
        guard let pane = model.selectedPane, pane.tabs.indices.contains(index) else { return nil }
        return pane.tabs[index]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("\(number)").font(.caption).foregroundStyle(.secondary).frame(width: 14)
                TextField("Tab title", text: Binding(get: { tab?.title ?? "" }, set: { text in model.editTab(id) { model.setTabTitle($0, text) } }), prompt: Text("Tab title (optional)"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .fontWeight(.semibold)
                    .accessibilityIdentifier("project-editor.tab.\(number).title")
                if canRemove {
                    Button {
                        model.editTab(id) { model.removeTab(at: $0) }
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .accessibilityLabel(Text("Remove tab"))
                    .accessibilityIdentifier("project-editor.tab.\(number).remove")
                }
            }
            RelativeFolderField(
                title: String(localized: "Working directory", comment: "Project Editor: Tab setting"),
                placeholder: ".",
                text: Binding(get: { tab?.workingDirectory ?? "" }, set: { text in model.editTab(id) { model.setTabDirectory($0, text) } }),
                error: validation.errors[.tabDirectory(slot: slot, tab: index)],
                warning: validation.warnings[.tabDirectory(slot: slot, tab: index)],
                identifier: "project-editor.tab.\(number).directory",
                canChoose: model.hasLocalFolder,
                choose: { chooseFolder() }
            )
            VStack(alignment: .leading, spacing: 4) {
                Text("Startup command").font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 0) {
                    Text("$")
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(Color.accentColor)
                        .padding(.leading, 8)
                    TextField(
                        "Startup command",
                        text: Binding(get: { tab?.startupCommand ?? "" }, set: { text in model.editTab(id) { model.setTabCommand($0, text) } }),
                        prompt: Text("none \u{2014} just a shell")
                    )
                    .labelsHidden()
                    .textFieldStyle(.plain)
                    .font(.system(.body, design: .monospaced))
                    .padding(.horizontal, 4)
                    .accessibilityIdentifier("project-editor.tab.\(number).command")
                }
                .frame(minHeight: 24)
                .background(RoundedRectangle(cornerRadius: 5).fill(Color(nsColor: .textBackgroundColor)))
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .strokeBorder(validation.errors[.tabCommand(slot: slot, tab: index)] == nil ? Color(nsColor: .separatorColor) : Color.red)
                )
                FieldMessages(
                    error: validation.errors[.tabCommand(slot: slot, tab: index)],
                    warning: nil,
                    identifier: "project-editor.tab.\(number).command"
                )
            }
            if model.showsBackground {
                backgroundRow
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .windowBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: .separatorColor)))
    }

    private func chooseFolder() {
        model.editTab(id) { ProjectEditorPanels.chooseFolder(for: model, tab: $0) }
    }

    private var backgroundRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text("Background").font(.caption).foregroundStyle(.secondary)
                Text(model.tabBackgroundSummary(slot: slot, index: index))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .accessibilityIdentifier("project-editor.tab.\(number).background.summary")
                Spacer()
                Button("Edit\u{2026}") { isEditingBackground = true }
                    .accessibilityIdentifier("project-editor.tab.\(number).background.edit")
            }
            FieldMessages(
                error: nil,
                warning: validation.warnings[.tabBackground(slot: slot, tab: index)],
                identifier: "project-editor.tab.\(number).background"
            )
        }
        .sheet(isPresented: $isEditingBackground) {
            if let library = model.backgrounds, let images = model.imageLibrary, model.selectedTabIDs.contains(id) {
                BackgroundOverrideSettingsView(
                    isPresented: $isEditingBackground,
                    target: model.projectTabBackgroundTarget(slot: slot, tabID: id),
                    scope: model.projectTabBackgroundScope(slot: slot),
                    appWide: model.appWideBackgroundValue(),
                    importer: library.importer,
                    images: images
                )
                .id(model.takenBackgrounds)
            }
        }
    }
}

// MARK: - Footer

private struct ProjectEditorFooter: View {
    let model: ProjectEditorViewModel
    let validation: ProjectEditorValidation

    var body: some View {
        DialogButtonRow(
            confirm: DialogButton(
                "Save",
                identifier: "project-editor.save",
                isEnabled: model.canSave(validation)
            ) { model.save() },
            cancel: nil,
            alternative: DialogButton(
                "Revert",
                identifier: "project-editor.revert",
                isEnabled: model.canRevert
            ) { model.revert() },
            style: .bar
        ) {
            Button("Open") { model.openSelected() }
                .disabled(!model.canOpen)
                .accessibilityIdentifier("project-editor.open")
            if let error = model.saveError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(2)
                    .accessibilityIdentifier("project-editor.save-error")
            }
        }
        .background(saveShortcut)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    /// Command-S has to be a key equivalent of a button in this window;
    /// `onKeyPress` would be too late for a Command chord.
    private var saveShortcut: some View {
        Button("Save") { model.save() }
            .keyboardShortcut("s", modifiers: .command)
            .disabled(!model.canSave(validation))
            .frame(width: 0, height: 0)
            .opacity(0)
            .accessibilityHidden(true)
    }
}
