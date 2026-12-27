// ProjectPickerView.swift

import AppKit
import BattyXPCCore
import SwiftUI

/// The Open Project sheet. It only reports what the person chose; the host
/// dismisses the sheet first and then acts, so the startup-command trust
/// sheet can present from the same view.
struct ProjectPickerView: View {
    static let windowIdentifier = "project-picker"

    let projects: () -> [Project]
    let openProjectIDs: () -> Set<UUID>
    let onAction: (ProjectPickerAction) -> Void
    /// The Shared checkbox writes at once and leaves the sheet up, so it does
    /// not go through `onAction`, which dismisses first.
    let onSetShared: (UUID, Bool) -> Void
    let syncError: () -> String?
    let unreadableFilePath: () -> String?
    let onCancel: () -> Void
    /// The paired servers and what runs there, by their last answers.
    let servers: () -> [ProjectPickerServer]
    /// Asks them for as long as the sheet is up.
    let refreshServers: () async -> Void
    /// Sign In…; the sheet stays up.
    let onSignIn: (_ pin: String) -> Void

    @State private var base: ProjectPickerModel
    @State private var roots: ProjectPickerRoots
    @FocusState private var filterFocused: Bool

    /// `projects` and `openProjectIDs` are read on every render, so the cards
    /// and OPEN badges follow edits made elsewhere while the sheet is up.
    init(
        projects: @escaping () -> [Project],
        openProjectIDs: @escaping () -> Set<UUID>,
        homeDirectory: String = NSHomeDirectory(),
        flags: FeatureFlags,
        folders: LocalFolders,
        remoteServers: [RemoteServerRef]? = nil,
        localServerKeyHashes: Set<String> = [],
        offersOnServer: Bool = false,
        onServerMode: Bool = false,
        onAction: @escaping (ProjectPickerAction) -> Void,
        onSetShared: @escaping (UUID, Bool) -> Void,
        syncError: @escaping () -> String? = { nil },
        unreadableFilePath: @escaping () -> String? = { nil },
        onCancel: @escaping () -> Void,
        servers: @escaping () -> [ProjectPickerServer] = { [] },
        refreshServers: @escaping () async -> Void = {},
        onSignIn: @escaping (String) -> Void = { _ in }
    ) {
        let base = ProjectPickerModel(
            projects: projects(), openProjectIDs: openProjectIDs(), homeDirectory: homeDirectory, flags: flags,
            remoteServers: remoteServers, localServerKeyHashes: localServerKeyHashes,
            offersOnServer: offersOnServer, onServerMode: onServerMode, servers: servers())
        _base = State(initialValue: base)
        _roots = State(initialValue: ProjectPickerRoots(base.rootsOnThisMac, folders: folders))
        self.projects = projects
        self.openProjectIDs = openProjectIDs
        self.onAction = onAction
        self.onSetShared = onSetShared
        self.syncError = syncError
        self.unreadableFilePath = unreadableFilePath
        self.onCancel = onCancel
        self.servers = servers
        self.refreshServers = refreshServers
        self.onSignIn = onSignIn
    }

    private var model: ProjectPickerModel {
        get { base.refreshed(projects: projects(), openProjectIDs: openProjectIDs(), syncError: syncError(), unreadableFilePath: unreadableFilePath(), missingRoots: roots.missing, servers: servers()) }
        nonmutating set { base = newValue }
    }

