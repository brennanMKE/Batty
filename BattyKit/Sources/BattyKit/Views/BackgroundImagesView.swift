// BackgroundImagesView.swift

import SwiftUI
import UniformTypeIdentifiers

/// The Background Images picker: the sheet a background control or
/// Pane > Background Images… opens over whatever asked. A single click
/// applies an image and keeps the picker open; a double click or Return
/// applies and closes; Escape or Done closes and keeps it. It also adds and
/// removes library images. Nothing in `body` writes observed state: the
/// model's writes start from `.task`, a button or the file importer's result,
/// and each cell's picture is its own `@State`.
struct BackgroundImagesView: View {
    typealias Tab = BackgroundPickerOpening.Tab

    let model: BackgroundImagesModel
    let current: String?
    let onPick: (String) -> Void
    let onClose: () -> Void

    /// Both nil until the sheet appears, so neither tab is built before the
    /// opening tab is decided.
    @State private var opening: BackgroundPickerOpening?
    @State private var tab: Tab?
    @State private var scrollOnce = PickerScrollOnce()
    @State private var gridColumns = PickerGridColumns()
    /// Read only by the cells and the Remove button, so a click doesn't
    /// re-evaluate the grid.
    @State private var selection = GridSelection<String>()
    @State private var isAdding = false
    @State private var removal: BackgroundImagesModel.RemovalPlan?
    @FocusState private var gridFocused: Bool
    /// Written only by a click, Return or Add, never read in `body`.
    @State private var pickTask: Task<Void, Never>?

    private static let minimumCellWidth: CGFloat = 170
    private static let spacing: CGFloat = 16

