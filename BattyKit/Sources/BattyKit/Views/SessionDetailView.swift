// SessionDetailView.swift

import AppKit
import OSLog
import SwiftUI

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "SessionDetailView")

public struct SessionDetailView: View {
    public let store: AppStateStore
    public let windowRuntime: WindowRuntime
    @Environment(\.themeChrome) private var themeChrome
    @Environment(\.windowIsSeeThrough) private var windowIsSeeThrough
    @State private var bellFeedShown: Bool = false
    @State private var remindersShown: Bool = false
    @State private var remoteTerminalsShown: Bool = false
    @State private var commandPaletteShown: Bool = false
    @State private var openQuicklyShown: Bool = false
    @State private var layoutPickerShown: Bool = false
    @State private var afterProjectPicker: ProjectPickerAction?
    @State private var afterOpenQuickly: OpenQuicklyAction?
    @State private var afterCommandPalette: (@MainActor () -> Void)?
    @State private var themeSelectorShown: Bool = false
    @State private var pendingPaste: PendingPaste?
    @State private var backgroundPickPaneID: UUID?

    public init(store: AppStateStore, windowRuntime: WindowRuntime) {
        self.store = store
        self.windowRuntime = windowRuntime
    }

    public var body: some View {
        decoratedStack
            .modifier(SessionPickerPresenter(store: store, windowRuntime: windowRuntime))
    }

