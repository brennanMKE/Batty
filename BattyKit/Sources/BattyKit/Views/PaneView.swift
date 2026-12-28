// PaneView.swift

import AppKit
import GhosttyTerminal
import OSLog
import SlidingTabs
import SwiftUI
import UniformTypeIdentifiers

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "PaneView")


public struct PaneView: View {
    @Bindable public var pane: PaneRuntime
    @Bindable public var tree: SplitTree
    @Environment(\.appStateStore) private var appStore
    @Environment(\.windowID) private var windowID
    @Environment(\.themeChrome) private var themeChrome
    @Environment(\.windowIsSeeThrough) private var windowIsSeeThrough
    @Environment(\.spanningBackground) private var spanningBackground
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.paneAllottedSize) private var allottedSize
    @State private var bellFlashOpacity: Double = 0
    @State private var renamingTab: TabRuntime?
    @State private var backgroundTab: TabRuntime?
    @State private var renameDraft: String = ""
    @Environment(\.paneFrameTracker) private var paneFrameTracker
    @Environment(\.openSettings) private var openSettings
    @State private var frameOwner = UUID()
    @State private var paneCloseFailureMessage: String?
    @AppStorage(SettingsPreference.remoteTerminalsEnabledKey) private var remoteOptIn = false
    @AppStorage(RemoteCreateMemory.defaultServerPinKey) private var defaultServerPin = ""

    /// Header row height for both the terminal and non-terminal arms, pinned
    /// to match `SlidingTabBar`'s default `barHeight` (`SlidingTabs
    /// .SlidingTabBar.init(barHeight:)`) so both kinds' content starts at the
    /// same y (#0334 review).
    static let nonTerminalHeaderHeight: CGFloat = 36

    /// The `SplitTree.arrangement` this view was made with (`ArrangedFrame`).
    private let arrangement: Int

    public init(pane: PaneRuntime, tree: SplitTree, arrangement: Int) {
        self.pane = pane
        self.tree = tree
        self.arrangement = arrangement
    }

    private var isPaneFocused: Bool {
        tree.focusedPaneID == pane.id
    }

    private var hasSiblingPanes: Bool {
        tree.visiblePanes.count > 1
    }

    private var accentColor: Color {
        themeChrome?.accent ?? Color.accentColor
    }

    public var body: some View {
        // Single kind-switch at the top of body, per docs/pane-kinds.md §2.
        // Everything below it — the Tab bar, the ZStack of
        // TerminalPlaceholderViews, the terminal-specific `.task` wiring —
        // exists only in the `.terminal` arm. A non-terminal pane
        // must never reach TerminalPlaceholderView: its body unconditionally
        // calls TerminalHostStore.terminalView(for:windowID:), which lazily
        // spawns a PTY as a rendering side effect (docs/pane-kinds.md §2).
        Group {
            switch pane.kind {
            case .terminal:
                terminalBody
            case .gitStatus, .processStatus, .lmStudioDashboard, .systemMetrics, .logs, .storage, .unavailable:
                // #0314 merge: a single shared non-terminal arm for every
                // kind — `nonTerminalContent` (below) resolves which real
                // view (if any) to render via `pane.content`'s runtime
                // type, so a new kind's conformer landing doesn't need a
                // new case here, only a new branch in `nonTerminalContent`.
                nonTerminalBody
            }
        }
        // Hard-clamp to the size SplitLayout actually allotted this pane
        // *before* .clipped()/.overlay() run, so everything anchored to this
        // size — the focus-highlight overlay below in particular — cannot
        // draw past the real divider position (#0261). Non-terminal content
        // that reports a wider ideal size still relies on it. `allottedSize` is nil outside a
        // split (a single unsplit pane), so this is a no-op there.
        //
        // `.topLeading` (not the default `.center`) so any tab-strip
        // overflow clips off the trailing/bottom edges only, preserving
        // the leading (first / active) tabs — this matches the pre-fix
        // leading-anchored `SplitLayout.place(at: minX/minY)` behavior.
        .frame(width: allottedSize?.width, height: allottedSize?.height, alignment: .topLeading)
        // .clipped() keeps content wider than the pane out of the adjacent
        // pane, as in #0253. PaneTabStrip already bounds and scrolls the Tab
        // bar; view Panes still rely on this.
        //
        // Note: previously dimmed unfocused panes to 0.7 opacity here.
        // Removed in #0135 round 6 — explicit opacity puts each pane
        // body in an off-screen buffer, and the buffer edges between
        // adjacent .7-alpha siblings composite as thin vertical lines
        // at the pane boundaries. No opacity change here; .clipped() uses
        // a CALayer clip and does not introduce an off-screen buffer.
        .clipped()
        .overlay {
            PaneAccentStroke(color: accentColor, lineWidth: 2)
                .opacity((pane.activeTab?.isDragHovering ?? false) ? 1 : 0)
                .animation(.easeOut(duration: 0.12), value: pane.activeTab?.isDragHovering ?? false)
                .allowsHitTesting(false)
        }
        .overlay {
            PaneAccentStroke(color: accentColor, lineWidth: 2)
                .opacity(bellFlashOpacity)
                .allowsHitTesting(false)
        }
        .overlay {
            PaneAccentStroke(color: accentColor, lineWidth: 2)
                .opacity(hasSiblingPanes && isPaneFocused ? 0.6 : 0)
                .animation(.easeInOut(duration: 0.12), value: hasSiblingPanes && isPaneFocused)
                .allowsHitTesting(false)
        }
        .overlay(alignment: .bottomTrailing) {
            if let notice = pane.activeTab?.clipboardNotice ?? pane.activeTab?.remote?.visibleNotice {
                PaneNoticeView(notice: notice, paneID: pane.id)
                    .padding(10)
                    .allowsHitTesting(false)
            }
        }
        .overlay {
            let state = PaneSwapDragState.shared
            if state.isDragging,
               let sourceID = state.sourcePaneID,
               sourceID != pane.id,
               tree.root.findPane(id: sourceID) != nil {
                PaneSwapDropZone(pane: pane, tree: tree, accentColor: accentColor)
            }
        }
        .animation(.easeInOut(duration: 0.12), value: isPaneFocused)
        .background {
            // Writes go to the unobserved tracker only, so a resize
            // invalidates no body. The per-instance owner token keeps a
            // split's rebuilt PaneView from losing its entry when the old
            // instance's onDisappear runs after the new one recorded.
            let tracker = paneFrameTracker
            let paneID = pane.id
            let owner = frameOwner
            Color.clear
                .onGeometryChange(for: ArrangedFrame.self, of: { [arrangement] in
                    ArrangedFrame(frame: $0.frame(in: .named("session")), arrangement: arrangement)
                }) {
                    tracker?.record($0.frame, for: paneID, arrangement: $0.arrangement, owner: owner)
                }
                .onDisappear { tracker?.remove(paneID: paneID, owner: owner) }
        }
        .sheet(item: $renamingTab) { tab in
            RenameTabSheet(
                title: $renameDraft,
                placeholder: tab.terminalTitle,
                onCommit: {
                    guard renamingTab != nil else { return }
                    let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    let prior = tab.titleOverride
                    tab.commitRename(trimmed.isEmpty ? nil : trimmed)
                    logger.info("tab-rename: commit tab=\(tab.id, privacy: .public) prior=\(prior ?? "nil", privacy: .public) new=\(tab.titleOverride ?? "nil", privacy: .public)")
                    // An empty commit clears the override the same way Reset
                    // Title does — resume auto-naming immediately rather than
                    // waiting for the next cwd change to notice.
                    appStore?.updateTabAutoName(for: tab)
                    renamingTab = nil
                },
                onCancel: { renamingTab = nil }
            )
        }
        .sheet(item: $backgroundTab) { tab in
            if let store = appStore {
                BackgroundOverrideSettingsView(
                    isPresented: Binding(get: { backgroundTab != nil }, set: { if !$0 { backgroundTab = nil } }),
                    target: tab,
                    scope: .tab(tab),
                    appWide: store.backgroundGate.settings(),
                    importer: store.backgroundImageImporter,
                    images: store.backgroundImages
                )
            }
        }
    }

    /// Byte-for-byte the pre-#0315 `body` — the Tab bar plus the `ZStack` of
    /// `TerminalPlaceholderView`s and their terminal-specific event wiring —
    /// moved unchanged into the `.terminal` arm of the kind-switch above,
    /// per `docs/pane-kinds.md` §2.
    @ViewBuilder
    private var terminalBody: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                PaneTabStrip(
                    pane: pane,
                    activeID: activeIDBinding,
                    onAdd: { addTabFromPlus() },
                    addMenuItems: Self.plusMenuItems(appStore: appStore, paneID: pane.id, optIn: remoteOptIn)
                ) { tab, isActive, chipWidth in
                    let effect = closeEffect(of: tab)
                    BattyTabChip(
                        title: chipTitle(for: tab),
                        isActive: isActive,
                        isPaneFocused: isPaneFocused,
                        hasUnseen: tab.unseenBellCount > 0,
                        onClose: {
                            if let appStore {
                                appStore.closeTab(id: tab.id, asShown: effect)
                            } else {
                                pane.removeTab(id: tab.id)
                            }
                        },
                        startupWaiting: startupWaiting(for: tab),
                        onRunStartupCommand: { tab.runWaitingStartupCommand() },
                        onDismissStartupCommand: { tab.dismissWaitingStartupCommand() },
                        startupNotRun: tab.startupCommandNotRun,
                        onCopyStartupNotRun: { tab.copyStartupCommandNotRun() },
                        onDismissStartupNotRun: { tab.dismissStartupCommandNotRun() },
                        remoteIndicator: tab.remote?.chipIndicator(title: chipTitle(for: tab), closeEffect: effect),
                        glyphPulse: tab.remote?.glyphPulse ?? 0,
                        readOnlyHint: tab.remote?.readOnlyHintVisible ?? false,
                        requestHelp: tab.remote.map { RemoteTabStatusText.requestMark(server: $0.server.name) },
                        onReviewRequest: reviewRequest(for: tab)
                    )
                    .frame(width: chipWidth)
                    .accessibilityIdentifier("tab-chip.\(chipTitle(for: tab))")
                    .contextMenu { tabContextMenu(for: tab) }
                    // One popover for both kinds: two popover modifiers on
                    // one view don't work reliably.
                    .popover(item: chipQuestionBinding(for: tab), arrowEdge: .bottom) { question in
                        switch question {
                        case .link(let offer):
                            RemoteLinkOfferView(offer: offer, paneID: pane.id) { open in
                                tab.remote?.resolveLinkOffer(offer.id, open: open)
                            }
                        case .request(let offer):
                            RemoteRequestQuestionView(offer: offer, paneID: pane.id) { allowed in
                                if allowed {
                                    tab.remote?.requestOffers.allow(offer.id)
                                } else {
                                    tab.remote?.requestOffers.decline(offer.id)
                                }
                            }
                        }
                    }
                }

                if hasSiblingPanes {
                    paneDragHandle
                        .padding(.trailing, 8)
                }
                paneEyeButton
            }
            .background(themeChrome?.chromeBackground ?? Color.clear)
            .background(WindowSeeThrough.chromeBacking(
                isSeeThrough: windowIsSeeThrough || spanningBackground != nil,
                windowBackground: themeChrome?.windowBackground
            ))

            // Laid out, not overlaid, so the terminal's frame makes room. In a
            // live Tab that resizes the terminal on its server, so only a
            // sentence after a reconnect, or that the startup command didn't
            // run, shows there; anything that can come and
            // go with the link is a notice over the terminal.
            if let remote = pane.activeTab?.remote, let text = remote.stripText {
                RemoteStatusStrip(text: text, paneID: pane.id, showsAll: remote.stripShowsAll, detail: remote.stripDetail)
            }

            ZStack {
                ForEach(pane.tabs) { tab in
                    TerminalPlaceholderView(
                        tab: tab,
                        paneID: pane.id,
                        isPaneFocused: isPaneFocused,
                        arrangement: arrangement
                    )
                        .allowsHitTesting(tab.id == pane.activeTabID)
                        // Deliberately NO .onChange(of: tab.terminal.isFocused)
                        // model write here. libghostty flips isFocused on
                        // existing surfaces during surface creation (#0230
                        // trace), so a model write keyed on that flip cannot
                        // distinguish a user click from churn — it reverted
                        // focus after every split and was the feedback-loop
                        // edge behind #0229's crash. The AppKit-initiated
                        // direction is written by TerminalClickFocusMonitor;
                        // the model-initiated direction by
                        // WindowRuntime.requestTerminalFocus. See
                        // docs/swiftui-observation-rules.md.
                        .task(id: tab.id) { [appStore, pane, tab] in
                            // The Tab's end, folder and alerts are connected
                            // where the Tab is made (`SplitTree.terminalWirer`),
                            // since a hidden Pane has no view (#1151).
                            if appStore == nil {
                                let tabID = tab.id
                                tab.terminal.onClose = { [weak pane] _ in pane?.removeTab(id: tabID) }
                            }
                            // Route clipboard confirmations through the read
                            // Setting, then the Session. Requests held before
                            // this runs are routed now. Without a store
                            // (previews, tests) deny rather than hold.
                            if let appStore {
                                appStore.wireClipboardConfirmation(for: tab)
                            } else {
                                tab.terminalDelegate.onClipboardReadConfirmationRequest = { _, decide in decide(false) }
                            }
                            // Initial resolve in case the surface reported its cwd
                            // before the callback was set.
                            tab.syncWorkingDirectoryFromTerminal()
                            appStore?.handleWorkingDirectoryChange(forTabID: tab.id)
                            appStore?.updateTabAutoName(for: tab)
                        }
                }
            }
            // No fill here: the terminal host is behind every Pane, so one
            // covers the terminal. `SessionDetailView` paints what shows
            // around an observer's letterboxed grid.
            .onChange(of: pane.tabs.map(\.bellCount).reduce(0, +)) { _, _ in
                triggerBellFlash()
            }
        }
    }

    /// The setter runs on a dismissal (click outside, Escape), so its write
    /// comes from that event. It names the question this binding was made
    /// for, so a popover that closes late can't answer the next one.
    private func chipQuestionBinding(for tab: TabRuntime) -> Binding<RemoteChipQuestion?> {
        let shown = tab.remote?.chipQuestion
        return Binding(
            get: { tab.remote?.chipQuestion },
            set: { question in
                if question == nil, let shown { tab.remote?.dismissChipQuestion(shown) }
            }
        )
    }

    /// Opens the question of the Tab's waiting request; nil without one.
    private func reviewRequest(for tab: TabRuntime) -> (() -> Void)? {
        guard let remote = tab.remote, remote.requestOffers.offer != nil else { return nil }
        return { remote.openRequestQuestion() }
    }

    /// Non-terminal pane body (#0315): no Tab bar, no `TerminalPlaceholderView`
    /// — a provisional placeholder stands in for the (not yet approved)
    /// concrete view design, for every kind that has no conformer yet (see
    /// `nonTerminalContent` below for which do). `docs/pane-kinds.md` §2
    /// moves the Tab bar into the `.terminal` arm, which took
    /// `paneDragHandle`/`paneEyeButton` with it; both are re-hosted in this
    /// header so a non-terminal pane keeps a mouse-reachable swap handle
    /// and hide button, matching every design doc under `docs/design/`
    /// that assumes this relocation.
    ///
    /// Fixes landing here for #0334, closing the gaps `PaneContentPlaceholderView`'s
    /// own doc comment recorded as known at #0315 review time:
    /// - **Click-to-focus.** A terminal pane gets focus for free from the
    ///   terminal surface's own AppKit click handling
    ///   (`TerminalClickFocusMonitor` → `appStore.focusPane(containingTabID:)`);
    ///   nothing analogous exists for plain SwiftUI content, so this arm
    ///   needs its own tap target — `docs/pane-kinds.md` §3's Item-by-item
    ///   table names this exact affordance ("a plain SwiftUI
    ///   `.onTapGesture`/button action"). Event-origin write, safe per
    ///   `docs/swiftui-observation-rules.md`.
    /// - **Opaque fill, not just a correctly-sized frame (#0334 review
    ///   round 1).** `PaneContentPlaceholderView` already carries
    ///   `.frame(maxWidth: .infinity, maxHeight: .infinity)`, and this
    ///   VStack's header row is horizontally greedy via its
    ///   `Spacer(minLength: 0)` between the close button and the
    ///   drag-handle/eye-button cluster — both children were already fully
    ///   flexible, so the geometry was never the defect. A terminal pane's
    ///   visible fill isn't SwiftUI at all: `TerminalPlaceholderView` is a
    ///   `Color.clear` geometry probe, and the opaque themed fill comes
    ///   from the AppKit `AppTerminalView` placed at its reported frame
    ///   (`docs/view-hierarchy.md`). A non-terminal pane has no such AppKit
    ///   layer, so without its own opaque background it sits transparent
    ///   next to an opaque sibling and reads as not occupying its region —
    ///   the actual "does not fill its allotted split area" symptom. Fixed
    ///   by painting an opaque background across the whole VStack, not just
    ///   behind the header row. `themeChrome?.chromeBackground` is `Color?`
    ///   and is `nil` whenever no Ghostty theme has resolved
    ///   (`ChromePalette.default.chromeBackground` is `nil`), so the
    ///   fallback is `Color(nsColor: .windowBackgroundColor)` — the same
    ///   fallback `paneDragPreview` already uses below — not `Color.clear`,
    ///   which would silently reproduce the original transparent-pane
    ///   symptom on an unthemed session (#0334 review round 3).
    /// - **Header height parity.** `SlidingTabBar`'s default `barHeight` is
    ///   36pt (`SlidingTabs.SlidingTabBar.init(barHeight:)`); this header
    ///   was previously sized only by its 22pt icon buttons, so a
    ///   non-terminal pane's content started ~14pt higher than a terminal
    ///   sibling's. `Self.nonTerminalHeaderHeight` pins it to the same 36pt.
    private var nonTerminalBody: some View {
        nonTerminalShell {
            nonTerminalContent
        }
    }

    /// The pane-level chrome every non-terminal kind shares: the header
    /// row (close button, drag handle, and hide/eye button — the drag
    /// handle and eye button re-hosted here per #0334 since the tab bar
    /// that used to carry them is terminal-only now; the close button
    /// added per #0378), the themed background, solid unless the Session has a
    /// picture (`ViewPaneFill`), and click-to-focus.
    /// `content()` is the one thing that varies per kind.
    @ViewBuilder
    private func nonTerminalShell<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        let color = themeChrome?.chromeBackground ?? Color(nsColor: .windowBackgroundColor)
        let fill = ViewPaneFill(spanning: spanningBackground, reduceTransparency: reduceTransparency)
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                paneCloseButton
                if let server = pane.source.server {
                    remoteHeader(server)
                }
                Spacer(minLength: 0)
                if hasSiblingPanes {
                    paneDragHandle
                        .padding(.trailing, 8)
                }
                paneEyeButton
            }
            .frame(maxWidth: .infinity)
            .frame(height: Self.nonTerminalHeaderHeight)
            .background(fill.showsPicture ? color : .clear)
            .modifier(ReadFromContextMenu(items: readFromItems) { source in
                appStore?.readFrom(paneID: pane.id, source: source)
            })

            if let text = remoteViewStripText {
                RemoteStatusStrip(text: text, paneID: pane.id)
            }

            // minWidth 0 keeps the content's intrinsic width out of the
            // shell's own width, so over-wide content is clipped here
            // instead of stretching the chrome row past the Pane.
            content()
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .topLeading)
                .clipped()
                .environment(\.viewShowsPicture, fill.showsPicture)
        }
        .background(color.opacity(fill.opacity))
        .contentShape(Rectangle())
        .onTapGesture {
            appStore?.focusPane(id: pane.id)
        }
        .alert("Pane Couldn’t Be Closed", isPresented: paneCloseFailureBinding) {
            Button("OK") {}
        } message: {
            Text(paneCloseFailureMessage ?? "")
        }
    }

    /// A view Pane that reads a server shows only the `network` glyph in its
    /// own header; *on cameron* is its tooltip and accessibility label.
    /// Nothing goes in the Sidebar row, toolbar or menu bar.
    private func remoteHeader(_ server: RemoteServerRef) -> some View {
        let label = RemoteViewStatusText.header(server: server.name)
        return Image(systemName: "network")
            .font(.system(size: 11))
            .foregroundStyle(themeChrome?.chromeMutedForeground ?? Color.secondary)
            .padding(.horizontal, 4)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .help(label)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(label))
            .accessibilityIdentifier("pane-remote-header.\(pane.id)")
    }

    /// The header's Read from items; empty (no context menu) unless the
    /// remote views gate is open and this kind can switch. A pure read:
    /// `remoteOptIn` and `defaultServerPin` re-render on their own changes,
    /// and the directory is observable.
    private var readFromItems: [ReadFromMenu.Item] {
        guard let appStore else { return [] }
        let servers = appStore.remoteServerDirectory.servers
        let gateOpen = remoteOptIn && SettingsPreference.remoteViewsEnabled(flags: appStore.featureFlags, defaults: appStore.preferences, hasPairedServer: !servers.isEmpty)
        return ReadFromMenu.items(kind: pane.kind, current: pane.source, gateOpen: gateOpen, servers: servers, defaultPin: defaultServerPin.isEmpty ? nil : defaultServerPin,
                                  processTarget: (pane.content as? ProcessStatusPaneContent)?.target,
                                  isDevServerPane: pane.kind == .processStatus && appStore.isDevServerProcessStatusPane(pane.id))
    }

    /// The strip line for a view Pane that reads a server and isn't live.
    private var remoteViewStripText: String? {
        guard let reporting = pane.content as? any RemoteViewStatusReporting,
              let server = reporting.server, let status = reporting.remoteStatus else { return nil }
        return RemoteViewStatusText.strip(status, server: server.name)
    }

    /// The non-terminal kind's real content, where one has landed
    /// (`.systemMetrics`, #0314; `.lmStudioDashboard`, #0313;
    /// `.processStatus`, #0305; `.gitStatus`, #0304; a Git Status or
    /// Process Status Pane split from a remote Tab, #0863) —
    /// `PaneContentPlaceholderView` otherwise, for any kind whose visual
    /// design isn't approved/implemented yet (none, at the time of
    /// writing — every `PaneContentKind` case has a real conformer).
    /// `pane.content`'s type is cast, not switched on `pane.kind`
    /// directly, so a kind whose conformer hasn't landed yet falls back
    /// to the placeholder automatically rather than needing its own
    /// branch added here first.
    @ViewBuilder
    private var nonTerminalContent: some View {
        if let systemMetricsContent = pane.content as? SystemMetricsPaneContent {
            SystemMetricsPaneView(content: systemMetricsContent)
        } else if let lmStudioContent = pane.content as? LMStudioDashboardPaneContent {
            LMStudioDashboardView(content: lmStudioContent)
        } else if let processStatusContent = pane.content as? ProcessStatusPaneContent {
            // #0305: the real designed view, replacing #0315's
            // provisional placeholder now that the design is approved.
            ProcessStatusPaneView(content: processStatusContent, tree: tree)
        } else if let gitStatusContent = pane.content as? GitStatusPaneContent {
            GitStatusPaneView(content: gitStatusContent)
        } else if let logsContent = pane.content as? LogsPaneContent {
            LogsPaneView(content: logsContent)
        } else if let storageContent = pane.content as? StoragePaneContent {
            StoragePaneView(content: storageContent)
        } else if let unavailable = pane.content as? RemoteViewUnavailablePaneContent {
            RemoteViewUnavailableView(content: unavailable)
        } else if let restoring = pane.content as? RemoteViewRestoringPaneContent {
            RemoteViewRestoringView(content: restoring, serverName: pane.source.server?.name ?? RemoteServerRef.placeholderName)
        } else if pane.kind == .unavailable {
            UnavailableViewPaneView(kindName: (pane.content as? UnavailableViewPaneContent)?.kindName ?? "")
        } else {
            PaneContentPlaceholderView(kind: pane.kind)
        }
    }

    @ViewBuilder
    private var paneDragHandle: some View {
        // Drag source for #0127 pane swap — handle lives here, on the far-right
        // of the tab bar, rather than on the SlidingTabBar itself because the
        // bar's own per-chip tap/drag gestures win SwiftUI's priority race
        // and the outer .onDrag on the container never fires.
        Image(systemName: "squareshape.split.2x2.dotted.inside")
            .symbolRenderingMode(.hierarchical)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .frame(width: 22, height: 22)
            .contentShape(Rectangle())
            .help("Drag to swap with another pane")
            .accessibilityLabel("Pane drag handle")
            .accessibilityIdentifier("pane-drag-handle.\(pane.id.uuidString)")
            .onHover { hovering in
                if hovering {
                    NSCursor.openHand.push()
                } else {
                    NSCursor.pop()
                }
            }
            .onDrag {
                logger.info("pane-swap: onDrag closure fired pane=\(pane.id, privacy: .public)")
                PaneSwapDragState.shared.startDrag(from: pane.id)
                return NSItemProvider(object: pane.id.uuidString as NSString)
            } preview: {
                paneDragPreview
            }
    }

    /// Eye button that hides the pane. Disabled when this is the last visible
    /// pane in the session (enforces the ≥1 visible pane invariant). Routes
    /// through AppStateStore → WindowRuntime so TerminalHostStore is always
    /// driven. Event-origin (button tap) — safe per
    /// `docs/swiftui-observation-rules.md`.
    @ViewBuilder
    private var paneEyeButton: some View {
        Button {
            guard let appStore else { return }
            appStore.hidePane(id: pane.id)
        } label: {
            Image(systemName: "eye.slash")
                .symbolRenderingMode(.hierarchical)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 22, height: 22)
        }
        .buttonStyle(.borderless)
        .help("Hide pane")
        .disabled(tree.visiblePanes.count <= 1)
        .padding(.trailing, 4)
        .accessibilityIdentifier("pane-eye-button.\(pane.id.uuidString)")
    }

    /// Testable seam for `paneCloseButton`'s routing decision. The button
    /// action calls this instead of `AppStateStore.closeNonTerminalPane(id:)`
    /// directly so a unit test
    /// (`RemoveSessionWatchEventTests.paneViewPerformPaneCloseEmitsWithFromCliFalseWhenItEmptiesTheSession`)
    /// can drive the exact call the button makes and catch a regression to
    /// `AppStateStore.closePane(id:)` — the XPC verb whose `fromCli: true`
    /// this whole path exists to avoid. That regression shipped once with
    /// the full suite green, because nothing reached through the view
    /// layer to the store call the button actually makes. Mirrors
    /// `truncate(_:limit:)` above as a `static`, `@testable`-reachable
    /// extraction of view-action logic.
    static func performPaneClose(paneID: UUID, in store: AppStateStore) -> PaneCloseOutcome {
        store.closeNonTerminalPane(id: paneID)
    }

    @ViewBuilder
    private var paneCloseButton: some View {
        Button {
            guard let appStore else { return }
            let outcome = Self.performPaneClose(paneID: pane.id, in: appStore)
            switch outcome {
            case .closed:
                break
            case .unknownPane:
                paneCloseFailureMessage = String(localized: "This Pane no longer exists.")
            case .needsConfirmation:
                // Unreachable for a non-terminal Pane, both today and by
                // design: `.needsConfirmation` fires only when a Tab's
                // `TabRuntime.needsConfirmClose` is true (the terminal's
                // own signal, or a Batty-tracked command still running)
                // (`WindowRuntime.closePane`), and every non-terminal
                // `PaneRuntime` holds one structural, otherwise-inert Tab
                // that never spawns a PTY (`PaneRuntime.kind`'s doc
                // comment) — there is no live process for this Pane kind
                // to ever need confirmation about. Handled defensively
                // (the switch is exhaustive) with a message that doesn't
                // assert the impossible "running process" claim, rather
                // than routing into the Tab-granularity confirm/cancel
                // flow (`WindowRuntime.pendingCloseRequest`), which has no
                // whole-pane case and nothing to confirm here anyway.
                paneCloseFailureMessage = String(localized: "This Pane can’t be closed right now.")
            case .refusedLastPane:
                // Unreachable from this button specifically: `closeNonTerminalPane`
                // always passes `refuseIfAppsLastPane: false` (#0334's
                // contract — matching ⌘W on a non-terminal pane, which
                // must be able to close the app's last pane), so this case
                // can never fire here. Kept, not deleted, because the
                // switch must stay exhaustive over `PaneCloseOutcome` and
                // because `WindowRuntime.closeNonTerminalPane`'s own doc
                // comment already documents this exact "can't happen with
                // refuseIfAppsLastPane: false" shape as expected, not a
                // defect.
                paneCloseFailureMessage = String(localized: "The app’s last Pane cannot be closed from this control.")
            }
            // Matches WindowRuntime.closeNonTerminalPane's own logging
            // precedent (#0334) — logging any non-.closed outcome here
            // means this button can never become a silent no-op either,
            // today or if .needsConfirmation ever becomes reachable.
            if outcome != .closed {
                logger.notice("paneCloseButton: pane=\(pane.id, privacy: .public) outcome=\(String(describing: outcome), privacy: .public), expected .closed")
            }
        } label: {
            Image(systemName: "xmark")
                .symbolRenderingMode(.hierarchical)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 22, height: 22)
        }
        .buttonStyle(.borderless)
        .help("Close pane")
        .accessibilityLabel("Close pane")
        .padding(.leading, 4)
        .accessibilityIdentifier("pane-close-button.\(pane.id.uuidString)")
    }

    private var paneCloseFailureBinding: Binding<Bool> {
        Binding(
            get: { paneCloseFailureMessage != nil },
            set: { isPresented in
                if !isPresented {
                    paneCloseFailureMessage = nil
                }
            }
        )
    }

    private var paneDragPreview: some View {
        // A non-terminal pane's activeTab is a structural placeholder
        // PaneView never renders (PaneRuntime.kind's doc comment) — its
        // chip title (e.g. "Tab") is not a meaningful drag-preview label,
        // so label from the kind instead (#0315 review round 1, finding 3).
        let title = pane.kind == .terminal
            ? (pane.activeTab.map { chipTitle(for: $0) } ?? "Pane")
            : pane.kind.displayName
        return PaneDragPreview(
            title: title,
            fill: themeChrome?.chromeBackground ?? Color(nsColor: .windowBackgroundColor),
            textColor: themeChrome?.chromeForeground ?? Color.primary,
            accent: accentColor,
            paneID: pane.id,
            tracker: paneFrameTracker
        )
    }

    @ViewBuilder
    private func tabContextMenu(for tab: TabRuntime) -> some View {
        if let review = reviewRequest(for: tab) {
            Button("Review Request\u{2026}", action: review)
                .accessibilityIdentifier("tab-context.review-request")
            Divider()
        }
        if let remote = tab.remote {
            if let subtitle = remote.statusSubtitle {
                // A disabled Button's second Text renders as the menu item's subtitle.
                Button {} label: {
                    Text(remote.statusLine)
                    Text(subtitle)
                }
                .disabled(true)
                .accessibilityIdentifier("tab-context.status")
            } else {
                Text(remote.statusLine)
                    .accessibilityIdentifier("tab-context.status")
            }
            let controlTitle = appStore?.remoteTabOffers(for: tab).controlTitle
            switch appStore?.remoteControlAction(for: tab) {
            case .takeControl?:
                Button(controlTitle ?? RemoteTabControl.Action.takeControl.title) { appStore?.performRemoteControl(.takeControl, tabID: tab.id) }
                    .accessibilityIdentifier("tab-context.take-control")
            case .observeOnly?:
                Button(controlTitle ?? RemoteTabControl.Action.observeOnly.title) { appStore?.performRemoteControl(.observeOnly, tabID: tab.id) }
                    .accessibilityIdentifier("tab-context.observe-only")
            case nil:
                EmptyView()
            }
            if remote.observedSlot != nil, let appStore, appStore.startMyOwnTarget(tabID: tab.id) != nil {
                Button("Start My Own") { appStore.startMyOwnTerminal(tabID: tab.id) }
                    .accessibilityIdentifier("tab-context.start-my-own")
                    .disabled(!RemoteTerminalsMenu.canCreate(on: remote.server.pin, state: appStore.remoteMenuState()))
            }
            if remote.canRetry {
                Button(remote.retryTitle) { appStore?.retryRemoteTab(tabID: tab.id) }
                    .accessibilityIdentifier("tab-context.try-again")
                if let appStore, let remedy = appStore.remoteTabOffers(for: tab).remedy {
                    Button(remedy.title) { appStore.performRemoteRemedy(tabID: tab.id, openSettings: { openSettings() }) }
                        .accessibilityIdentifier("tab-context.remedy")
                }
            }
            if let appStore, let session = appStore.canStartAgain(from: tab) {
                Button("Start Project Again") { ProjectOpenPresenter.startAgain(sessionID: session.id, in: appStore) }
            }
            if let appStore, case let offers = appStore.remoteTabOffers(for: tab), offers.restart {
                Button(offers.restartTitle) { ProjectOpenPresenter.restart(tabID: tab.id, in: appStore) }
                    .accessibilityIdentifier("tab-context.restart")
            }
            if appStore?.remoteTabOffers(for: tab).forget == true {
                Button("Forget") { Task { await appStore?.forgetRemoteTab(tabID: tab.id) } }
                    .accessibilityIdentifier("tab-context.forget")
            }
            Divider()
        }
        if startupWaiting(for: tab) != nil {
            Text(BattyTabChip.startupWaitingFolderNote)
            Button("Run Startup Command Now") { tab.runWaitingStartupCommand() }
            Button("Dismiss Startup Command") { tab.dismissWaitingStartupCommand() }
            Divider()
        }
        if let notRun = tab.startupCommandNotRun {
            Text(notRun.help)
            Text(notRun.command)
            Button("Copy Startup Command") { tab.copyStartupCommandNotRun() }
            Button("Dismiss") { tab.dismissStartupCommandNotRun() }
            Divider()
        }
        Button("Rename…") {
            renameDraft = tab.titleOverride ?? ""
            if let windowID { appStore?.sheetOpens(on: windowID) }
            renamingTab = tab
        }
        Button("Reset Title") {
            logger.info("tab-rename: reset tab=\(tab.id, privacy: .public) prior=\(tab.titleOverride ?? "nil", privacy: .public)")
            tab.commitRename(nil)
            // Auto-naming resumes immediately rather than waiting for the
            // next cwd change to notice the override is gone.
            appStore?.updateTabAutoName(for: tab)
        }
        .disabled(tab.titleOverride == nil)

        if appStore != nil {
            Divider()

            Button("Background\u{2026}") {
                if let windowID { appStore?.sheetOpens(on: windowID) }
                backgroundTab = tab
            }
            Button("Clear Background") {
                tab.setBackgroundOverride(nil)
            }
            .disabled(tab.backgroundOverride == nil)
        }

        Divider()

        Button("Duplicate Tab") {
            if tab.isRemote {
                appStore?.duplicateRemoteTab(tabID: tab.id)
            } else {
                addTabFocusingPane(inheritingCWDFrom: tab)
            }
        }
        .disabled(tab.remote.map { remote in
            !(appStore.map { RemoteTerminalsMenu.canCreate(on: remote.server.pin, state: $0.remoteMenuState()) } ?? false)
        } ?? false)

        Divider()

        let effect = closeEffect(of: tab)
        Button(WindowRuntime.closeTitle(for: effect)) {
            if let appStore {
                appStore.closeTab(id: tab.id, asShown: effect)
            } else {
                pane.removeTab(id: tab.id)
            }
        }
        if effect == .ends {
            Button(ShortcutAction.disconnectRemoteTab.displayName) {
                if appStore?.disconnectTab(id: tab.id) != true { NSSound.beep() }
            }
            .accessibilityIdentifier("tab-context.disconnect")
        }
        Button("Close Other Tabs") {
            if let appStore {
                appStore.requestCloseOtherTabs(paneID: pane.id, keepingTabID: tab.id)
            } else {
                pane.closeOtherTabs(keeping: tab.id)
            }
        }
        .disabled(pane.tabs.count < 2)
        if let remote = tab.remote, remote.canEndRemoteTerminal, effect != .ends {
            Divider()
            Button(ShortcutAction.endRemoteTerminal.displayName) {
                if appStore?.requestEndRemoteTerminal(tabID: tab.id) == nil { NSSound.beep() }
            }
            .accessibilityIdentifier("tab-context.end-remote-terminal")
        }
    }

    private func closeEffect(of tab: TabRuntime) -> RemoteCloseEffect {
        appStore?.closeEffect(of: tab) ?? .onlyCloses
    }

    private func startupWaiting(for tab: TabRuntime) -> StartupCommandWaiting? {
        return tab.startupCommandWaiting
    }

    /// The Tab bar +'s context menu: New Tab and a one-step New Remote
    /// Terminal in this Pane, only while the remote gate is open; otherwise
    /// none, so a right-click does nothing. Pure: the actions run on click.
    static func plusMenuItems(appStore: AppStateStore?, paneID: UUID, optIn: Bool) -> [SlidingTabBarAddMenuItem] {
        guard let appStore else { return [] }
        let directory = appStore.remoteServerDirectory
        guard RemoteTerminalsMenu.isVisible(flags: appStore.featureFlags, optIn: optIn, servers: directory.servers) else { return [] }
        let canCreate = !RemoteTerminalsMenu.createServers(directory.servers, denied: directory.createDenied).isEmpty
        return [
            SlidingTabBarAddMenuItem(
                id: "newTab",
                title: String(localized: "New Tab", comment: "Tab bar + context menu: add a local Tab"),
                accessibilityIdentifier: "tab-bar-plus.newTab"
            ) { [weak appStore] in
                appStore?.addTabFromTabBarPlus(paneID: paneID, optionHeld: false)
            },
            SlidingTabBarAddMenuItem(
                id: "createRemoteTerminal",
                title: String(localized: "New Remote Terminal", comment: "Tab bar + context menu: create a remote terminal in this Pane at once"),
                systemImage: "network",
                isEnabled: canCreate,
                accessibilityIdentifier: "tab-bar-plus.createRemoteTerminal"
            ) { [weak appStore] in
                if appStore?.createRemoteTerminal(paneID: paneID) == .unavailable {
                    NSSound.beep()
                }
            },
        ] + newLocalTabItem(appStore: appStore, paneID: paneID)
    }

    /// Offered only in a Session whose Project opens on a server, where
    /// New Tab makes a remote one.
    private static func newLocalTabItem(appStore: AppStateStore, paneID: UUID) -> [SlidingTabBarAddMenuItem] {
        guard let (window, session) = appStore.locate(paneID: paneID), session.remoteHome != nil else { return [] }
        return [
            SlidingTabBarAddMenuItem(
                id: "newLocalTab",
                title: String(localized: "New Local Tab", comment: "Tab bar + context menu: add a Tab on this Mac in a Session whose Project opens on a server"),
                systemImage: "laptopcomputer",
                accessibilityIdentifier: "tab-bar-plus.newLocalTab"
            ) { [weak appStore, weak window] in
                guard let window else { return }
                appStore?.newLocalTab(in: window, paneID: paneID)
            },
        ]
    }

    /// The Button action runs inside the click's event dispatch, so the
    /// current modifier state is what the user held when clicking.
    private func addTabFromPlus() {
        guard let appStore else {
            addTabFocusingPane(inheritingCWDFrom: pane.activeTab)
            return
        }
        let optionHeld = NSEvent.modifierFlags.intersection(.deviceIndependentFlagsMask).contains(.option)
        appStore.addTabFromTabBarPlus(paneID: pane.id, optionHeld: optionHeld)
    }

    private func addTabFocusingPane(inheritingCWDFrom source: TabRuntime?) {
        if let appStore {
            appStore.addTab(toPaneID: pane.id, inheritingCWDFrom: source)
        } else {
            if tree.focusedPaneID != pane.id { tree.focusedPaneID = pane.id }
            pane.addTab(inheritingCWDFrom: source)
        }
    }

    private var activeIDBinding: Binding<UUID?> {
        Binding(
            get: { pane.activeTabID },
            set: { newValue in
                if let newValue { pane.activeTabID = newValue }
                if let appStore {
                    appStore.focusPane(id: pane.id)
                } else {
                    tree.focusedPaneID = pane.id
                }
            }
        )
    }

    static func truncate(_ title: String, limit: Int) -> String {
        guard limit > 1, title.count > limit else { return title }
        let keep = limit - 1
        let head = keep / 2
        let tail = keep - head
        let prefix = title.prefix(head)
        let suffix = title.suffix(tail)
        return "\(prefix)…\(suffix)"
    }

    private func triggerBellFlash() {
        bellFlashOpacity = 1
        withAnimation(.easeOut(duration: 1.0)) {
            bellFlashOpacity = 0
        }
    }

    private func chipTitle(for tab: TabRuntime) -> String {
        TabTitleFormatter.chipTitle(for: tab)
    }
}

