// GitStatusPaneView.swift

import AppKit
import OSLog
import SwiftUI

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "GitStatusPaneView")

/// The Git Status view (`docs/design/git-status-view.md`) — a Mac-native
/// alternative to `git status` in a terminal: disclosure groups instead of
/// a flat list, click-to-select instead of read-only text, an inline diff
/// peek instead of a second `git diff` invocation. Read-only for this ship
/// (design §3) — every interaction here reads the repository; none mutate
/// it.
public struct GitStatusPaneView: View {
    // Plain `let`, not `@Bindable` (review round 1, D7) — nothing here
    // reads or writes through a `$content...` binding; `GitStatusPaneContent`
    // being `@Observable` is what makes this view re-render on change,
    // independent of whether the property wrapper is `@Bindable`.
    public let content: GitStatusPaneContent
    @State private var expandedFileGroups: Set<String>
    /// The server folder sheet. Written only by its buttons and typing.
    @State private var isEditingServerFolder = false
    @State private var serverFolderText = ""
    @State private var highlightedSuggestion: String?
    @FocusState private var serverFolderFocused: Bool
    @Environment(\.appStateStore) private var appStore

    public init(content: GitStatusPaneContent) {
        self.init(content: content, initiallyExpandsFileGroups: false)
    }

    /// `initiallyExpandsFileGroups` opens every file group on first render,
    /// so a test can render the file rows and the diff peek without a click.
    init(content: GitStatusPaneContent, initiallyExpandsFileGroups: Bool) {
        self.content = content
        _expandedFileGroups = State(initialValue: initiallyExpandsFileGroups ? Self.fileGroupTitles : [])
    }

    public var body: some View {
        stateContent
            .sheet(isPresented: $isEditingServerFolder, onDismiss: { content.endEditingServerFolder() }) {
                serverFolderSheet
            }
    }

    @ViewBuilder
    private var stateContent: some View {
        if let server = content.server, content.remoteStatus == .gateOff {
            RemoteViewStateView(message: RemoteViewStatusText.gateOff(server: server.name), offersSettings: true,
                                identifier: "git-status.remote-gate-off")
        } else if content.server != nil, case .stopped(let error)? = content.remoteStatus, content.state == .loading {
            RemoteViewStateView(message: error.message, offersSettings: error.remedy == .openSettings,
                                identifier: "git-status.remote-stopped")
        } else {
            switch content.state {
            case .loading:
                loadingView
            case .notARepository(let path):
                notARepositoryView(path: path)
            case .scanFailed(let message):
                scanFailedView(message: message)
            case .snapshot(let snapshot):
                snapshotView(snapshot)
                    .opacity(isDimmed ? 0.45 : 1)
            case .folderMissing(let path):
                folderMissingView(path: path)
            case .protectedFolder(let path):
                protectedFolderView(path: path)
            case .awaitingFolder:
                awaitingFolderView
            }
        }
    }

    // MARK: - Remote states

    /// The last snapshot of a server that can't be reached, or that stopped.
    private var isDimmed: Bool {
        switch content.remoteStatus {
        case .interrupted?, .stopped?: true
        default: false
        }
    }