    @ViewBuilder private var decoratedStack: some View {
        configuredStack
        // Each window has its own SessionDetailView subscribed to the same
        // app-wide NotificationCenter, so every one of these toggles is
        // delivered to every window. Only the window a post names may act, or
        // the key content window for a post without a name — otherwise a
        // single Cmd-shortcut opens the picker in all windows (#0242). Same
        // guard as the sidebar toggle in RootWindowView.
        .onReceive(NotificationCenter.default.publisher(for: .battyToggleBellFeed)) { note in
            guard accepts(note, isKey: RemindersPopoverToggle.shouldHandle(isKeyWindow: isKeyWindow, isShown: bellFeedShown)) else { return }
            bellFeedShown = store.togglePopover(.bellFeed, isShown: bellFeedShown, on: windowRuntime.id)
        }
        // Not key-guarded: a jump can move key to another Window, and at
        // most one popover is open, so every Window closes its own.
        .onReceive(NotificationCenter.default.publisher(for: .battyCloseBellFeed)) { _ in
            bellFeedShown = false
            store.popoverCloses(.bellFeed, on: windowRuntime.id)
        }
        .onReceive(NotificationCenter.default.publisher(for: .battyToggleReminders)) { note in
            guard accepts(note, isKey: RemindersPopoverToggle.shouldHandle(isKeyWindow: isKeyWindow, isShown: remindersShown)) else { return }
            remindersShown = store.togglePopover(.reminders, isShown: remindersShown, on: windowRuntime.id)
        }
        .onReceive(NotificationCenter.default.publisher(for: .battyToggleRemoteTerminals)) { note in
            guard accepts(note, isKey: RemindersPopoverToggle.shouldHandle(isKeyWindow: isKeyWindow, isShown: remoteTerminalsShown)),
                  remoteTerminalsShown || store.remoteMenuState().isVisible else { return }
            remoteTerminalsShown = store.togglePopover(.remoteTerminals, isShown: remoteTerminalsShown, on: windowRuntime.id)
        }
        .onReceive(NotificationCenter.default.publisher(for: .battyRemoteTerminalsGateClosed)) { _ in
            if remoteTerminalsShown { remoteTerminalsShown = false }
            store.popoverCloses(.remoteTerminals, on: windowRuntime.id)
        }
        .onReceive(NotificationCenter.default.publisher(for: .battyToggleCommandPalette)) { _ in
            guard isKeyWindow else { return }
            toggleSheet($commandPaletteShown)
        }
        .onReceive(NotificationCenter.default.publisher(for: .battyToggleOpenQuickly)) { note in
            guard accepts(note, isKey: isKeyWindow) else { return }
            toggleSheet($openQuicklyShown)
        }
        .onReceive(NotificationCenter.default.publisher(for: .battyToggleLayoutPicker)) { note in
            guard accepts(note, isKey: isKeyWindow) else { return }
            toggleSheet($layoutPickerShown)
        }
        .onReceive(NotificationCenter.default.publisher(for: .battyToggleThemeSelector)) { note in
            guard accepts(note, isKey: isKeyWindow) else { return }
            toggleSheet($themeSelectorShown)
        }
        // Names its window, so only that window acts, key or not.
        .onReceive(NotificationCenter.default.publisher(for: .battyChoosePaneBackgroundImage)) { note in
            guard note.userInfo?[PaneBackgroundImagePicker.windowIDKey] as? WindowID == windowRuntime.id,
                  let paneID = note.userInfo?[PaneBackgroundImagePicker.paneIDKey] as? UUID
            else { return }
            if backgroundPickPaneID == nil { store.sheetOpens(on: windowRuntime.id) }
            backgroundPickPaneID = paneID
        }
        // Names its Tab, so the Window that holds it asks, key or not.
        .onReceive(NotificationCenter.default.publisher(for: .battyRequestPaste)) { note in
            guard let pending = note.userInfo?["paste"] as? PendingPaste,
                  windowRuntime.locate(tabID: pending.tabID) != nil else { return }
            pendingPaste = pending
        }
        .sheet(item: $pendingPaste) { pending in
            PasteConfirmationSheet(
                paste: pending,
                onConfirm: { _ in
                    PasteDispatcher.confirm(pending, store: store)
                    pendingPaste = nil
                },
                onCancel: { pendingPaste = nil }
            )
        }
        .modifier(PasteRefusalAlert(windowRuntime: windowRuntime))
        .sheet(isPresented: $commandPaletteShown, onDismiss: runAfterCommandPalette) {
            CommandPaletteView(
                isPresented: $commandPaletteShown,
                store: store,
                hostWindow: windowRuntime,
                afterDismiss: { afterCommandPalette = $0 },
                willOpenSheet: { store.sheetOpens(on: windowRuntime.id, afterSheet: true) },
                presentProjectPicker: { presentProjectPicker() },
                presentProjectPickerOnServer: { presentProjectPicker(onServer: true) },
                presentRemoteSheet: { windowRuntime.remoteSheet = $0 }
            )
        }
        .sheet(item: remoteSheetBinding) { sheet in
            remoteSheetContent(sheet)
        }
        .sheet(isPresented: $openQuicklyShown, onDismiss: runAfterOpenQuickly) {
            OpenQuicklyView(
                isPresented: $openQuicklyShown,
                windowRuntime: windowRuntime,
                projectRows: { OpenQuicklyFilter.projectRows(in: store) },
                onAction: { afterOpenQuickly = $0 }
            )
        }
        .sheet(isPresented: $layoutPickerShown) {
            LayoutPickerView(isPresented: $layoutPickerShown, windowRuntime: windowRuntime)
        }
        .sheet(isPresented: projectPickerBinding, onDismiss: runAfterProjectPicker) {
            ProjectPickerView(
                projects: { store.projectStore.projects },
                openProjectIDs: { store.openProjectIDs },
                flags: store.featureFlags,
                folders: store.localFolders,
                remoteServers: store.remoteTerminalsEnabled ? store.remoteServerDirectory.servers : nil,
                localServerKeyHashes: store.remoteServerDirectory.localServerKeyHashes,
                offersOnServer: store.remoteMenuState().offersProjectOnServer,
                onServerMode: windowRuntime.projectPickerOnServer,
                onAction: { action in
                    guard windowRuntime.projectPickerShown else { return }
                    if case .openOnServer = action { store.sheetOpens(on: windowRuntime.id, afterSheet: true) }
                    afterProjectPicker = action
                    if windowRuntime.projectPickerOnServer { windowRuntime.projectPickerOnServer = false }
                    windowRuntime.projectPickerShown = false
                },
                onSetShared: { id, shared in
                    do {
                        try store.projectStore.setShared(id: id, shared)
                    } catch {
                        logger.error("setShared failed: \(error.localizedDescription, privacy: .public)")
                    }
                },
                syncError: { store.projectStore.syncError ?? store.sharedProjectImages?.message },
                unreadableFilePath: { store.projectStore.unreadableFilePath },
                onCancel: {
                    if windowRuntime.projectPickerOnServer { windowRuntime.projectPickerOnServer = false }
                    windowRuntime.projectPickerShown = false
                },
                servers: { store.projectPickerServers() },
                refreshServers: { await store.askForRunningProjects(for: windowRuntime) },
                onSignIn: { store.signInForRunningProjects(pin: $0) }
            )
        }
        .sheet(item: reminderBarBinding) { session in
            ReminderBarSheetHost(
                store: store,
                session: session,
                onClose: { windowRuntime.reminderBarSessionID = nil }
            )
        }
        .sheet(item: backgroundPickBinding) { pane in
            PaneBackgroundImagePickerSheet(pane: pane, store: store, isPresented: backgroundPickPresentedBinding)
        }
        .sheet(isPresented: $themeSelectorShown, onDismiss: { store.endGlobalThemePreview() }) {
            ThemeSelectorView(isPresented: $themeSelectorShown, store: store)
        }
        .sheet(item: startupTrustBinding) { request in
            ProjectStartupTrustSheet(
                request: request,
                onChoose: { choice in store.resolveStartupTrust(requestID: request.id, choice: choice) },
                onCancel: { store.cancelStartupTrust(requestID: request.id) }
            )
        }
        .sheet(item: runningProjectBinding) { request in
            ProjectRunningSheet(
                request: request,
                onSeparateCopy: { store.resolveRunningProject(requestID: request.id, openSeparateCopy: true) },
                onCancel: { store.resolveRunningProject(requestID: request.id, openSeparateCopy: false) }
            )
        }
        .sheet(item: projectOpeningBinding) { request in
            ProjectOpeningSheet(request: request, onCancel: { store.cancelProjectOpening(requestID: request.id) })
        }
        .sheet(item: projectEndBinding) { request in
            EndProjectSheet(
                request: request,
                onConfirm: { store.confirmProjectEnd(questionID: request.id) },
                onCancel: { store.cancelProjectEnd(questionID: request.id) },
                onUpdateProject: {
                    ProjectOpenPresenter.updateInsteadOfEnding(questionID: request.id, in: store) { session, projectID in
                        _ = SaveSessionAsProject.begin(session: session, destination: .update(projectID), store: store)
                    }
                }
            )
            // Each question starts with End switched off, also right after another one.
            .id(request.id)
        }
        .sheet(item: restartBinding) { request in
            RestartTabSheet(
                request: request,
                onRestart: { store.confirmRestart(questionID: request.id, runsCommand: $0) },
                onCancel: { store.cancelRestart(questionID: request.id) }
            )
            .id(request.id)
        }
        .sheet(item: startAgainBinding) { request in
            StartAgainSheet(
                request: request,
                onStart: { store.confirmStartAgain(questionID: request.id, runsCommands: $0) },
                onCancel: { store.cancelStartAgain(questionID: request.id) }
            )
            .id(request.id)
        }
        .sheet(item: changedProjectBinding) { request in
            ProjectChangedSheet(
                request: request,
                onChoose: { store.resolveChangedProject(questionID: request.id, startsAsSaved: $0) },
                onCancel: { store.cancelChangedProject(questionID: request.id) }
            )
            .id(request.id)
        }
        .sheet(item: pendingRemoteEndBinding) { request in
            EndRemoteTerminalSheet(
                request: request,
                onConfirm: { windowRuntime.confirmPendingRemoteEnd() },
                onCancel: { windowRuntime.cancelPendingRemoteEnd() }
            )
        }
        .confirmationDialog(
            windowRuntime.pendingCloseRequest?.title ?? "",
            isPresented: pendingCloseBinding,
            titleVisibility: .visible,
            presenting: windowRuntime.pendingCloseRequest
        ) { request in
            Button(request.confirmTitle, role: .destructive) {
                windowRuntime.confirmPendingClose()
            }
            Button("Cancel", role: .cancel) {
                windowRuntime.cancelPendingClose()
            }
        } message: { request in
            Text(request.message)
        }
        .modifier(TakeOverConfirmation(windowRuntime: windowRuntime))
        // #0390: a terminal program's clipboard-read request (OSC 52 /
        // Kitty clipboard protocol). Bound to the *selected* Session's
        // pending confirmation — a request from a non-selected Session's
        // Pane waits until the user switches to it. The `pending` captured
        // here (from `presenting:`) is threaded into every action instead
        // of re-reading `windowRuntime.selectedSession?.pendingClipboardConfirmation`
        // at tap time: a request arriving while this one is showing is
        // denied at once and never replaces it (`SessionRuntime.requestClipboardReadConfirmation`),
        // and resolving by identity means a late tap against a request
        // already resolved by a Session switch safely no-ops (#0390 round 2,
        // B2). Switching Sessions away from a still-pending
        // request denies it explicitly in `WindowRuntime.selectedSessionID`'s
        // `didSet`, rather than relying on this dialog's own
        // dismiss handler below, which by then would be reading the
        // newly-selected Session, not the one that owned the request
        // (#0390 round 2, B3). Dismissing without an explicit answer
        // (Escape, click-outside) denies via `pendingClipboardConfirmationBinding`
        // below, never a silent allow.
        .confirmationDialog(
            windowRuntime.selectedSession?.pendingClipboardConfirmation?.title ?? "",
            isPresented: pendingClipboardConfirmationBinding,
            titleVisibility: .visible,
            presenting: windowRuntime.selectedSession?.pendingClipboardConfirmation
        ) { pending in
            Button("Allow") {
                windowRuntime.selectedSession?.answerPendingClipboardConfirmation(pending, allow: true)
            }
            Button("Deny", role: .cancel) {
                windowRuntime.selectedSession?.answerPendingClipboardConfirmation(pending, allow: false)
            }
        } message: { pending in
            Text(pending.message)
        }
    }