    var body: some View {
        let current = model
        VStack(spacing: 0) {
            HStack {
                Text(current.title).font(.headline)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            filterField

            Divider()

            let sections = current.runSections
            if let empty = current.emptyState, sections.isEmpty {
                emptyState(empty)
            } else {
                let tiers = current.tiers
                self.tiers(current, tiers: tiers, sections: sections)
                if !tiers.openNow.isEmpty {
                    openNowStrip(tiers.openNow, selectedID: current.selectedID)
                }
            }

            if let message = current.syncError {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .accessibilityIdentifier("project-picker.sync-error")
            }

            footer
        }
        .frame(width: 860, height: 600)
        .background(.regularMaterial)
        .background(ProjectPickerWindowTag())
        .background(shortcutButtons)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("project-picker.root")
        .takesTypeAhead()
        .onAppear {
            filterFocused = true
        }
        .task(id: current.rootsOnThisMac) { await roots.ask(for: current.rootsOnThisMac) }
        .task { await refreshServers() }
        // A server's answer, a change to the Projects, or the user moves it, never
        // the layout. What the user selects is settled already.
        .onChange(of: current.selection) {
            if !model.isSettled { model = model.settled() }
        }
    }

    private var filterField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(
                "Filter Projects",
                text: Binding(get: { model.query }, set: { model.setQuery($0) })
            )
            .textFieldStyle(.plain)
            .focused($filterFocused)
            .onKeyPressUnlessComposing(.leftArrow) { model.move(.left); return .handled }
            .onKeyPressUnlessComposing(.rightArrow) { model.move(.right); return .handled }
            .onKeyPressUnlessComposing(.upArrow) { model.move(.up); return .handled }
            .onKeyPressUnlessComposing(.downArrow) { model.move(.down); return .handled }
            .onKeyPressUnlessComposing(keys: [.return], phases: .down) { press in
                if let action = model.openAction(optionHeld: press.modifiers.contains(.option), controlHeld: press.modifiers.contains(.control)) {
                    onAction(action)
                }
                return .handled
            }
            .onKeyPressUnlessComposing(.home) { model.move(.home); return .handled }
            .onKeyPressUnlessComposing(.end) { model.move(.end); return .handled }
            .onKeyPressUnlessComposing(.escape) {
                if model.escape() == .dismiss { onCancel() }
                return .handled
            }
            .accessibilityIdentifier("project-picker.filter")
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color(nsColor: .textBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color(nsColor: .separatorColor)))
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
    }

    private func tiers(_ current: ProjectPickerModel, tiers: ProjectPickerModel.Tiers, sections: [ProjectPickerRunSection]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    ForEach(sections) { runSection($0, selected: current.selectedRun?.id) }
                    if let empty = current.emptyState {
                        emptyState(empty).padding(.top, 24)
                    } else if current.isFiltering {
                        if sections.isEmpty || !tiers.rest.isEmpty {
                            tier(
                                heading: current.matchCountText,
                                cards: tiers.rest, style: .compact, columns: ProjectPickerModel.restColumns, spacing: 10,
                                selectedID: current.selectedID, identifier: "project-picker.rest")
                        }
                    } else {
                        tier(
                            heading: current.showsTierHeadings ? String(localized: "Recent", comment: "Open Project picker: heading above the most recently opened Projects") : nil,
                            cards: tiers.featured, style: .large, columns: ProjectPickerModel.featuredColumns, spacing: 12,
                            selectedID: current.selectedID, identifier: "project-picker.featured",
                            showsNewProjectCard: current.showsNewProjectCard)
                        if !tiers.rest.isEmpty {
                            tier(
                                heading: String(localized: "All Projects", comment: "Open Project picker: heading above the remaining Projects"),
                                cards: tiers.rest, style: .compact, columns: ProjectPickerModel.restColumns, spacing: 10,
                                selectedID: current.selectedID, identifier: "project-picker.rest")
                        }
                    }
                }
                .padding(16)
            }
            .onChange(of: ScrollTarget(position: current.selectedPosition, run: current.selectedRun?.id, serverRows: current.serverRows)) { old, new in
                // What a server says moves cards, but not the user.
                guard old.serverRows == new.serverRows else { return }
                if let run = new.run {
                    proxy.scrollTo(run)
                } else if let position = new.position, position.tier != .openNow {
                    proxy.scrollTo(position.id)
                }
            }
        }
    }

    private struct ScrollTarget: Equatable {
        let position: ProjectPickerPosition?
        let run: ProjectRunKey?
        let serverRows: [[String]]
    }

    private func runSection(_ section: ProjectPickerRunSection, selected: ProjectRunKey?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            // One line in every state, so an answer that changes it moves nothing.
            HStack(spacing: 8) {
                if let heading = section.heading {
                    Text(heading)
                        .fontWeight(.semibold)
                        .accessibilityIdentifier("project-picker.running-heading.\(section.server)")
                }
                if let notice = section.notice {
                    Text(notice).accessibilityIdentifier("project-picker.running-notice.\(section.server)")
                }
                if section.offersSignIn {
                    Button("Sign In\u{2026}") { onSignIn(section.pin) }
                        .controlSize(.small)
                        .accessibilityLabel(Text("Sign In to \(section.server)\u{2026}", comment: "Open Project picker, VoiceOver: the button beside \"Sign in to cameron to see what runs there.\""))
                        .accessibilityIdentifier("project-picker.sign-in.\(section.server)")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .frame(height: 20)
            ForEach(section.runs) { run in
                ProjectPickerRunRowView(
                    run: run, isSelected: run.id == selected,
                    onSelect: { model.select(run.id) },
                    onAttach: { if let action = model.attachAction(for: run.id) { onAction(action) } },
                    onEnd: { if let action = model.endAction(for: run.id) { onAction(action) } })
                    .id(run.id)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("project-picker.running.\(section.server)")
    }

    private func tier(
        heading: String?,
        cards: [ProjectPickerCard],
        style: ProjectPickerCardView.Style,
        columns: Int,
        spacing: CGFloat,
        selectedID: UUID?,
        identifier: String,
        showsNewProjectCard: Bool = false
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let heading {
                Text(heading)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: spacing), count: columns), spacing: spacing) {
                ForEach(cards) { card in
                    ProjectPickerCardView(
                        card: card, style: style, isSelected: card.id == selectedID, now: Date(),
                        onSelect: { model.select(card.id) },
                        onOpen: {
                            if let action = model.open(card.id) { onAction(action) }
                        },
                        onSetShared: { onSetShared(card.id, $0) })
                        .id(card.id)
                }
                if showsNewProjectCard {
                    newProjectCard
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
    }

    private func openNowStrip(_ cards: [ProjectPickerCard], selectedID: UUID?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Open now")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: ProjectPickerModel.openNowColumns),
                spacing: 10
            ) {
                ForEach(cards) { card in
                    ProjectPickerOpenChipView(
                        card: card,
                        isSelected: card.id == selectedID,
                        onSelect: { model.select(card.id) },
                        onSwitch: {
                            if let action = model.open(card.id) { onAction(action) }
                        },
                        onAnother: {
                            if let action = model.anotherCopyAction(for: card.id) { onAction(action) }
                        },
                        onSetShared: { onSetShared(card.id, $0) })
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("project-picker.open-now")
    }

    private var newProjectCard: some View {
        Button { onAction(.newProject) } label: {
            ProjectPickerCardView.largeSizingStack
                .hidden()
                .padding(10)
                .frame(maxWidth: .infinity)
                .overlay {
                    VStack(spacing: 8) {
                        Image(systemName: "folder.badge.plus").font(.system(size: 28))
                        Text("New Project\u{2026}").fontWeight(.semibold)
                    }
                    .foregroundStyle(.secondary)
                }
                .overlay(
                RoundedRectangle(cornerRadius: 9)
                    .strokeBorder(Color(nsColor: .separatorColor), style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
            )
            .contentShape(RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("project-picker.new-project-card")
    }

    @ViewBuilder
    private func emptyState(_ state: ProjectPickerEmptyState) -> some View {
        VStack(spacing: 10) {
            switch state {
            case .noProjects:
                Image(systemName: "folder.badge.plus").font(.system(size: 34)).foregroundStyle(.secondary)
                Text("No Projects yet").font(.title3.weight(.semibold))
                Text("A Project opens a Session with its folder, color, layout and startup commands already set up.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
                Button("New Project\u{2026}") { onAction(.newProject) }
                    .controlSize(.large)
                    .accessibilityIdentifier("project-picker.new-project")
            case .noMatches:
                Image(systemName: "magnifyingglass").font(.system(size: 34)).foregroundStyle(.secondary)
                Text("No Projects Found").font(.title3.weight(.semibold))
                Text("Try a different search term.").foregroundStyle(.secondary)
            case .unreadableFile(let path):
                Image(systemName: "exclamationmark.triangle").font(.system(size: 34)).foregroundStyle(.secondary)
                Text("Batty Can't Read Your Saved Projects").font(.title3.weight(.semibold))
                Text("Your Projects haven't been changed. Check that Batty can read this file, then open this window again.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
                Text(verbatim: path)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("project-picker.unreadable-path")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("project-picker.empty")
    }

    private var footer: some View {
        let current = model
        return PickerHintBar(
            escape: current.escapeHint,
            leading: {
                Text(current.hint)
                    .fontWeight(.semibold)
                    .accessibilityLabel(Text(current.hint))
                    .accessibilityIdentifier("project-picker.hint")
            },
            keys: {
                if current.selectedID != nil {
                    Text("\u{2325}\u{21A9} Open another copy")
                    if let onServer = current.onServerKeyHint {
                        Text(onServer).accessibilityIdentifier("project-picker.key.on-server")
                    }
                    Text("\u{2318}E Edit")
                } else if current.editAction() != nil {
                    Text("\u{2318}E Edit")
                }
                if current.offersNewProject {
                    Text("\u{2318}N New Project\u{2026}")
                }
            }
        )
    }

    /// Command-N is File > New Session and Command-E is the default for
    /// Pane > Open View > System Metrics
    /// (`ShortcutAction.splitHorizontalSystemMetrics`).
    /// `BattyShortcuts` acts only when a registered content window is key,
    /// which a sheet is not, so it leaves both chords alone. These buttons register the chords as key
    /// equivalents of this sheet so they are meant to be offered here before
    /// the main menu sees them; `onKeyPress` would be too late for a Command
    /// chord. The check that Command-N creates no Session and Command-E adds
    /// no Pane is manual
    /// (`docs/ui-features.md`, Open Project picker).
    ///
    /// Control-Return needs the same route: AppKit offers a Control chord as
    /// a key equivalent first, and the filter field's editor then consumes
    /// it, so the field's `onKeyPress(.return)` never sees it.
    private var shortcutButtons: some View {
        HStack {
            Button("Open on Remote") {
                if let action = model.openAction(optionHeld: false, controlHeld: true) { onAction(action) }
            }
            .keyboardShortcut(.return, modifiers: .control)
            Button("Edit Project") {
                if let action = model.editAction() { onAction(action) }
            }
            .keyboardShortcut("e", modifiers: .command)
            .disabled(model.editAction() == nil)
            // Stays enabled when New Project isn't offered, so the chord still
            // stops here instead of reaching File > New Session.
            Button("New Project") {
                if model.offersNewProject { onAction(.newProject) }
            }
                .keyboardShortcut("n", modifiers: .command)
        }
        .frame(width: 0, height: 0)
        .opacity(0)
        .accessibilityHidden(true)
    }
}

/// A Project that runs on a server. One that isn't saved on this Mac looks the same.
private struct ProjectPickerRunRowView: View {
    let run: ProjectPickerRun
    let isSelected: Bool
    let onSelect: () -> Void
    let onAttach: () -> Void
    let onEnd: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: run.systemName)
                    .foregroundStyle(run.drawnColor)
                    .frame(width: 16)
                    .accessibilityHidden(true)
                Text(run.name)
                    .fontWeight(.semibold)
                    .lineLimit(1)
                    .layoutPriority(1)
                if run.isOpen {
                    Circle()
                        .fill(Color.green)
                        .frame(width: 7, height: 7)
                        .accessibilityElement()
                        .accessibilityLabel(Text("Open"))
                }
                Text(run.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .accessibilityIdentifier("project-picker.running-detail.\(run.name)")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture(count: 2, perform: onAttach)
            .onTapGesture(perform: onSelect)
            if !run.isEnding, !run.isOpen {
                Button("Attach", action: onAttach)
                    .controlSize(.small)
                    .accessibilityLabel(Text("Attach to \(run.name) on \(run.server)", comment: "Open Project picker, VoiceOver: the button Attach of a Project that runs on a server"))
                    .accessibilityIdentifier("project-picker.attach.\(run.name)")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 36)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color(nsColor: isSelected ? .controlBackgroundColor : .windowBackgroundColor)))
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(isSelected ? Color.accentColor : Color(nsColor: .separatorColor), lineWidth: isSelected ? 2 : 1)
        )
        .contextMenu {
            if run.mayEnd {
                Button(AppStateStore.endProjectTitle(on: run.server), role: .destructive, action: onEnd)
                    .accessibilityIdentifier("project-picker.end.\(run.name)")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(run.name))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("project-picker.running-row.\(run.name)")
    }
}

private struct ProjectPickerCardView: View {
    enum Style {
        case large, compact

        var thumbnailHeight: CGFloat { self == .large ? 132 : 58 }
    }

    let card: ProjectPickerCard
    let style: Style
    let isSelected: Bool
    let now: Date
    let onSelect: () -> Void
    let onOpen: () -> Void
    let onSetShared: (Bool) -> Void

    /// Invisible stand-in with a large card's vertical structure, so the New
    /// Project card is exactly as tall as the cards beside it.
    static var largeSizingStack: some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.clear.frame(height: Style.large.thumbnailHeight)
            Text(" ").font(.system(size: 14, weight: .semibold)).padding(.top, 10)
            Text(" ").font(.caption).padding(.top, 2)
            Text(" ").font(.caption).padding(.top, 2)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            thumbnail
            HStack(spacing: 8) {
                Image(systemName: card.systemName)
                    .foregroundStyle(card.drawnColor)
                    .frame(width: 16)
                    .accessibilityHidden(true)
                if card.isShared {
                    Image(systemName: "icloud")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                Text(card.name)
                    .font(style == .large ? .system(size: 14, weight: .semibold) : .body.weight(.semibold))
                    .lineLimit(1)
                let opened = style == .large ? ProjectRecency.relativeOpenedText(card.lastOpenedAt, now: now) : nil
                if opened != nil || card.isOpen {
                    Spacer(minLength: 4)
                }
                if let opened {
                    Text(opened).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                if card.isOpen {
                    Text("OPEN")
                        .font(.system(size: 10.5, weight: .semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.12)))
                        .accessibilityIdentifier("project-picker.open-badge.\(card.name)")
                }
            }
            .padding(.top, 10)
            HStack(spacing: 6) {
                pathLabel
                if style == .compact {
                    Spacer(minLength: 0)
                    sharedTogglePlaceholder
                }
            }
            .padding(.top, 2)
            if style == .large {
                HStack(spacing: 6) {
                    Text(card.summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    sharedTogglePlaceholder
                }
                .padding(.top, 2)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 9).fill(Color(nsColor: isSelected ? .controlBackgroundColor : .windowBackgroundColor)))
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(isSelected ? Color.accentColor : Color(nsColor: .separatorColor), lineWidth: isSelected ? 2 : 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 9))
        .onTapGesture(count: 2, perform: onOpen)
        .onTapGesture(perform: onSelect)
        .overlay(alignment: .bottomTrailing) {
            sharedToggle.padding(10)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(card.name))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("project-picker.card.\(card.name)")
    }

    /// Reserves the checkbox's space in the last row. The live checkbox is an
    /// overlay layered above the card's tap gestures instead of inside the
    /// view that carries them, so it owns its clicks, double-clicks included.
    private var sharedTogglePlaceholder: some View {
        sharedToggle.hidden().accessibilityHidden(true)
    }

    @ViewBuilder
    private var pathLabel: some View {
        if let server = card.opensOnServer {
            Label(
                card.isNotRunning
                    ? String(localized: "Opens on \(server) \u{00B7} not running", comment: "Open Project picker: caption on a card whose Project opens on a server where others run and this one doesn't; the argument is the server's name")
                    : card.serverIsPaired
                    ? String(localized: "Opens on \(server)", comment: "Open Project picker: caption on a card whose Project opens on a Belfry server; the argument is its name")
                    : String(localized: "Opens on \(server) \u{00B7} not paired", comment: "Open Project picker: caption on a card whose Project opens on a server this Mac isn't paired with; the argument is its name"),
                systemImage: "network")
                .font(.caption)
                .foregroundStyle(card.serverIsPaired ? Color.secondary : Color.orange)
                .lineLimit(1)
                .help(card.displayPath)
                .accessibilityIdentifier("project-picker.opens-on.\(card.name)")
        } else if card.rootIsMissing {
            Label(String(localized: "Folder not found", comment: "Open Project picker: caption on a card whose root folder does not exist on this Mac"), systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.orange)
                .lineLimit(1)
                .help(card.displayPath)
                .accessibilityIdentifier("project-picker.missing-root.\(card.name)")
        } else {
            Text(card.displayPath)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private var sharedToggle: some View {
        Toggle(
            String(localized: "Shared", comment: "Open Project picker: checkbox that marks a Project as synced through iCloud"),
            isOn: Binding(get: { card.isShared }, set: onSetShared)
        )
        .toggleStyle(.checkbox)
        .controlSize(.small)
        .font(.caption)
        .fixedSize()
        .help(String(localized: "Shared Projects sync with iCloud", comment: "Project Editor and picker: help for the Shared checkbox"))
        .accessibilityLabel(Text("Shared"))
        .accessibilityIdentifier("project-picker.shared.\(card.name)")
    }

    private var thumbnail: some View {
        GeometryReader { geometry in
            ZStack(alignment: .topLeading) {
                ForEach(Array(card.slots.enumerated()), id: \.offset) { _, slot in
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color(nsColor: .windowBackgroundColor))
                        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(slot.kind.projectEditorColor.opacity(0.4)))
                        .overlay {
                            if style == .large {
                                Text(slot.kind.projectEditorGlyph)
                                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(Color.black.opacity(0.85))
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 1)
                                    .background(RoundedRectangle(cornerRadius: 3).fill(slot.kind.projectEditorColor))
                            }
                        }
                        .padding(3)
                        .frame(width: slot.frame.width * geometry.size.width, height: slot.frame.height * geometry.size.height)
                        .offset(x: slot.frame.minX * geometry.size.width, y: slot.frame.minY * geometry.size.height)
                }
            }
        }
        .frame(height: style.thumbnailHeight)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .accessibilityHidden(true)
    }
}

struct ProjectPickerOpenChipView: View {
    let card: ProjectPickerCard
    let isSelected: Bool
    let onSelect: () -> Void
    let onSwitch: () -> Void
    let onAnother: () -> Void
    let onSetShared: (Bool) -> Void

    var body: some View {
        HStack(spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: card.systemName)
                    .foregroundStyle(card.drawnColor)
                    .frame(width: 16)
                    .accessibilityHidden(true)
                Text(card.name)
                    .fontWeight(.semibold)
                    .lineLimit(1)
                    .layoutPriority(1)
                Circle()
                    .fill(Color.green)
                    .frame(width: 7, height: 7)
                    .accessibilityElement()
                    .accessibilityLabel(Text("Open"))
                    .accessibilityIdentifier("project-picker.open-badge.\(card.name)")
            }
            .padding(.leading, 10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture(count: 2, perform: onSwitch)
            .onTapGesture(perform: onSelect)
            Button { onSetShared(!card.isShared) } label: {
                Image(systemName: card.isShared ? "icloud.fill" : "icloud")
                    .foregroundStyle(card.isShared ? Color.accentColor : Color.secondary)
                    .frame(width: 18, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "Shared Projects sync with iCloud", comment: "Project Editor and picker: help for the Shared checkbox"))
            .accessibilityLabel(Text("Shared"))
            .accessibilityValue(Text(card.isShared ? "1" : "0"))
            .accessibilityAddTraits(.isToggle)
            .accessibilityIdentifier("project-picker.shared.\(card.name)")
            Button(action: onAnother) {
                Image(systemName: "plus")
                    .frame(width: 18, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "Open another copy", comment: "Open Project picker: help for the button on an Open now chip"))
            .accessibilityLabel(Text("Open another copy"))
            .accessibilityIdentifier("project-picker.open-now.another.\(card.name)")
        }
        .padding(.trailing, 8)
        .frame(height: 36)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color(nsColor: isSelected ? .controlBackgroundColor : .clear)))
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(
                    isSelected ? Color.accentColor : Color(nsColor: .separatorColor),
                    style: StrokeStyle(lineWidth: isSelected ? 2 : 1, dash: isSelected ? [] : [4, 3]))
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(card.name))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("project-picker.card.\(card.name)")
    }
}

/// Names the sheet's own `NSWindow` while the picker is in it, and clears the
/// name when the picker leaves, so `AppStateStore.projectPickerIsKey` can recognize it.
private struct ProjectPickerWindowTag: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { TagView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class TagView: NSView {
        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil, window?.identifier?.rawValue == ProjectPickerView.windowIdentifier {
                window?.identifier = nil
            }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.identifier = NSUserInterfaceItemIdentifier(ProjectPickerView.windowIdentifier)
        }
    }
}
