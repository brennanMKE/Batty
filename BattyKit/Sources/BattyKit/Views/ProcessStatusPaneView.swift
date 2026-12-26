// ProcessStatusPaneView.swift

import SwiftUI

/// The `.processStatus` Pane kind's real content (`#0305`), replacing the
/// provisional placeholder `#0315` shipped. Renders exactly what
/// `docs/design/process-status-view.md`'s feasibility spike proved
/// obtainable via libproc for a same-uid target — nothing more. Every
/// state (`.running`, `.exited`, `.permissionDenied`, `.unavailable`, `.waiting`, "no
/// selection") is a first-class banner keyed off a real kernel signal
/// (`ProcessStatusPaneContent.RunState`/`hasNoSelection`), never an
/// inferred guess — the phase-1 review's own defect (a mockup showing
/// argv data the spike had proved unobtainable behind `EPERM`) is the
/// class of bug this view must not reintroduce.
///
/// Pane-level chrome (the drag handle, the eye/hide button, click-to-
/// focus) lives one level up, in `PaneView.nonTerminalShell` — this view
/// is only the content region.
struct ProcessStatusPaneView: View {
    @Bindable var content: ProcessStatusPaneContent
    @Bindable var tree: SplitTree

    /// The open "Pick a Running Process…" popover and the list it shows, set
    /// only inside `pickRunningProcess()`'s `Button` action
    /// (review round 1, S4) — never computed inline inside a `Menu`'s
    /// content closure. `chooseProcessMenu` is a plain computed property
    /// evaluated as part of `body`, and `body` re-evaluates once a second
    /// because it observes `content.snapshot`; a `Menu`'s `@ViewBuilder`
    /// content is ordinary Swift code executed at that same moment (this
    /// is not a question of AppKit's own NSMenu-population laziness — the
    /// `ProcessInspector.allSameUserProcesses()` call was a plain
    /// statement inside the property getter, unconditionally run every
    /// time the getter ran). Measured: 2.6-3.6 ms for ~470 processes plus
    /// ~470 constructed `Button` views, once a second, against the
    /// design's ~0.03 ms/tick budget (§4). A `Button` action closure, by
    /// contrast, is unambiguously invoked only on an actual click.
    ///
    /// The list travels in the `.popover(item:)` value rather than in its own
    /// `@State` beside an `isPresented` flag: the first presentation reads such
    /// a separate list at its previous value, so the picker opened empty
    /// (#0626). `RunningProcessPickerRequestTests` pins this shape;
    /// `ProcessStatusPickerTests.testFirstOpenListsRunningProcesses` (VM only)
    /// pins the first presentation. The list comes from
    /// `content.runningProcesses()`, read once per click.
    @State private var pickerRequest: RunningProcessPickerRequest?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header
                Divider()
                if let server = content.server, content.remoteStatus == .gateOff {
                    RemoteViewStateView(message: RemoteViewStatusText.gateOff(server: server.name), offersSettings: true,
                                        identifier: "process-status-remote-gate-off")
                } else if content.hasNoSelection {
                    noSelectionState
                } else if let server = content.server, content.snapshot == nil, content.runState == .running {
                    remoteWaiting(server)
                } else {
                    stateSection
                        .opacity(isDimmed ? 0.45 : 1)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityIdentifier("process-status-view")
    }