    @ViewBuilder private var configuredStack: some View {
        sessionStack
        .navigationTitle(navigationTitle)
        .toolbar { toolbarItems }
    }

    @ToolbarContentBuilder private var toolbarItems: some ToolbarContent {
        ToolbarItemGroup {
            SplitToolbarButton(windowRuntime: windowRuntime, direction: .horizontal)
            SplitToolbarButton(windowRuntime: windowRuntime, direction: .vertical)
            ServersToolbarItem(store: store, windowID: windowRuntime.id)
            RemoteTerminalsToolbarItem(store: store, windowRuntime: windowRuntime, isShown: $remoteTerminalsShown)
            RemindersToolbarButton(store: store, windowRuntime: windowRuntime, isShown: $remindersShown)
            BellFeedToolbarButton(store: store, windowID: windowRuntime.id, isShown: $bellFeedShown)
        }
    }

    @ViewBuilder private var sessionStack: some View {
        ZStack {
            // The long-lived terminal host fills the entire detail area.
            // One host per content window, keyed by windowID. makeNSView
            // returns the same TerminalHostView instance for the window
            // every time, so SwiftUI rebuilds (sidebar collapse, navigation
            // churn, session selection changes, etc.) never destroy the host
            // or its terminal subviews. Placed below the session chrome in
            // the ZStack so terminals render behind chips / sidebar overlays.
            // AppKit hit-testing on TerminalHostView routes clicks inside a
            // visible terminal frame to that terminal; clicks outside fall
            // through to SwiftUI.
            TerminalHostInstaller(windowID: windowRuntime.id)

            ForEach(windowRuntime.sessions) { session in
                SplitContainerView(tree: session.tree)
                    .coordinateSpace(name: "session")
                    .environment(\.paneFrameTracker, session.paneFrames)
                    .modifier(SpanningBackgroundScope(session: session))
                    .opacity(session.id == windowRuntime.selectedSessionID ? 1 : 0)
                    .allowsHitTesting(session.id == windowRuntime.selectedSessionID)
            }
            if windowRuntime.selectedSession == nil {
                ContentUnavailableView(
                    "No Session Selected",
                    systemImage: "rectangle.split.3x1",
                    description: Text("Pick a session in the sidebar or create one with the + button.")
                )
            }
        }
        // Behind the terminal host, which is the ZStack's first child: anything
        // a Pane paints is in front of the terminals and would hide them.
        .background { SessionBackdrop(windowRuntime: windowRuntime) }
        // Themed window background fills behind the terminal host and into
        // the transparent title bar (`WindowChromeApplier`).
        .background(
            WindowSeeThrough.backdropFill(
                isSeeThrough: windowIsSeeThrough,
                hasSelectedSession: windowRuntime.selectedSession != nil,
                windowBackground: themeChrome?.windowBackground
            ),
            ignoresSafeAreaEdges: .all
        )
        // A see-through backdrop is clear, so the themed title bar needs its
        // own fill. Zero height so it never covers the terminal rectangle.
        .background(alignment: .top) {
            if windowIsSeeThrough {
                Color.clear
                    .frame(height: 0)
                    .background(
                        WindowSeeThrough.titlebarFill(
                            isSeeThrough: windowIsSeeThrough,
                            windowBackground: themeChrome?.windowBackground
                        ),
                        ignoresSafeAreaEdges: .top
                    )
                    .allowsHitTesting(false)
            }
        }
        .coordinateSpace(name: TerminalHostInstaller.coordinateSpaceName)
        .environment(\.windowID, windowRuntime.id)
        .frame(minWidth: 600, minHeight: 400)
    }