    @ViewBuilder
    private var loadingView: some View {
        if let server = content.server {
            VStack(spacing: 8) {
                ProgressView()
                Text(RemoteViewStatusText.connecting(server: server.name))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityIdentifier("git-status.remote-connecting")
        } else {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private func protectedFolderView(path: String) -> some View {
        VStack(spacing: 8) {
            Spacer(minLength: 0)
            Image(systemName: "lock.shield")
                .font(.system(size: 32))
                .foregroundStyle(.secondary)
            Text("Folder Needs Permission")
                .font(.title3.weight(.semibold))
            Text(GitStatusRemoteText.protectedWarning(server: content.server?.name ?? ""))
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            Text(path)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 24)
            HStack(spacing: 8) {
                Button("Change Folder…") { changeDirectory() }
                Button("Continue") { content.confirmProtectedFolder() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 4)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("git-status.protected-folder")
    }

    @ViewBuilder
    private func folderMissingView(path: String) -> some View {
        VStack(spacing: 8) {
            Spacer(minLength: 0)
            Image(systemName: "questionmark.folder")
                .font(.system(size: 32))
                .foregroundStyle(.secondary)
            Text(content.server.map { GitStatusRemoteText.folderMissing(path: path, server: $0.name) } ?? GitStatusRemoteText.neededOnThisMac(path: path))
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .truncationMode(.middle)
                .padding(.horizontal, 24)
            // A local Pane reports a missing folder only for a remote
            // Project opened without it, whose source can't be retargeted.
            if content.server != nil {
                Button("Change Folder…") { changeDirectory() }
                    .padding(.top, 4)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("git-status.folder-missing")
    }

    @ViewBuilder
    private var awaitingFolderView: some View {
        VStack(spacing: 8) {
            Spacer(minLength: 0)
            Image(systemName: "folder.badge.questionmark")
                .font(.system(size: 32))
                .foregroundStyle(.secondary)
            Text(GitStatusRemoteText.awaitingFolder(server: content.server?.name ?? ""))
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            Button("Choose Folder…") { changeDirectory() }
                .padding(.top, 4)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("git-status.awaiting-folder")
    }

    private var trimmedServerFolder: String {
        serverFolderText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var serverFolderSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Change Folder")
                .font(.headline)
            let suggestions = content.folderSuggestions?.suggestions(for: serverFolderText)
                ?? ServerFolderSuggestionList(items: [])
            TextField("Folder on \(content.server?.name ?? "")", text: $serverFolderText)
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 320)
                .focused($serverFolderFocused)
                .onSubmit { commitServerFolder() }
                .onKeyPress(.upArrow) { moveHighlight(-1, in: suggestions.items) }
                .onKeyPress(.downArrow) { moveHighlight(1, in: suggestions.items) }
                .onKeyPress(.return) { fillHighlighted(from: suggestions.items) }
                .onKeyPress(.escape) { clearHighlight() }
                .accessibilityIdentifier("git-status.server-folder-field")
            if !suggestions.items.isEmpty {
                serverFolderSuggestionRows(suggestions.items)
            }
            if let note = suggestions.note {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("git-status.server-folder-incomplete")
            }
            HStack {
                Spacer()
                Button("Cancel") { isEditingServerFolder = false }
                    .keyboardShortcut(.cancelAction)
                Button("Change") { commitServerFolder() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(trimmedServerFolder.isEmpty)
            }
        }
        .padding(16)
        .onAppear { serverFolderFocused = true }
        .onChange(of: serverFolderText) { _, text in
            highlightedSuggestion = nil
            content.folderSuggestions?.textChanged(text)
        }
        // Focus-origin: allowed only because the model writes no observed state here.
        .onChange(of: serverFolderFocused) { _, focused in
            content.folderSuggestions?.setFieldFocused(focused)
        }
    }

    private func serverFolderSuggestionRows(_ items: [ServerFolderSuggestion]) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    Button {
                        serverFolderText = item.text
                        highlightedSuggestion = nil
                        serverFolderFocused = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: Self.symbol(for: item.source))
                                .foregroundStyle(.secondary)
                                .frame(width: 16)
                            Text(item.text)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                        .background(item.text == highlightedSuggestion ? Color.accentColor.opacity(0.25) : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 4))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("git-status.server-folder-suggestion.\(index)")
                }
            }
        }
        .frame(maxHeight: 180)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("git-status.server-folder-suggestions")
    }

    private static func symbol(for source: ServerFolderSuggestion.Source) -> String {
        switch source {
        case .terminal: "terminal"
        case .recent: "clock"
        case .completion: "folder"
        }
    }

    private func moveHighlight(_ step: Int, in items: [ServerFolderSuggestion]) -> KeyPress.Result {
        guard !items.isEmpty else { return .ignored }
        let current = highlightedSuggestion.flatMap { text in items.firstIndex { $0.text == text } }
        let next = current.map { min(max($0 + step, 0), items.count - 1) } ?? 0
        highlightedSuggestion = items[next].text
        return .handled
    }

    private func fillHighlighted(from items: [ServerFolderSuggestion]) -> KeyPress.Result {
        guard let text = highlightedSuggestion, items.contains(where: { $0.text == text }) else { return .ignored }
        serverFolderText = text
        highlightedSuggestion = nil
        return .handled
    }

    private func clearHighlight() -> KeyPress.Result {
        guard highlightedSuggestion != nil else { return .ignored }
        highlightedSuggestion = nil
        return .handled
    }

    private func commitServerFolder() {
        let folder = trimmedServerFolder
        guard !folder.isEmpty else { return }
        isEditingServerFolder = false
        logger.info("change-directory on server: \(folder, privacy: .private)")
        content.changeDirectory(to: folder)
    }

    // MARK: - Scan failed

    /// (Review round 1, B1's second finding.) A `git status` scan that ran
    /// but produced output that could not be decoded as UTF-8 must not
    /// silently present as "clean working tree" — this is the visible
    /// failure state that keeps that from happening.
    @ViewBuilder
    private func scanFailedView(message: String) -> some View {
        VStack(spacing: 8) {
            Spacer(minLength: 0)
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 32))
                .foregroundStyle(.orange)
            Text("Git Status Unavailable")
                .font(.title3.weight(.semibold))
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            // An older server can't be asked to rescan; it rescans on its own when the folder changes.
            if content.offersRefresh {
                Button("Try Again") { content.refreshNow() }
                    .padding(.top, 4)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("git-status.scan-failed")
    }

    // MARK: - Not a repository

    @ViewBuilder
    private func notARepositoryView(path: String) -> some View {
        VStack(spacing: 8) {
            Spacer(minLength: 0)
            Image(systemName: "questionmark.folder")
                .font(.system(size: 32))
                .foregroundStyle(.secondary)
            Text("Not a Git Repository")
                .font(.title3.weight(.semibold))
            Text(path)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 24)
            Button("Change Directory…") { changeDirectory() }
                .padding(.top, 4)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("git-status.not-a-repo")
    }

    // MARK: - Snapshot

    @ViewBuilder
    private func snapshotView(_ snapshot: GitStatusSnapshot) -> some View {
        VStack(spacing: 0) {
            headerRow(snapshot)
            Divider()
            if snapshot.operationState != .none {
                operationBanner(snapshot.operationState)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    fileGroup(title: "Conflicted", key: "conflicted", entries: snapshot.conflicted,
                              omitted: snapshot.omitted.conflicted, staged: false)
                    fileGroup(title: "Staged Changes", key: "staged", entries: snapshot.staged,
                              omitted: snapshot.omitted.staged, staged: true)
                    fileGroup(title: "Changes", key: "unstaged", entries: snapshot.unstaged,
                              omitted: snapshot.omitted.unstaged, staged: false)
                    fileGroup(title: "Untracked Files", key: "untracked", entries: snapshot.untracked,
                              omitted: snapshot.omitted.untracked, staged: false)
                    if snapshot.conflicted.isEmpty && snapshot.staged.isEmpty
                        && snapshot.unstaged.isEmpty && snapshot.untracked.isEmpty {
                        Text("Nothing to show — working tree clean.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .padding(24)
                    }
                    worktreesGroup(snapshot.worktrees)
                }
            }
        }
        .accessibilityIdentifier("git-status.snapshot")
    }

    // MARK: - Header

    @ViewBuilder
    private func headerRow(_ snapshot: GitStatusSnapshot) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                headerIdentity(snapshot)
                Spacer(minLength: 8)
                headerActions(showsChangeDirectoryTitle: true)
            }
            HStack(spacing: 8) {
                headerIdentity(snapshot)
                Spacer(minLength: 8)
                headerActions(showsChangeDirectoryTitle: false)
            }
            stackedHeader(snapshot)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private func stackedHeader(_ snapshot: GitStatusSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(snapshot.repoName)
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.tail)
            HStack(spacing: 6) {
                branchLabel(snapshot)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if snapshot.hasUpstream, snapshot.ahead > 0 || snapshot.behind > 0 {
                    aheadBehindLabel(snapshot)
                        .fixedSize()
                }
                Spacer(minLength: 4)
                headerActions(showsChangeDirectoryTitle: false)
            }
            if snapshot.stashCount > 0 || snapshot.isWorktree {
                HStack(spacing: 8) {
                    if snapshot.stashCount > 0 {
                        badge("\(snapshot.stashCount) stash\(snapshot.stashCount == 1 ? "" : "es")", systemImage: "tray.full")
                            .lineLimit(1)
                            .fixedSize()
                    }
                    if snapshot.isWorktree {
                        badge("Worktree", systemImage: "arrow.triangle.branch")
                            .lineLimit(1)
                            .fixedSize()
                    }
                }
            }
            if let parent = snapshot.submoduleParentName {
                Text("Submodule of \(parent)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
    }

    private func headerIdentity(_ snapshot: GitStatusSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(snapshot.repoName)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .fixedSize()
                branchLabel(snapshot)
                    .lineLimit(1)
                    .fixedSize()
                if snapshot.hasUpstream, snapshot.ahead > 0 || snapshot.behind > 0 {
                    aheadBehindLabel(snapshot)
                        .fixedSize()
                }
                if snapshot.stashCount > 0 {
                    badge("\(snapshot.stashCount) stash\(snapshot.stashCount == 1 ? "" : "es")", systemImage: "tray.full")
                        .lineLimit(1)
                        .fixedSize()
                }
                if snapshot.isWorktree {
                    badge("Worktree", systemImage: "arrow.triangle.branch")
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            if let parent = snapshot.submoduleParentName {
                Text("Submodule of \(parent)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
    }

    private func headerActions(showsChangeDirectoryTitle: Bool) -> some View {
        HStack(spacing: 8) {
            // Hidden for a server that can't be asked to rescan. A server never sets `isRefreshing`.
            if content.offersRefresh {
                if content.isRefreshing {
                    ProgressView()
                        .controlSize(.small)
                }
                Button {
                    content.refreshNow()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("Refresh now")
            }
            if showsChangeDirectoryTitle {
                Button("Change Directory…") { changeDirectory() }
                    .buttonStyle(.borderless)
                    .lineLimit(1)
                    .fixedSize()
            } else {
                Button {
                    changeDirectory()
                } label: {
                    Image(systemName: "folder")
                }
                .buttonStyle(.borderless)
                .help("Change Directory…")
                .accessibilityLabel("Change Directory…")
            }
        }
        .fixedSize()
    }

    @ViewBuilder
    private func branchLabel(_ snapshot: GitStatusSnapshot) -> some View {
        if let branch = snapshot.branch {
            Text(branch)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        } else {
            Text("detached HEAD @ \(snapshot.detachedSHA ?? "?")")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func aheadBehindLabel(_ snapshot: GitStatusSnapshot) -> some View {
        HStack(spacing: 2) {
            if snapshot.ahead > 0 {
                Label("\(snapshot.ahead)", systemImage: "arrow.up")
                    .labelStyle(.titleAndIcon)
            }
            if snapshot.behind > 0 {
                Label("\(snapshot.behind)", systemImage: "arrow.down")
                    .labelStyle(.titleAndIcon)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private func badge(_ text: String, systemImage: String) -> some View {
        Label(text, systemImage: systemImage)
            .font(.caption)
            .foregroundStyle(.secondary)
            .labelStyle(.titleAndIcon)
    }

    // MARK: - Operation banner

    @ViewBuilder
    private func operationBanner(_ state: GitRepositoryOperationState) -> some View {
        let (text, icon): (String, String) = {
            switch state {
            case .none: return ("", "")
            case .rebase: return ("Rebase in progress", "arrow.triangle.2.circlepath")
            case .merge(let count): return ("Merge in progress — \(count) conflict\(count == 1 ? "" : "s")", "arrow.triangle.merge")
            case .cherryPick: return ("Cherry-pick in progress", "arrow.up.arrow.down")
            }
        }()
        HStack(spacing: 6) {
            Image(systemName: icon)
            Text(text)
                .font(.callout.weight(.medium))
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.18))
        .accessibilityIdentifier("git-status.operation-banner")
    }

    // MARK: - File groups

    @ViewBuilder
    private func fileGroup(title: String, key: String, entries: [GitStatusFileEntry], omitted: Int, staged: Bool) -> some View {
        if !entries.isEmpty || omitted > 0 {
            DisclosureGroup("\(title) (\(entries.count + omitted))", isExpanded: fileGroupExpansion(title)) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(entries) { entry in
                        fileRow(entry, staged: staged)
                    }
                    if omitted > 0 {
                        Text("and \(omitted) more")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 3)
                            .accessibilityIdentifier("git-status.more.\(key)")
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
        }
    }

    private static let fileGroupTitles: Set<String> = ["Conflicted", "Staged Changes", "Changes", "Untracked Files"]

    private func fileGroupExpansion(_ title: String) -> Binding<Bool> {
        Binding(
            get: { expandedFileGroups.contains(title) },
            set: { expanded in
                if expanded {
                    expandedFileGroups.insert(title)
                } else {
                    expandedFileGroups.remove(title)
                }
            }
        )
    }

    /// Carries no identifier of its own: SwiftUI hands a container's identifier to
    /// the rows inside it and the rows' own `git-status.worktree.*` identifiers lose.
    @ViewBuilder
    private func worktreesGroup(_ worktrees: [GitWorktreeEntry]) -> some View {
        if worktrees.count >= 2 {
            DisclosureGroup("Worktrees (\(worktrees.count))") {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(worktrees) { worktree in
                        worktreeRow(worktree)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
        }
    }

    private func worktreeSummary(_ worktree: GitWorktreeEntry) -> String {
        if worktree.isBare { return "bare" }
        if worktree.isDetached { return "detached @ \(String((worktree.headSHA ?? "").prefix(7)))" }
        return worktree.branch ?? ""
    }

    @ViewBuilder
    private func worktreeRow(_ worktree: GitWorktreeEntry) -> some View {
        // This Mac's home means nothing on a server.
        let abbreviated = content.server == nil ? (worktree.path as NSString).abbreviatingWithTildeInPath : worktree.path
        let name = (abbreviated as NSString).lastPathComponent
        let directory = (abbreviated as NSString).deletingLastPathComponent
        let summary = worktreeSummary(worktree)
        let states = [
            worktree.isCurrent ? "current" : nil,
            worktree.isLocked ? "locked" : nil,
            worktree.isPrunable ? "prunable" : nil,
        ].compactMap { $0 }
        HStack(spacing: 6) {
            Image(systemName: worktree.isCurrent ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(worktree.isCurrent ? Color.accentColor : Color.secondary)
            HStack(spacing: 4) {
                Text(name)
                    .fontWeight(.medium)
                if !directory.isEmpty {
                    Text(directory)
                        .foregroundStyle(.secondary)
                }
                if !worktree.isBare, !summary.isEmpty {
                    Text(summary)
                        .foregroundStyle(.secondary)
                }
            }
            .font(.callout)
            .lineLimit(1)
            .truncationMode(.middle)
            Spacer(minLength: 0)
            if worktree.isBare { badge("Bare", systemImage: "archivebox") }
            if worktree.isLocked {
                if let reason = worktree.lockReason {
                    badge("Locked", systemImage: "lock").help(reason)
                } else {
                    badge("Locked", systemImage: "lock")
                }
            }
            if worktree.isPrunable {
                if let reason = worktree.pruneReason {
                    badge("Prunable", systemImage: "trash").help(reason)
                } else {
                    badge("Prunable", systemImage: "trash")
                }
            }
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .contextMenu {
            Button("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(worktree.path, forType: .string)
            }
            if content.server == nil {
                Button("Reveal in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: worktree.path)])
                }
                .disabled(worktree.isPrunable && !FileManager.default.fileExists(atPath: worktree.path))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel((["\(abbreviated), \(summary)"] + states).joined(separator: ", "))
        .accessibilityIdentifier("git-status.worktree.\((worktree.path as NSString).lastPathComponent)")
    }

    @ViewBuilder
    private func fileRow(_ entry: GitStatusFileEntry, staged: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text(entry.statusKind.badge)
                    .font(.system(.caption, design: .monospaced).weight(.semibold))
                    .foregroundStyle(color(for: entry.statusKind.tone))
                    .frame(minWidth: 18)
                pathLabel(entry)
                Spacer(minLength: 0)
            }
            .padding(.vertical, 3)
            .contentShape(Rectangle())
            .onTapGesture {
                content.selectEntry(entry, staged: staged)
            }
            .contextMenu {
                fileContextMenu(entry)
            }
            .accessibilityIdentifier("git-status.file.\(entry.path)")

            if content.selectedEntryID == entry.id {
                diffPeek()
            }
        }
    }

    @ViewBuilder
    private func pathLabel(_ entry: GitStatusFileEntry) -> some View {
        let name = (entry.path as NSString).lastPathComponent
        let directory = (entry.path as NSString).deletingLastPathComponent
        HStack(spacing: 4) {
            if let origPath = entry.origPath {
                Text(origPath)
                    .foregroundStyle(.secondary)
                Image(systemName: "arrow.right")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Text(name)
                .fontWeight(.medium)
            if !directory.isEmpty {
                Text(directory)
                    .foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .lineLimit(1)
        .truncationMode(.middle)
    }

    private func color(for tone: GitFileStatusKind.SemanticTone) -> Color {
        switch tone {
        case .positive: return .green
        case .caution: return .orange
        case .negative: return .red
        case .neutral: return .secondary
        }
    }

    /// (Review round 1, D2.) Caps the diff peek's rendered line count so a
    /// huge diff doesn't build a correspondingly deep `Text` concatenation
    /// on the main actor — each `+` in `partial = partial + ... + Text("\n")`
    /// below is itself an allocation, so an uncapped 50k-line diff was
    /// 50k of them.
    private static let diffPeekMaxLines = 2000

    @ViewBuilder
    private func diffPeek() -> some View {
        Group {
            if content.isDiffLoading {
                ProgressView()
                    .padding(8)
            } else if case .binary? = content.diffPeek {
                diffNote(GitStatusRemoteText.binaryDiff)
            } else if case .unavailable(let message?)? = content.diffPeek {
                diffNote(message)
            } else if case .text(let diffText, let cutShort)? = content.diffPeek, !diffText.isEmpty {
                let allLines = diffText.split(separator: "\n", omittingEmptySubsequences: false)
                let shownLines = allLines.prefix(Self.diffPeekMaxLines)
                let wasTruncated = allLines.count > Self.diffPeekMaxLines
                ScrollView(.horizontal) {
                    VStack(alignment: .leading, spacing: 0) {
                        shownLines
                            .reduce(into: Text("")) { partial, line in
                                partial = partial + diffLine(String(line)) + Text("\n")
                            }
                            .font(.system(.caption, design: .monospaced))
                        if wasTruncated {
                            Text("Diff truncated — showing first \(Self.diffPeekMaxLines) of \(allLines.count) lines.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .padding(.top, 4)
                        }
                        if cutShort {
                            Text(content.server.map { GitStatusRemoteText.serverTruncated(server: $0.name) } ?? GitStatusRemoteText.localTruncated)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .padding(.top, 4)
                        }
                    }
                    .padding(8)
                }
            } else {
                diffNote("No diff available.")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .textBackgroundColor).opacity(0.5))
        .accessibilityIdentifier("git-status.diff-peek")
    }

    private func diffNote(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(8)
    }

    private func diffLine(_ line: String) -> Text {
        if line.hasPrefix("+") {
            return Text(line).foregroundStyle(.green)
        } else if line.hasPrefix("-") {
            return Text(line).foregroundStyle(.red)
        }
        return Text(line).foregroundStyle(.primary)
    }

    /// `entry.path` is always relative to the repository toplevel, per
    /// `git status --porcelain=v2`'s own contract — regardless of what
    /// directory `git` was invoked in (review round 3, R1). Building these
    /// URLs from `content.directoryPath` (which can be a subdirectory of
    /// the repo) silently doubled the subdirectory into the path and
    /// pointed at a file that doesn't exist.
    private func absoluteFileURL(for entry: GitStatusFileEntry) -> URL {
        URL(fileURLWithPath: content.repositoryToplevelOrDirectoryPath).appendingPathComponent(entry.path)
    }

    /// A server's files are reachable only by path, so its rows offer Copy
    /// Path alone.
    @ViewBuilder
    private func fileContextMenu(_ entry: GitStatusFileEntry) -> some View {
        if content.server == nil {
            Button("Reveal in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([absoluteFileURL(for: entry)])
            }
        }
        Button("Copy Path") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(content.copyablePath(for: entry), forType: .string)
        }
        if content.server == nil {
            Button("Open in Default Editor") {
                NSWorkspace.shared.open(absoluteFileURL(for: entry))
            }
        }
    }

    // MARK: - Change Directory…

    /// A Finder panel for this Mac; a folder field for a server, whose path
    /// is sent as typed.
    private func changeDirectory() {
        if let server = content.server {
            serverFolderText = content.directoryPath
            highlightedSuggestion = nil
            content.beginEditingServerFolder(
                initialText: content.directoryPath,
                terminalFolders: ServerFolderSuggestions.terminalFolders(pin: server.pin, windows: appStore?.windows ?? []))
            isEditingServerFolder = true
        } else {
            presentChangeDirectoryPanel()
        }
    }

    private func presentChangeDirectoryPanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: content.directoryPath)
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            logger.info("change-directory: \(url.path, privacy: .private)")
            content.changeDirectory(to: url.path)
        }
    }
}