    @ViewBuilder
    private var stateSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch content.runState {
            case .running:
                metricsRow
                folderRow
                commandLineRow
                disclosures
            case .exited:
                exitedBanner
                lastKnownMetricsRow
            case .permissionDenied:
                permissionDeniedBanner
            case .unavailable:
                unavailableBanner
                lastKnownMetricsRow
            case .waiting:
                waitingBanner
                if content.snapshot != nil {
                    lastKnownMetricsRow
                }
            }
        }
    }

    // MARK: - Remote states

    /// The last reading of a server that can't be reached, or that stopped.
    private var isDimmed: Bool {
        guard content.server != nil else { return false }
        switch content.remoteStatus {
        case .interrupted?, .stopped?: return true
        default: return false
        }
    }

    /// Before the server's first answer for the target.
    @ViewBuilder
    private func remoteWaiting(_ server: RemoteServerRef) -> some View {
        switch content.remoteStatus {
        case .stopped(let error)?:
            RemoteViewStateView(message: error.message, offersSettings: error.remedy == .openSettings,
                                identifier: "process-status-remote-stopped")
        case let status? where status.isWaitingForServer:
            remoteConnecting(server)
        case .interrupted?:
            Image(systemName: "network.slash")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 120)
                .accessibilityIdentifier("process-status-remote-waiting")
        default:
            remoteConnecting(server)
        }
    }

    private func remoteConnecting(_ server: RemoteServerRef) -> some View {
        VStack(spacing: 8) {
            ProgressView()
            Text(RemoteViewStatusText.connecting(server: server.name))
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 120)
        .accessibilityIdentifier("process-status-remote-waiting")
    }

    // MARK: - Header (§3.1)

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 8) {
                headerIdentity
                Spacer(minLength: 12)
                chooseProcessMenu
            }
            VStack(alignment: .leading, spacing: 8) {
                headerIdentity
                chooseProcessMenu
            }
        }
    }

    private var headerIdentity: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(content.snapshot?.name ?? "No process selected")
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let pid = content.snapshot?.pid {
                    Text(verbatim: "pid " + ProcessIdentifierFormatting.identifier(pid))
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize()
                        .accessibilityIdentifier("process-status.pid")
                        .accessibilityValue(String(pid))
                }
            }
            .contextMenu { headerContextMenu }
            HStack(spacing: 8) {
                modeIndicator
                stateChip
            }
            if let action = headerFollowAction {
                followControl(action)
            }
        }
    }

    @ViewBuilder
    private var headerContextMenu: some View {
        if let snapshot = content.snapshot {
            Button("Copy PID") {
                copyToPasteboard(ProcessIdentifierFormatting.identifier(snapshot.pid))
            }
            if let commandLine = snapshot.commandLine {
                Button("Copy Command Line") {
                    copyToPasteboard(commandLine)
                }
            }
            if content.canRevealExecutable, let path = snapshot.executablePath {
                Button("Reveal Executable in Finder") {
                    NSWorkspace.shared.selectFile(path, inFileViewerRootedAtPath: "")
                }
            }
        }
    }

    private func copyToPasteboard(_ string: String) {
        SystemClipboard.general.write(string)
    }

    @ViewBuilder
    private var modeIndicator: some View {
        switch content.target {
        case .pinned:
            Label("Pinned", systemImage: "pin.fill")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()
                .accessibilityIdentifier("process-status.mode")
                .accessibilityValue("pinned")
        case .followingTab(let tabID):
            Label("Following \(followedTabTitle(tabID))", systemImage: "link")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .accessibilityIdentifier("process-status.mode")
                .accessibilityValue("following-tab")
        case .followingName(let name):
            Label("Following “\(name)”", systemImage: "arrow.triangle.2.circlepath")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .accessibilityIdentifier("process-status.mode")
                .accessibilityValue("following-name")
        case nil:
            EmptyView()
        }
    }

    private func followedTabTitle(_ tabID: UUID) -> String {
        guard let tab = tree.allPanes.flatMap(\.tabs).first(where: { $0.id == tabID }) else {
            // A disconnected remote Tab's terminal is still followed.
            if let server = content.server { return "a terminal on \(server.name)" }
            return "a closed Tab"
        }
        return TabTitleFormatter.chipTitle(for: tab)
    }

    @ViewBuilder
    private var stateChip: some View {
        if !content.hasNoSelection {
            Group {
                switch content.runState {
                case .running:
                    StatusBadge(text: "Running", color: .green)
                case .exited:
                    StatusBadge(text: "Exited", color: .secondary)
                case .permissionDenied:
                    StatusBadge(text: "Permission Unavailable", color: .orange)
                case .unavailable:
                    StatusBadge(text: "Unavailable", color: .red)
                case .waiting:
                    StatusBadge(text: "Waiting", color: .orange)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("process-status.state-chip")
            .accessibilityValue(runStateAccessibilityValue)
        }
    }

    private var runStateAccessibilityValue: String {
        switch content.runState {
        case .running: "running"
        case .exited: "exited"
        case .permissionDenied: "permission-denied"
        case .unavailable: "unavailable"
        case .waiting: "waiting"
        }
    }

    // MARK: - "Choose Process…" (§2's retarget action)

    private var chooseProcessMenu: some View {
        Menu("Choose Process…") {
            chooseProcessItems
        }
        .menuStyle(.button)
        .fixedSize()
        .accessibilityIdentifier("process-status.choose-process")
        .popover(item: $pickerRequest) { request in
            runningProcessPicker(request.processes)
        }
    }

    /// Not `private`, so tests can choose an item without a menu on screen.
    @ViewBuilder
    var chooseProcessItems: some View {
        Menu("Follow a Terminal Pane…") {
            terminalPaneChoices
        }
        Button("Pick a Running Process…") {
            pickRunningProcess()
        }
        if let action = followAction {
            Button(Self.title(for: action)) {
                perform(action)
            }
        }
    }

    /// The terminal Panes of this Session, shared by the pull-down's submenu
    /// and the empty state's "Follow a Terminal Pane…" menu so the two lists
    /// cannot diverge.
    @ViewBuilder
    private var terminalPaneChoices: some View {
        let terminalPanes = ProcessStatusPaneContent.followableTerminalPanes(tree.allPanes, server: content.server)
        if terminalPanes.isEmpty {
            if let server = content.server {
                Text("No terminal panes on \(server.name) in this session")
            } else {
                Text("No terminal panes in this session")
            }
        } else {
            ForEach(terminalPanes) { pane in
                Button(terminalPaneLabel(pane)) {
                    content.retarget(to: .followingTab(pane.activeTabID))
                }
            }
        }
    }

    /// Runs only from a `Button` action (see `pickerRequest`). The popover
    /// stays attached to `chooseProcessMenu` alone; every entry point sets the
    /// same `pickerRequest`. If the source can't list processes, nothing
    /// opens, rather than an empty list that reads as "no processes".
    private func pickRunningProcess() {
        Task {
            guard let processes = await content.runningProcesses() else { return }
            pickerRequest = .open(listing: { processes })
        }
    }

    /// A `.popover`, not a nested `Menu`, so the list is fetched once per open
    /// by the opening action rather than on every `body` re-evaluation.
    private func runningProcessPicker(_ processes: [ProcessInspector.RunningProcess]) -> some View {
        RunningProcessPickerView(
            processes: processes,
            onPick: { process, followByName in
                pick(process, followByName: followByName)
                pickerRequest = nil
            },
            onDismiss: { pickerRequest = nil }
        )
    }

    /// Not `private`, so tests can pick a row without a popover.
    func pick(_ process: ProcessInspector.RunningProcess, followByName: Bool) {
        if followByName {
            content.retarget(to: .followingName(process.name), seedPid: process.id)
        } else {
            content.pin(process: process)
        }
    }

    // MARK: - Follow by name (one decision, several places)

    /// What `ProcessStatusFollowAction` offers for the current state. The
    /// pull-down item, the header button and the exited banner's button all
    /// map from this. The name is `snapshot.listedName`, the `bsdName` the
    /// enumerator compares against (not `snapshot.name`), captured while the
    /// process ran so it is still available after `.exited`.
    private var followAction: ProcessStatusFollowAction? {
        ProcessStatusFollowAction.offered(
            target: content.target,
            runState: content.runState,
            listedName: content.snapshot?.listedName,
            pid: content.snapshot?.pid
        )
    }

    /// The header carries the action except for an exited pinned process,
    /// where the banner carries it, so it is never shown twice.
    private var headerFollowAction: ProcessStatusFollowAction? {
        guard let action = followAction else { return nil }
        if case .follow = action, content.runState != .running { return nil }
        return action
    }

    private func perform(_ action: ProcessStatusFollowAction) {
        switch action {
        case .follow(let name, let seedPid):
            content.retarget(to: .followingName(name), seedPid: seedPid)
        case .stopFollowing:
            content.stopFollowingName()
        }
    }

    private static func title(for action: ProcessStatusFollowAction) -> String {
        switch action {
        case .follow(let name, _): "Follow “\(name)” by Name"
        case .stopFollowing: "Stop Following by Name"
        }
    }

    private static func symbol(for action: ProcessStatusFollowAction) -> String {
        switch action {
        case .follow: "arrow.triangle.2.circlepath"
        case .stopFollowing: "pin"
        }
    }

    private static func identifier(for action: ProcessStatusFollowAction) -> String {
        switch action {
        case .follow: "process-status.follow-by-name"
        case .stopFollowing: "process-status.stop-following"
        }
    }

    /// A process name can be 31 characters, wider than a narrow Pane, so
    /// the follow title falls back to "Follow by Name" (the name is already
    /// in the header). The accessibility label stays the full title either way.
    private func followControl(_ action: ProcessStatusFollowAction) -> some View {
        let full = Self.title(for: action)
        return ViewThatFits(in: .horizontal) {
            followButton(action, title: full)
            if case .follow = action {
                followButton(action, title: "Follow by Name")
            }
        }
    }

    private func followButton(_ action: ProcessStatusFollowAction, title: String) -> some View {
        Button {
            perform(action)
        } label: {
            Label(title, systemImage: Self.symbol(for: action))
        }
        .buttonStyle(.borderless)
        .font(.caption)
        .lineLimit(1)
        .fixedSize()
        .accessibilityLabel(Self.title(for: action))
        .accessibilityIdentifier(Self.identifier(for: action))
    }

    private func terminalPaneLabel(_ pane: PaneRuntime) -> String {
        guard let tab = pane.tabs.first(where: { $0.id == pane.activeTabID }) else {
            return "Terminal"
        }
        return TabTitleFormatter.chipTitle(for: tab)
    }

    // MARK: - Metrics (§3.2)

    private var metricsRow: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: Self.metricTileMinWidth), spacing: 12, alignment: .topLeading)], alignment: .leading, spacing: 8) {
            metricTile("CPU", value: content.snapshot?.cpuPercent.map { String(format: "%.0f%%", $0) } ?? "—")
            metricTile(memoryTileLabel, value: content.snapshot?.physFootprintBytes.map(formattedBytes) ?? "—", detail: content.snapshot?.residentBytes.map { "Resident: \(formattedBytes($0))" })
            metricTile("Threads", value: content.snapshot?.threadCount.map(String.init) ?? "—")
            metricTile("Open Files", value: content.snapshot?.openFileCount.map(String.init) ?? "—")
        }
    }

    private static let metricTileMinWidth: CGFloat = 88

    /// Names the figure when a server measures memory another way.
    private var memoryTileLabel: String {
        switch content.snapshot?.memoryMetric {
        case .pss?: "Memory (PSS)"
        case .rss?: "Memory (RSS)"
        case .other(let name)?: "Memory (\(name))"
        case .physFootprint?, nil: "Memory"
        }
    }

    private var lastKnownMetricsRow: some View {
        metricsRow
            .opacity(0.55)
    }

    private func metricTile(_ label: String, value: String, detail: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(value)
                .font(.title3.monospacedDigit())
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(detail ?? "")
    }

    private func formattedBytes(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .memory)
    }

    // MARK: - Folder (§3.3)

    @ViewBuilder
    private var folderRow: some View {
        if let path = content.snapshot?.workingDirectory {
            VStack(alignment: .leading, spacing: 2) {
                Text("Folder")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(ProcessStatusPaneContent.displayedFolder(path, isThisMac: content.server == nil))
                    .font(.system(.callout, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(path)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("process-status.folder")
            .contextMenu {
                Button("Copy Path") { copyToPasteboard(path) }
                if content.canRevealFolder {
                    Button("Reveal in Finder") {
                        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
                    }
                }
            }
        }
    }

    // MARK: - Command line (§3.3)

    @ViewBuilder
    private var commandLineRow: some View {
        if let commandLine = content.snapshot?.commandLine, !commandLine.isEmpty {
            let truncated = content.snapshot?.commandLineTruncated == true
            Text(truncated ? commandLine + "\u{2026}" : commandLine)
                .font(.system(.callout, design: .monospaced))
                .lineLimit(2)
                .textSelection(.enabled)
                .help(truncated ? "The server sends at most 4 KB of the command line." : "")
                .contextMenu {
                    Button("Copy Command Line") { copyToPasteboard(commandLine) }
                }
        }
    }

    // MARK: - Banners (§3.5/§3.6)

    private var exitedBanner: some View {
        let label = exitedBannerLabel
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                label
                if let action = followAction, case .follow = action {
                    Spacer(minLength: 8)
                    followControl(action)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                label
                if let action = followAction, case .follow = action {
                    followControl(action)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
    }

    private var exitedBannerLabel: some View {
        HStack(spacing: 8) {
            Image(systemName: "moon.zzz.fill")
                .foregroundStyle(.secondary)
            // Review round 1, B5: this must not assert a fact this type never
            // observed. The design specifies "the timestamp of the last
            // successful sample" — `content.lastSeenAt` — not the
            // instant the exit was *detected*, which can be up to a full refresh
            // interval later, and is nonexistent for a pid that was already dead
            // the very first time it was sampled (in which case there is no
            // "last seen" to show at all).
            if let lastSeenAt = content.lastSeenAt {
                Text("Process exited — last seen \(lastSeenAt.formatted(date: .omitted, time: .standard))")
                    .font(.callout)
            } else {
                Text("Process exited")
                    .font(.callout)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("process-status.exited-banner")
    }

    private var waitingBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "hourglass")
                .foregroundStyle(.orange)
            Text(waitingBannerText)
                .font(.callout)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("process-status.waiting-banner")
    }

    /// #0507: `.waiting` is reachable from a `.followingTab` target too
    /// (the Tab's foreground command exited; the Tab itself is still
    /// there), not only from Mode C. Before that it was Mode C's state
    /// alone, so this banner rendered a bare hourglass with no text for
    /// any other target.
    private var waitingBannerText: String {
        let lastSeen = content.lastSeenAt?.formatted(date: .omitted, time: .standard)
        let base: String
        if case .followingName(let name) = content.target {
            base = "Waiting for “\(name)” — no matching process is running"
        } else {
            base = "Waiting — no foreground process in the followed tab"
        }
        return lastSeen.map { "\(base) — last seen \($0)" } ?? base
    }

    private var permissionDeniedBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "lock.fill")
                .foregroundStyle(.orange)
            Text("Permission unavailable — not owned by you")
                .font(.callout)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("process-status.permission-denied-banner")
    }

    /// #0356: an unrecognized-errno sample failure, distinct from
    /// `.exited`/`.permissionDenied` — the process may still be alive and
    /// sampling may recover on its own next tick, so this reads as "stale,
    /// not confirmed gone," never "Running." Same "last seen" phrasing as
    /// `exitedBanner`, sourced from the same `lastSeenAt`.
    private var unavailableBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            if let lastSeenAt = content.lastSeenAt {
                Text("Sampling unavailable — last seen \(lastSeenAt.formatted(date: .omitted, time: .standard))")
                    .font(.callout)
            } else {
                Text("Sampling unavailable")
                    .font(.callout)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("process-status.unavailable-banner")
    }

    private var noSelectionState: some View {
        VStack(spacing: 12) {
            Text("No process selected")
                .font(.title3.weight(.semibold))
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("process-status.no-selection")
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    emptyStateFollowPaneMenu
                    emptyStatePickButton
                }
                VStack(spacing: 8) {
                    emptyStateFollowPaneMenu
                    emptyStatePickButton
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 24)
    }

    private var emptyStateFollowPaneMenu: some View {
        Menu("Follow a Terminal Pane…") {
            terminalPaneChoices
        }
        .menuStyle(.button)
        .fixedSize()
        .accessibilityIdentifier("process-status.empty.follow-pane")
    }

    private var emptyStatePickButton: some View {
        Button("Pick a Running Process…") {
            pickRunningProcess()
        }
        .fixedSize()
        .accessibilityIdentifier("process-status.empty.pick-process")
    }

    // MARK: - Disclosures (§3.4 — on-demand, never per-tick)

    /// `#0357`: the collapsed count comes from real data whenever real data
    /// exists — the already-per-tick-sampled `snapshot?.openFileCount`
    /// before the section has ever been expanded, or the exact loaded
    /// listing's own count after it has — and a neutral "…" only for the
    /// narrow window where neither exists yet. Never a fabricated "0".
    private var openFilesCountLabel: String {
        switch content.openFilesState {
        case .loaded(let descriptors):
            return "\(descriptors.count + content.openFilesMoreCount)"
        case .unavailable:
            return "—"
        case .notLoaded:
            guard let count = content.snapshot?.openFileCount else { return "…" }
            return "\(count)"
        }
    }

    /// `#0357`: unlike Open Files, there is no cheap per-tick child count
    /// (§1.3 — child discovery is O(system size), sampled only on demand),
    /// so "not loaded yet" has no real number to fall back to and shows
    /// "…" rather than "0".
    private var childProcessesCountLabel: String {
        switch content.childProcessesState {
        case .loaded(let children):
            return "\(children.count + content.childProcessesMoreCount)"
        case .unavailable:
            return "—"
        case .notLoaded:
            return "…"
        }
    }

    /// Bound straight to `content.isOpenFilesExpanded`/`isChildrenExpanded`
    /// (review round 1, B1) rather than a view-local `@State` bool: the
    /// content object owns the expansion flags so it can reload an
    /// already-expanded section itself the instant the sampled pid changes
    /// underneath it (`ProcessStatusPaneContent.refreshDisclosuresForNewPid()`)
    /// — a view-local bool's `onChange` only fires on a flip, which a pid
    /// change alone never produces, leaving the body stuck on "Loading…"
    /// until manually collapsed and re-expanded. The `set` closures run as
    /// part of `DisclosureGroup`'s own user-driven toggle, an event-origin
    /// write per `docs/swiftui-observation-rules.md`.
    @ViewBuilder
    private var disclosures: some View {
        DisclosureGroup("Open Files (\(openFilesCountLabel))", isExpanded: Binding(
            get: { content.isOpenFilesExpanded },
            set: { content.setOpenFilesExpanded($0) }
        )) {
            openFilesDisclosureBody
        }

        DisclosureGroup("Child Processes (\(childProcessesCountLabel))", isExpanded: Binding(
            get: { content.isChildrenExpanded },
            set: { content.setChildProcessesExpanded($0) }
        )) {
            childProcessesDisclosureBody
        }
    }

    @ViewBuilder
    private var openFilesDisclosureBody: some View {
        switch content.openFilesState {
        case .notLoaded:
            Text("Loading…")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .unavailable:
            Text("Not available")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .loaded(let descriptors) where descriptors.isEmpty:
            Text("No open files")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .loaded(let descriptors):
            ForEach(descriptors) { fd in
                HStack {
                    Text(verbatim: "fd " + ProcessIdentifierFormatting.identifier(fd.id))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Text(fd.displayText)
                        .font(.caption.monospaced())
                        .foregroundStyle(fd.path == nil ? .secondary : .primary)
                        .lineLimit(1)
                        .textSelection(.enabled)
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("process-status.fd.\(fd.id)")
            }
            moreRow(content.openFilesMoreCount, identifier: "process-status.open-files.more")
        }
    }

    @ViewBuilder
    private var childProcessesDisclosureBody: some View {
        switch content.childProcessesState {
        case .notLoaded:
            Text("Loading…")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .unavailable:
            Text("Not available")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .loaded(let children) where children.isEmpty:
            Text("No child processes")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .loaded(let children):
            ForEach(children) { child in
                HStack {
                    Text(child.name)
                        .font(.caption.monospaced())
                    Text(verbatim: "pid " + ProcessIdentifierFormatting.identifier(child.id))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Watch this instead") {
                        content.watchInstead(child: child)
                    }
                    .font(.caption)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            moreRow(content.childProcessesMoreCount, identifier: "process-status.children.more")
        }
    }

    /// What a server left out of a capped answer.
    @ViewBuilder
    private func moreRow(_ count: Int, identifier: String) -> some View {
        if count > 0 {
            Text("and \(count) more")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier(identifier)
        }
    }
}