    private var backgroundPickBinding: Binding<PaneRuntime?> {
        Binding(
            get: {
                guard let backgroundPickPaneID else { return nil }
                return windowRuntime.sessions.lazy
                    .flatMap(\.tree.allPanes)
                    .first { $0.id == backgroundPickPaneID }
            },
            set: { backgroundPickPaneID = $0?.id }
        )
    }

    private var backgroundPickPresentedBinding: Binding<Bool> {
        Binding(
            get: { backgroundPickPaneID != nil },
            set: { if !$0 { backgroundPickPaneID = nil } }
        )
    }

    private var isKeyWindow: Bool {
        store.keyWindowRuntime()?.id == windowRuntime.id
    }

    private func accepts(_ note: Notification, isKey: Bool) -> Bool {
        WindowCommandPost.accepts(note, windowID: windowRuntime.id, isKey: isKey)
    }

    private var projectPickerBinding: Binding<Bool> {
        Binding(
            get: { windowRuntime.projectPickerShown },
            set: { if windowRuntime.projectPickerShown != $0 { windowRuntime.projectPickerShown = $0 } }
        )
    }

    private var remoteSheetBinding: Binding<RemoteSheet?> {
        Binding(
            get: { windowRuntime.remoteSheet },
            set: { if windowRuntime.remoteSheet != $0 { windowRuntime.remoteSheet = $0 } }
        )
    }