    private var currentDigest: String? {
        current.flatMap(TerminalBackgroundImageImporter.digest(ofPath:))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Choose an Image")
                    .font(.headline)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            Divider()
            Picker("", selection: tabBinding) {
                Text("My Images").tag(Tab.myImages)
                Text("Background Sets").tag(Tab.backgroundSets)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .padding(.vertical, 8)
            .accessibilityIdentifier("background-images.tab")
            Divider()
            switch tab {
            case .myImages:
                ScrollViewReader { proxy in
                    content(proxy)
                        // `entries` is written only after the scan's `await`,
                        // so this flip is an event, never layout. On the first
                        // open of a launch it builds the grid in the same pass,
                        // so the grid's own first size does the scroll instead.
                        .onChange(of: currentEntryShown) { scrollToCurrent(proxy) }
                        // The keyboard target sits outside the GeometryReader,
                        // full size, so it exists before the grid is laid out.
                        .focusable()
                        .focusEffectDisabled()
                        .focused($gridFocused)
                        // Inserting My Images always follows an event: a
                        // segment click, or the sheet opening on this tab.
                        .onAppear { gridFocused = true }
                        .onKeyPress(.leftArrow) { move(.left, columns: gridColumns.count); return .handled }
                        .onKeyPress(.rightArrow) { move(.right, columns: gridColumns.count); return .handled }
                        .onKeyPress(.upArrow) { move(.up, columns: gridColumns.count); return .handled }
                        .onKeyPress(.downArrow) { move(.down, columns: gridColumns.count); return .handled }
                        .onKeyPress(.return) { activateSelection(); return .handled }
                        .onKeyPress(keys: [.delete, .deleteForward]) { _ in
                            requestRemovalOfSelection()
                            return .handled
                        }
                        // In the picker sheet the Delete key reached no
                        // `onKeyPress` in the VM; the delete command is what
                        // AppKit sends it as.
                        .onDeleteCommand(perform: requestRemovalOfSelection)
                }
            case .backgroundSets:
                BackgroundSetsView(model: model, current: opening?.hostedKey, onPick: onPick, onClose: onClose)
            case nil:
                Color.clear
            }
            Divider()
            bottomBar
        }
        .frame(minWidth: 620, idealWidth: 620, minHeight: 460, idealHeight: 460)
        .background(BackgroundImagesScrollMonitorAttachment())
        .takesTypeAhead(when: gridFocused || tab == .backgroundSets, inField: false)
        .task { await model.refresh() }
        // Touches no observed state: the generation is observation-ignored and
        // a cancelled fetch clears its cell from its own task.
        .onDisappear { model.hosted.supersedePicks() }
        .defaultFocus($gridFocused, true, priority: .userInitiated)
        // The sheet is presented by a button or menu action, so these writes
        // are event-origin.
        .onAppear {
            if opening == nil {
                let decided = model.opening(forCurrent: current)
                opening = decided
                tab = decided.tab
                BackgroundImagesDiagnostics.shared.tab = Self.diagnosticsName(decided.tab)
            }
        }
        .confirmationDialog(
            removal.map(Self.dialogTitle) ?? "",
            isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
            presenting: removal
        ) { plan in
            if plan.refusal == nil {
                Button("Remove", role: .destructive) {
                    Task { await model.remove(plan.entry) }
                }
                .accessibilityIdentifier("background-images.confirm-remove")
                Button("Cancel", role: .cancel) {}
            } else {
                Button("OK", role: .cancel) {}
            }
        } message: { plan in
            Text(Self.dialogMessage(plan))
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("background-images.picker.root")
    }

    @ViewBuilder
    private func content(_ proxy: ScrollViewProxy) -> some View {
        if model.entries.isEmpty {
            VStack(spacing: 8) {
                Spacer()
                if model.isScanning {
                    ProgressView()
                } else {
                    Text("No background images yet.")
                        .foregroundStyle(.secondary)
                    Button("Add from File…") { isAdding = true }
                        .accessibilityIdentifier("background-images.empty-add")
                }
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("background-images.empty")
        } else {
            // Read here rather than stored: the width only computes a local
            // for this pass, so a resize writes nothing observed.
            GeometryReader { geometry in
                grid(columns: Self.columns(forWidth: geometry.size.width), proxy: proxy)
            }
            // Only key commands read the count, so it goes to unobserved storage.
            .onGeometryChange(for: Int.self, of: { Self.columns(forWidth: $0.size.width) }) { _, new in
                gridColumns.count = new
            }
        }
    }

    private func grid(columns: Int, proxy: ScrollViewProxy) -> some View {
        ScrollView {
            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: Self.spacing, alignment: .top), count: columns),
                spacing: Self.spacing
            ) {
                ForEach(model.entries) { entry in
                    BackgroundImageCell(
                        entry: entry,
                        model: model,
                        selection: selection,
                        isCurrent: entry.digest == currentDigest
                    )
                    .contentShape(Rectangle())
                    .onTapGesture { click(entry, clickCount: BackgroundPickerClick.currentClickCount()) }
                    .accessibilityAction { click(entry, clickCount: 1) }
                    .contextMenu {
                        Button("Remove…") { requestRemoval(of: entry) }
                    }
                }
            }
            .padding(Self.spacing)
        }
        // A scroll issued before the grid has a size lands nowhere, so its
        // first real size is the earliest chance, whether that is at open or
        // after the first scan. Writes only the unobserved guard; `scrollTo`
        // moves the clip origin, touching no constraints or responders.
        .onGeometryChange(for: Bool.self, of: { $0.size.height > 0 }) { _, sized in
            scrollOnce.viewportSized = sized
            if sized { scrollToCurrent(proxy) }
        }
    }

    /// Switching to My Images inserts its content, whose `onAppear` focuses it.
    private var tabBinding: Binding<Tab> {
        Binding(
            get: { tab ?? .backgroundSets },
            set: { newValue in
                guard newValue != tab else { return }
                tab = newValue
                BackgroundImagesDiagnostics.shared.tab = Self.diagnosticsName(newValue)
            }
        )
    }

    nonisolated static func columns(forWidth width: CGFloat) -> Int {
        max(1, Int((width - spacing) / (minimumCellWidth + spacing)))
    }

    private static func diagnosticsName(_ tab: Tab) -> String {
        tab == .myImages ? "My Images" : "Background Sets"
    }

    private func scrollToCurrent(_ proxy: ScrollViewProxy) {
        guard currentEntryShown, scrollOnce.pending, scrollOnce.viewportSized,
              let digest = opening?.libraryDigest else { return }
        scrollOnce.pending = false
        BackgroundImagesDiagnostics.shared.record("scroll to current")
        proxy.scrollTo(digest, anchor: .center)
    }

    private var currentEntryShown: Bool {
        guard let digest = opening?.libraryDigest else { return false }
        return model.entries.contains { $0.digest == digest }
    }

    private var bottomBar: some View {
        DialogButtonRow(
            confirm: nil,
            // Done, not Cancel: a click has already applied its image.
            cancel: DialogButton("Done", identifier: "background-images.picker.done") {
                model.hosted.supersedePicks()
                onClose()
            },
            style: .bar
        ) {
            if tab == .myImages {
                HStack(spacing: 12) {
                    myImagesButtons
                    Spacer(minLength: 0)
                    Text(total)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("background-images.total")
                }
                .layoutPriority(1)
            }
        }
    }

    @ViewBuilder
    private var myImagesButtons: some View {
        // On this one button, with the file panel's result handled here: a
        // modifier on a multi-view container can apply to each member, which
        // would attach one importer per row.
        Button("Add from File…") { isAdding = true }
            .accessibilityIdentifier("background-images.add")
            .fileImporter(isPresented: $isAdding, allowedContentTypes: [.png, .jpeg]) { result in
                switch result {
                case .success(let url): add(url)
                case .failure: model.reportFileError()
                }
            }
        RemoveSelectionButton(model: model, selection: selection) { requestRemovalOfSelection() }
        if let message = model.message {
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .accessibilityIdentifier("background-images.message")
        }
    }

    private var total: String {
        let size = ByteCountFormatter.string(fromByteCount: model.totalBytes, countStyle: .file)
        return model.entries.count == 1
            ? String(localized: "1 image, \(size)", comment: "Background Images: the footer total")
            : String(localized: "\(model.entries.count) images, \(size)", comment: "Background Images: the footer total")
    }

    private var selectedEntry: BackgroundImageEntry? {
        model.entries.first { $0.digest == selection.id }
    }

    private func move(_ direction: ProjectPickerDirection, columns: Int) {
        let digests = model.entries.map(\.digest)
        guard !digests.isEmpty else { return }
        let cursor = ProjectPickerGridCursor(sections: [.init(columns: columns, count: digests.count)])
        let start = selection.id.flatMap(digests.firstIndex(of:))
            ?? currentDigest.flatMap(digests.firstIndex(of:))
        selection.select(digests[start.map { cursor.moved(from: $0, direction) } ?? 0])
    }

    private func click(_ entry: BackgroundImageEntry, clickCount: Int) {
        selection.select(entry.digest)
        gridFocused = true
        pick(entry, closing: clickCount >= 2)
    }

    private func activateSelection() {
        guard let entry = selectedEntry else { return }
        pick(entry, closing: true)
    }

    /// Asks the thumbnailer rather than the cell, whose picture may still be
    /// loading: a cell that turns out usable is picked once the check finishes,
    /// and one the check rejects, as "Can't be used" shows, never is.
    /// A newer pick cancels an older one still checking, so the last click wins.
    private func pick(_ entry: BackgroundImageEntry, closing: Bool) {
        pickTask?.cancel()
        model.hosted.supersedePicks()
        let thumbnailer = model.thumbnailer
        let onPick = onPick
        let onClose = onClose
        pickTask = Task {
            guard await thumbnailer.thumbnail(for: entry).state == .usable, !Task.isCancelled else { return }
            onPick(entry.path)
            if closing { onClose() }
        }
    }

    private func add(_ url: URL) {
        pickTask?.cancel()
        model.hosted.supersedePicks()
        Task {
            guard let entry = await model.add(from: url) else { return }
            selection.select(entry.digest)
            onPick(entry.path)
        }
    }

    private func requestRemovalOfSelection() {
        guard let entry = selectedEntry else { return }
        requestRemoval(of: entry)
    }

    private func requestRemoval(of entry: BackgroundImageEntry) {
        removal = model.prepareRemoval(entry)
    }

    private static func dialogTitle(_ plan: BackgroundImagesModel.RemovalPlan) -> String {
        plan.refusal == nil
            ? String(localized: "Remove \(plan.entry.name)?", comment: "Background Images: the Remove confirmation's title")
            : String(localized: "\(plan.entry.name) can't be removed", comment: "Background Images: the title when Remove is refused")
    }

    private static func dialogMessage(_ plan: BackgroundImagesModel.RemovalPlan) -> String {
        if let refusal = plan.refusal { return refusal }
        guard !plan.uses.isEmpty else {
            return String(localized: "It isn't in use on this Mac.", comment: "Background Images: the Remove confirmation for an unused image")
        }
        let list = plan.uses.map(\.localizedDescription).joined(separator: "\n")
        let message = String(localized: "These will have no image:\n\(list)", comment: "Background Images: the Remove confirmation; the argument lists the image's uses, one per line")
        guard plan.keepsOnOtherMacs else { return message }
        let warning = String(localized: "Your other Macs keep this image. It comes back here if another Mac changes that Project.", comment: "Background Images: the Remove confirmation when a Shared Project uses the image")
        return message + "\n\n" + warning
    }
}