/// Transparent drop zone that appears over non-source panes during a pane-swap
/// drag. Only exists while a drag is active, so the terminal NSView receives
/// file drops unimpeded in the normal (no-drag) state.
///
/// `.onDrop` is safe here because this view only exists when a pane-swap drag
/// is already in progress — the user is dragging a pane handle, not a Finder
/// file, so blocking other drop types is acceptable for the duration.
private struct PaneSwapDropZone: View {
    let pane: PaneRuntime
    @Bindable var tree: SplitTree
    let accentColor: Color
    @State private var isTargeted = false

    var body: some View {
        Color.clear
            .contentShape(Rectangle())
            .accessibilityIdentifier("pane-drop-zone.\(pane.id.uuidString)")
            .onAppear {
                logger.debug("pane-swap: drop-zone mounted pane=\(pane.id, privacy: .public)")
            }
            .onDisappear {
                logger.debug("pane-swap: drop-zone unmounted pane=\(pane.id, privacy: .public)")
            }
            .onDrop(of: [.plainText], isTargeted: $isTargeted) { providers in
                defer { PaneSwapDragState.shared.endDrag(trigger: .dropDefer) }
                let targetID = pane.id
                let providerCount = providers.count
                providers.first?.loadDataRepresentation(
                    forTypeIdentifier: UTType.plainText.identifier
                ) { data, _ in
                    guard let data else {
                        logger.notice("pane-swap: drop on=\(targetID, privacy: .public) providers=\(providerCount, privacy: .public) load=failed")
                        return
                    }
                    guard let idString = String(data: data, encoding: .utf8) else {
                        logger.notice("pane-swap: drop on=\(targetID, privacy: .public) providers=\(providerCount, privacy: .public) load=not-utf8")
                        return
                    }
                    guard let sourceID = UUID(uuidString: idString) else {
                        logger.notice("pane-swap: drop on=\(targetID, privacy: .public) providers=\(providerCount, privacy: .public) load=not-a-uuid")
                        return
                    }
                    guard sourceID != targetID else {
                        logger.info("pane-swap: drop on=\(targetID, privacy: .public) source=\(sourceID, privacy: .public) swap=false reason=self-drop")
                        return
                    }
                    DispatchQueue.main.async {
                        logger.info("pane-swap: swap source=\(sourceID, privacy: .public) target=\(targetID, privacy: .public)")
                        withAnimation(.spring(response: 0.32, dampingFraction: 0.78)) {
                            tree.swapPanes(id: sourceID, with: targetID)
                        }
                    }
                }
                return true
            }
            .overlay {
                PaneAccentStroke(color: accentColor, lineWidth: 3)
                    .opacity(isTargeted ? 1 : 0)
                    .animation(.easeOut(duration: 0.1), value: isTargeted)
                    .allowsHitTesting(false)
            }
    }
}