    @ViewBuilder
    private func remoteSheetContent(_ sheet: RemoteSheet) -> some View {
        let directory = RemoteServerDirectory.shared
        let close = { windowRuntime.remoteSheet = nil }
        switch sheet {
        case .newTerminal(let preselectedPin, let paneID, let folder):
            let focused = windowRuntime.selectedSession?.focusedTerminalPane
            let target = paneID.flatMap { id in windowRuntime.selectedSession?.tree.allPanes.first { $0.id == id } } ?? focused
            NewRemoteTerminalSheet(
                model: NewRemoteTerminalModel(
                    servers: RemoteTerminalsMenu.createServers(directory.servers, denied: directory.createDenied),
                    preselectedPin: preselectedPin,
                    focusedTabPin: target?.activeTab?.remote?.server.pin,
                    folder: folder
                ),
                paneID: paneID ?? focused?.id,
                opener: { server, request, paneID in store.openRemoteTerminalAfterSignIn(on: server, request, inPaneID: paneID) },
                dismiss: close
            )
        case .openProjectOnServer(let projectID, let servers, let preselectedPin):
            OpenProjectOnServerSheet(
                projectName: store.projectStore.project(id: projectID)?.name ?? "Project",
                servers: servers,
                preselectedPin: preselectedPin,
                defaultPin: RemoteCreateMemory.defaultServerPin(store.preferences),
                open: { server in store.openProjectOnServer(id: projectID, server: server) },
                dismiss: close
            )
        }
    }