/// Reads the selection, so a click re-renders only this button and the two cells.
private struct RemoveSelectionButton: View {
    let model: BackgroundImagesModel
    let selection: GridSelection<String>
    let action: () -> Void

    var body: some View {
        Button("Remove…", action: action)
            .disabled(!model.entries.contains { $0.digest == selection.id })
            .accessibilityIdentifier("background-images.remove")
    }
}

/// Reads its uses, shared status and highlight itself, so a change to one of
/// them re-renders the cells and not the grid.
private struct BackgroundImageCell: View {
    let entry: BackgroundImageEntry
    let model: BackgroundImagesModel
    let selection: GridSelection<String>
    let isCurrent: Bool

    @State private var thumbnail: BackgroundImageThumbnail?

    private var uses: [BackgroundImageUse] { model.uses[entry.digest] ?? [] }
    private var sharedStatus: SharedImageStatus? { model.sharedStatus(forDigest: entry.digest) }
    private var isHighlighted: Bool { isCurrent || selection.id == entry.digest }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            picture
                .frame(maxWidth: .infinity)
                .frame(height: 110)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.1)))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .activeOutline(isHighlighted, cornerRadius: 6)
            Text(entry.name)
                .font(.callout)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(ByteCountFormatter.string(fromByteCount: entry.sizeInBytes, countStyle: .file))
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("background-images.cell.\(entry.name).size")
            Text(usesLine)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .accessibilityIdentifier("background-images.cell.\(entry.name).uses")
            if let sharedStatus {
                Text(sharedStatus == .inICloudDrive
                    ? String(localized: "In iCloud Drive for a Shared Project", comment: "Background Images: this image's copy is in iCloud Drive")
                    : String(localized: "Waiting to upload", comment: "Background Images: this Shared Project image hasn't reached iCloud Drive yet"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .accessibilityIdentifier("background-images.cell.\(entry.name).shared")
            }
        }
        .task(id: entry.digest) {
            thumbnail = await model.thumbnailer.thumbnail(for: entry)
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(isHighlighted ? .isSelected : [])
        .accessibilityIdentifier("background-images.cell.\(entry.name)")
    }

    @ViewBuilder
    private var picture: some View {
        if let image = thumbnail?.image {
            Image(decorative: image, scale: 1)
                .resizable()
                .aspectRatio(contentMode: .fit)
        } else if thumbnail == nil {
            ProgressView().controlSize(.small)
        } else {
            VStack(spacing: 4) {
                Image(systemName: "exclamationmark.triangle")
                Text("Can't be used")
                    .font(.caption)
            }
            .foregroundStyle(.secondary)
        }
    }

    private var usesLine: String {
        uses.isEmpty
            ? String(localized: "Not in use", comment: "Background Images: an image nothing on this Mac uses")
            : uses.map(\.localizedDescription).joined(separator: ", ")
    }
}