/// Deliberately provisional stand-in for a non-terminal pane's real
/// content (#0315). No concrete view kind ships in this issue — #0304's
/// Git Status view and its siblings each have their own design doc under
/// `docs/design/`, none of which is approved yet (#0301's design-first
/// gate). This view exists solely so `batty pane split --view <kind>`
/// has something visibly non-terminal to show; it must not be mistaken
/// for a designed view, so it says plainly that it isn't one.
///
/// This leaf already sizes itself to whatever it's given
/// (`.frame(maxWidth: .infinity, maxHeight: .infinity)` below); it was
/// never the reason a non-terminal pane looked like it wasn't filling its
/// split allotment (#0334 review round 1). Click-to-focus, the focus-border
/// overlay, the opaque themed background, and header-height parity with a
/// terminal pane's tab bar are all handled one level up, by `PaneView
/// .nonTerminalBody` (#0334) — see that property's doc comment.
private struct PaneContentPlaceholderView: View {
    let kind: PaneContentKind

    var body: some View {
        VStack(spacing: 8) {
            Spacer(minLength: 0)
            Text(kind.displayName)
                .font(.title3.weight(.semibold))
            Text("This view is not implemented yet. Its design is drafted but not approved — see docs/design/.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("pane-placeholder.\(kind.rawValue)")
    }
}

/// Stands in for a stored Pane kind this build doesn't know. Runs nothing.
private struct UnavailableViewPaneView: View {
    let kindName: String

    var body: some View {
        VStack(spacing: 8) {
            Spacer(minLength: 0)
            Text(String(localized: "Unavailable View", comment: "Pane placeholder title: a stored view kind this Batty doesn't know"))
                .font(.title3.weight(.semibold))
            Text(String(localized: "This view needs a newer Batty.", comment: "Pane placeholder: a stored view kind this Batty doesn't know"))
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            if !kindName.isEmpty {
                Text(String(localized: "Saved as “\(kindName)”. It is kept as is.", comment: "Pane placeholder caption: the stored view kind, which is preserved unchanged"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("pane-placeholder.unavailable")
    }
}

/// Reads the Pane's size from the unobserved tracker when the preview itself
/// renders at drag start, so `PaneView` takes no dependency on its own size.
private struct PaneDragPreview: View {
    let title: String
    let fill: Color
    let textColor: Color
    let accent: Color
    let paneID: UUID
    let tracker: PaneFrameTracker?

    var body: some View {
        let size = tracker?.frames[paneID]?.size ?? .zero
        RoundedRectangle(cornerRadius: 6)
            .fill(fill.opacity(0.92))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(accent.opacity(0.6), lineWidth: 2)
            )
            .overlay(
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(textColor)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 12)
            )
            .frame(width: max(160, min(size.width * 0.5, 360)), height: max(96, min(size.height * 0.5, 240)))
    }
}

/// Right-click on a view Pane's header › Read from. Attached only when there
/// are items, so with the gate closed the header has no context menu at all.
private struct ReadFromContextMenu: ViewModifier {
    let items: [ReadFromMenu.Item]
    let choose: (PaneSource) -> Void

    func body(content: Content) -> some View {
        if items.isEmpty {
            content
        } else {
            // The shape makes the header's empty middle (the Spacer) take
            // the right-click too, not only its buttons and text.
            content.contentShape(Rectangle()).contextMenu {
                Menu("Read from") {
                    ForEach(Array(items.enumerated()), id: \.element.identifier) { index, item in
                        Toggle(item.title, isOn: Binding(get: { item.isChecked }, set: { _ in choose(item.source) }))
                            .accessibilityIdentifier(item.identifier)
                        if index == 0 { Divider() }
                    }
                }
                .accessibilityIdentifier(ReadFromMenu.menuIdentifier)
            }
        }
    }
}