    private var reminderBarBinding: Binding<SessionRuntime?> {
        Binding(
            get: { windowRuntime.sessions.first { $0.id == windowRuntime.reminderBarSessionID } },
            set: { newValue in
                guard windowRuntime.reminderBarSessionID != newValue?.id else { return }
                windowRuntime.reminderBarSessionID = newValue?.id
            }
        )
    }

    private func toggleSheet(_ isShown: Binding<Bool>) {
        if !isShown.wrappedValue { store.sheetOpens(on: windowRuntime.id) }
        isShown.wrappedValue.toggle()
    }

    private func presentProjectPicker(onServer: Bool = false) {
        store.presentProjectPicker(in: windowRuntime, onServer: onServer)
    }

    private func runAfterCommandPalette() {
        let work = afterCommandPalette
        afterCommandPalette = nil
        store.sheetClosed(on: windowRuntime.id) { work?() }
    }

    private func runAfterOpenQuickly() {
        guard let action = afterOpenQuickly else { return }
        afterOpenQuickly = nil
        action.perform(in: store)
    }

    private func runAfterProjectPicker() {
        guard let action = afterProjectPicker else { return }
        afterProjectPicker = nil
        switch action {
        case .open(let id, let mode):
            ProjectOpenPresenter.open(id: id, mode: mode, in: store)
        case .openOnServer(let id):
            store.sheetClosed(on: windowRuntime.id) { store.openProjectOnServer(id: id, in: windowRuntime) }
        case .attach(let key):
            ProjectOpenPresenter.attach(key, in: store)
        case .end(let key):
            ProjectOpenPresenter.end(key, in: store)
        case .edit(let id):
            ProjectEditorWindowController.shared.show(store: store, selecting: id)
        case .newProject:
            ProjectEditorWindowController.shared.show(store: store, startNewProject: true)
        }
    }

    private var startupTrustBinding: Binding<ProjectStartupTrustRequest?> {
        let shown = windowRuntime.pendingStartupTrusts.first
        return Binding(
            get: { shown },
            set: { newValue in
                if newValue == nil, let shown {
                    store.cancelStartupTrust(requestID: shown.id)
                }
            }
        )
    }

    private var runningProjectBinding: Binding<ProjectRunningRequest?> {
        let shown = windowRuntime.pendingRunningProjects.first
        return Binding(
            get: { shown },
            set: { newValue in
                if newValue == nil, let shown {
                    store.resolveRunningProject(requestID: shown.id, openSeparateCopy: false)
                }
            }
        )
    }

    private var projectOpeningBinding: Binding<ProjectOpeningRequest?> {
        let shown = windowRuntime.pendingProjectOpenings.first
        return Binding(
            get: { shown },
            set: { newValue in
                if newValue == nil, let shown {
                    store.cancelProjectOpening(requestID: shown.id)
                }
            }
        )
    }

    private var projectEndBinding: Binding<EndProjectRequest?> {
        let shown = windowRuntime.pendingProjectEnds.first
        return Binding(
            get: { shown },
            set: { newValue in
                if newValue == nil, let shown {
                    store.cancelProjectEnd(questionID: shown.id)
                }
            }
        )
    }

    private var restartBinding: Binding<RestartTabRequest?> {
        let shown = windowRuntime.pendingRestarts.first
        return Binding(
            get: { shown },
            set: { newValue in
                if newValue == nil, let shown {
                    store.cancelRestart(questionID: shown.id)
                }
            }
        )
    }

    private var startAgainBinding: Binding<StartAgainRequest?> {
        let shown = windowRuntime.pendingStartsAgain.first
        return Binding(
            get: { shown },
            set: { newValue in
                if newValue == nil, let shown {
                    store.cancelStartAgain(questionID: shown.id)
                }
            }
        )
    }

    private var changedProjectBinding: Binding<ProjectChangedRequest?> {
        let shown = windowRuntime.pendingChangedProjects.first
        return Binding(
            get: { shown },
            set: { newValue in
                if newValue == nil, let shown {
                    store.cancelChangedProject(questionID: shown.id)
                }
            }
        )
    }

    private var pendingCloseBinding: Binding<Bool> {
        Binding(
            get: { windowRuntime.pendingCloseRequest != nil },
            set: { newValue in
                if !newValue { windowRuntime.cancelPendingClose() }
            }
        )
    }

    private var pendingRemoteEndBinding: Binding<PendingRemoteEnd?> {
        Binding(
            get: { windowRuntime.pendingRemoteEnd },
            set: { newValue in
                if newValue == nil { windowRuntime.cancelPendingRemoteEnd() }
            }
        )
    }

    private var pendingClipboardConfirmationBinding: Binding<Bool> {
        Binding(
            get: { windowRuntime.selectedSession?.pendingClipboardConfirmation != nil },
            set: { newValue in
                guard !newValue,
                      let session = windowRuntime.selectedSession,
                      let pending = session.pendingClipboardConfirmation
                else { return }
                session.cancelPendingClipboardConfirmation(pending)
            }
        )
    }

    private var navigationTitle: String {
        windowRuntime.selectedSession?.title ?? "Batty"
    }
}

/// Take Over on an agent terminal whose agent asked not to be interrupted.
private struct TakeOverConfirmation: ViewModifier {
    let windowRuntime: WindowRuntime

    func body(content: Content) -> some View {
        content.confirmationDialog(
            windowRuntime.pendingTakeOver?.title ?? "",
            isPresented: Binding(
                get: { windowRuntime.pendingTakeOver != nil },
                set: { newValue in
                    if !newValue { windowRuntime.cancelPendingTakeOver() }
                }
            ),
            titleVisibility: .visible,
            presenting: windowRuntime.pendingTakeOver
        ) { _ in
            Button("Take Over") {
                windowRuntime.confirmPendingTakeOver()
            }
            .accessibilityIdentifier("take-over.confirm")
            Button("Cancel", role: .cancel) {
                windowRuntime.cancelPendingTakeOver()
            }
        } message: { request in
            Text(request.message)
        }
    }
}

/// Reads the split bindings for its tooltip in its own `body`, so a rebinding
/// re-renders this button rather than `SessionDetailView.body`.
private struct SplitToolbarButton: View {
    let windowRuntime: WindowRuntime
    let direction: SplitDirection

    var body: some View {
        Button {
            guard let tree = windowRuntime.selectedSession?.tree else { return }
            if NSEvent.modifierFlags.contains(.option) {
                tree.splitFullDimension(direction: direction, inheritingFrom: tree.focusedPane)
            } else {
                tree.splitFocusedPane(direction: direction, inheritingFrom: tree.focusedPane)
            }
        } label: {
            switch direction {
            case .horizontal:
                Label("Split Horizontally", systemImage: "rectangle.split.2x1")
            case .vertical:
                Label("Split Vertically", systemImage: "rectangle.split.1x2")
            }
        }
        .help(direction == .horizontal
            ? ToolbarHelpText.splitHorizontal(ShortcutsStore.shared)
            : ToolbarHelpText.splitVertical(ShortcutsStore.shared))
        .accessibilityIdentifier(direction == .horizontal ? "toolbar.split-horizontal" : "toolbar.split-vertical")
        .disabled(windowRuntime.selectedSession == nil)
    }
}

/// The only toolbar reader of Bell Feed state and of the Toggle Bell Feed
/// binding, so a Feed change or rebinding re-renders this button rather than
/// `SessionDetailView.body`.
private struct BellFeedToolbarButton: View {
    let store: AppStateStore
    let windowID: WindowID
    @Binding var isShown: Bool

    var body: some View {
        Button {
            isShown = store.togglePopover(.bellFeed, isShown: isShown, on: windowID)
        } label: {
            Label(
                "Bell Feed",
                systemImage: store.bellFeed.unseenCount > 0 ? "bell.badge" : "bell"
            )
            .symbolRenderingMode(.hierarchical)
        }
        .help(ToolbarHelpText.bellFeed(ShortcutsStore.shared))
        .accessibilityIdentifier("toolbar.bell-feed")
        .popover(isPresented: $isShown, arrowEdge: .top) {
            BellFeedView(
                store: store,
                windowID: windowID,
                onJump: { entry in
                    isShown = false
                    store.jumpToBellEntry(entry)
                },
                onDismiss: { isShown = false }
            )
        }
    }
}
