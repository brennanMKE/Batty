// ServerFolderSuggestions.swift

import BelfryProtocol
import Foundation
import Observation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "ServerFolderSuggestions")

/// One row under the server folder field.
public nonisolated struct ServerFolderSuggestion: Identifiable, Equatable, Sendable {
    public enum Source: Sendable, Equatable {
        /// The folder of an open terminal on the server.
        case terminal
        /// A folder Git Status read on the server before.
        case recent
        /// A subfolder of the typed path, listed on the server.
        case completion
    }

    public var text: String
    public var source: Source
    public var id: String { text }

    public init(text: String, source: Source) {
        self.text = text
        self.source = source
    }
}

public nonisolated struct ServerFolderSuggestionList: Equatable, Sendable {
    public var items: [ServerFolderSuggestion]
    /// Says the folder has more entries than the server listed.
    public var note: String?

    public init(items: [ServerFolderSuggestion], note: String? = nil) {
        self.items = items
        self.note = note
    }
}

/// The pure parts of the suggestions: what to list for the typed text, which
/// entries complete it, and how the three sources merge.
nonisolated enum ServerFolderCompletion {
    static let maxTerminal = 5
    static let maxRecent = 5
    static let maxCompletions = 12

    /// What one `files/1 list` answers: a folder, with or without hidden names.
    struct Key: Hashable, Sendable {
        var listPath: String
        var includeHidden: Bool
    }

    struct Query: Equatable, Sendable {
        /// The folder to list, in the typed form.
        var listPath: String
        /// The typed text after the last `/`.
        var stem: String
        var includeHidden: Bool
        /// The typed text up to and including the last `/`; a completion is
        /// `base + name`, so the typed `~/…` form is kept.
        var base: String

        var key: Key { Key(listPath: listPath, includeHidden: includeHidden) }
    }

    /// Paths compare with one trailing `/` dropped.
    static func comparisonKey(_ path: String) -> String {
        path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    /// Nil when nothing should be listed: relative text, any `..` component,
    /// a path that can't be resolved here, a path that may raise a privacy
    /// prompt on the server, or one that passes through a symlink seen in an
    /// earlier listing, in any case. Suggestions are a convenience, so refusing too much is
    /// fine: a `..` after a symlink makes the server list the target's parent.
    static func query(for text: String, symlinks: Set<String> = []) -> Query? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") || trimmed.hasPrefix("~/"),
              let slash = trimmed.lastIndex(of: "/") else { return nil }
        let before = String(trimmed[..<slash])
        let listPath = before.isEmpty ? "/" : before
        let stem = String(trimmed[trimmed.index(after: slash)...])
        let base = String(trimmed[...slash])
        if hasParentComponent(trimmed) || hasParentComponent(listPath) { return nil }
        guard let listKey = ProtectedServerPath.normalized(listPath) else { return nil }
        if ProtectedServerPath.mayPrompt(listPath) || ProtectedServerPath.mayPrompt(trimmed) { return nil }
        let foldedLinks = Set(symlinks.map(ProtectedServerPath.folded))
        if prefixes(of: listKey).contains(where: { foldedLinks.contains(ProtectedServerPath.folded($0)) }) { return nil }
        return Query(listPath: listPath, stem: stem, includeHidden: stem.hasPrefix("."), base: base)
    }

    static func hasParentComponent(_ path: String) -> Bool {
        path.split(separator: "/").contains("..")
    }

    /// `~/a/b` gives `~`, `~/a` and `~/a/b`; `/a/b` gives `/a` and `/a/b`.
    /// `key` is a `ProtectedServerPath.normalized` path.
    static func prefixes(of key: String) -> [String] {
        let tilde = key == "~" || key.hasPrefix("~/")
        var parts = key.split(separator: "/").map(String.init)
        if tilde { parts.removeFirst() }
        var current = tilde ? "~" : ""
        var result = tilde ? ["~"] : []
        for part in parts {
            current += "/" + part
            result.append(current)
        }
        return result
    }

    /// The folders in `listing` that complete `stem`, as typed text, in the
    /// server's order.
    static func completions(from listing: FileListing, query: Query, stem: String) -> [String] {
        var result: [String] = []
        for entry in listing.entries {
            let isFolder = entry.kind == .directory || (entry.kind == .symlink && entry.targetKind == .directory)
            guard isFolder else { continue }
            if !query.includeHidden, entry.name.hasPrefix(".") { continue }
            guard stem.isEmpty || entry.name.range(of: stem, options: [.anchored, .caseInsensitive]) != nil else { continue }
            result.append(query.base + entry.name)
            if result.count == maxCompletions { break }
        }
        return result
    }

    static func isIncomplete(_ listing: FileListing) -> Bool {
        listing.totalCount > listing.entries.count
    }

    /// Every symlink in `listing`, as `ProtectedServerPath.normalized` paths.
    static func symlinks(in listing: FileListing, query: Query) -> [String] {
        listing.entries.filter { $0.kind == .symlink }.compactMap { ProtectedServerPath.normalized(query.base + $0.name) }
    }

    /// Terminals, then used before, then completions, each without what an
    /// earlier one already holds and without the typed text. Once `edited`,
    /// terminal and used-before folders show only when they start with it.
    static func merge(terminal: [String], recent: [String], completions: [String], typed: String,
                      edited: Bool) -> [ServerFolderSuggestion] {
        let trimmed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        var seen: Set<String> = trimmed.isEmpty ? [] : [comparisonKey(trimmed)]
        var items: [ServerFolderSuggestion] = []

        func add(_ folders: [String], as source: ServerFolderSuggestion.Source, cap: Int, filtered: Bool) {
            var added = 0
            for folder in folders where added < cap {
                guard !folder.isEmpty else { continue }
                if filtered, folder.range(of: trimmed, options: [.anchored, .caseInsensitive]) == nil { continue }
                guard seen.insert(comparisonKey(folder)).inserted else { continue }
                items.append(ServerFolderSuggestion(text: folder, source: source))
                added += 1
            }
        }

        let filters = edited && !trimmed.isEmpty
        add(terminal, as: .terminal, cap: maxTerminal, filtered: filters)
        add(recent, as: .recent, cap: maxRecent, filtered: filters)
        add(completions, as: .completion, cap: maxCompletions, filtered: false)
        return items
    }
}

/// Suggestions for the server folder field in Git Status: the server's open
/// terminals' folders, folders read there before, and subfolders of the typed
/// path from `files/1 list`.
///
/// Typing and focus only write unobserved state and restart a debounce on
/// `clock`. The one observed property, `answer`, is written after that sleep
/// and when a list answers, both async work this class owns. At most one list
/// is in flight: a cancelled `Task` doesn't free the server's read slot, so a
/// newer query waits as `pending` until the previous one answers. A list is
/// never sent with `touch` and never for a path `ProtectedServerPath` flags.
@MainActor
@Observable
public final class ServerFolderSuggestions {
    public static let debounce: Duration = .milliseconds(250)

    struct CompletionAnswer: Equatable {
        var key: ServerFolderCompletion.Key
        /// Nil when the list failed.
        var listing: FileListing?
    }

    /// The latest list answer for the current text, or nil.
    private(set) var answer: CompletionAnswer?

    @ObservationIgnored public let server: RemoteServerRef
    @ObservationIgnored let initialText: String
    @ObservationIgnored let terminalFolders: [String]
    @ObservationIgnored let recentFolders: [String]
    @ObservationIgnored private let data: any RemoteDataSubscribing
    @ObservationIgnored private let clock: any SchedulingClock

    @ObservationIgnored private var currentText: String
    @ObservationIgnored private var isFocused = false
    @ObservationIgnored private var isClosed = false
    @ObservationIgnored private var debounceTask: Task<Void, Never>?
    @ObservationIgnored private var requestTask: Task<Void, Never>?
    @ObservationIgnored private var files: (any RemoteDataSubscription)?
    @ObservationIgnored private var filesOpened = false
    /// The gate was closed or the subscription ended; nothing more is listed.
    @ObservationIgnored private var filesUnavailable = false
    @ObservationIgnored private var inFlight: ServerFolderCompletion.Query?
    @ObservationIgnored private var pending: ServerFolderCompletion.Query?
    @ObservationIgnored private var lastSent: ServerFolderCompletion.Key?
    @ObservationIgnored private var cache: [ServerFolderCompletion.Key: FileListing] = [:]
    @ObservationIgnored private var symlinks: Set<String> = []
    @ObservationIgnored private(set) var sentListRequestCount = 0

    public init(server: RemoteServerRef, initialText: String, terminalFolders: [String], recentFolders: [String],
                data: any RemoteDataSubscribing, clock: any SchedulingClock) {
        self.server = server
        self.initialText = initialText
        self.terminalFolders = terminalFolders
        self.recentFolders = recentFolders
        self.data = data
        self.clock = clock
        currentText = initialText
    }

    // MARK: Events from the field

    public func textChanged(_ text: String) {
        currentText = text
        guard isFocused else { return }
        scheduleFire()
    }

    public func setFieldFocused(_ focused: Bool) {
        guard !isClosed, focused != isFocused else { return }
        isFocused = focused
        if focused {
            scheduleFire()
        } else {
            debounceTask?.cancel()
        }
    }

    /// Idempotent. Nothing is delivered after it returns; a read the server
    /// already started finishes there and its answer is ignored.
    public func close() {
        guard !isClosed else { return }
        isClosed = true
        debounceTask?.cancel()
        requestTask?.cancel()
        files?.cancel()
        files = nil
        pending = nil
        inFlight = nil
    }

    // MARK: Suggestions

    /// Pure: reads `answer` and the snapshots taken at creation.
    public func suggestions(for text: String) -> ServerFolderSuggestionList {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let edited = !trimmed.isEmpty && text != initialText
        var completions: [String] = []
        var note: String?
        if let query = ServerFolderCompletion.query(for: text, symlinks: symlinks), let answer,
           answer.key == query.key, let listing = answer.listing {
            completions = ServerFolderCompletion.completions(from: listing, query: query, stem: query.stem)
            if ServerFolderCompletion.isIncomplete(listing) {
                note = String(localized: "\(server.name) has more folders here than Batty can check. Type the full name if it isn't listed.")
            }
        }
        let items = ServerFolderCompletion.merge(terminal: terminalFolders, recent: recentFolders,
                                                 completions: completions, typed: text, edited: edited)
        return ServerFolderSuggestionList(items: items, note: note)
    }

    // MARK: Listing

    private func scheduleFire() {
        guard !isClosed else { return }
        debounceTask?.cancel()
        let clock = clock
        debounceTask = Task { [weak self] in
            await clock.sleep(for: Self.debounce)
            guard !Task.isCancelled else { return }
            self?.fire()
        }
    }

    private func fire() {
        guard !isClosed, isFocused else { return }
        guard let query = ServerFolderCompletion.query(for: currentText, symlinks: symlinks) else {
            pending = nil
            if answer != nil { answer = nil }
            return
        }
        request(query)
    }

    private func request(_ query: ServerFolderCompletion.Query) {
        if let listing = cache[query.key] {
            pending = nil
            setAnswer(CompletionAnswer(key: query.key, listing: listing))
            return
        }
        // Also the query in flight. After a `limit` or `timedOut` the same
        // folder isn't asked again: no completions this time.
        if query.key == lastSent {
            pending = nil
            return
        }
        guard !filesUnavailable else { return }
        if inFlight != nil {
            pending = query
            return
        }
        send(query)
    }

    private func send(_ query: ServerFolderCompletion.Query) {
        if files == nil {
            let subscription = data.subscribe(server: server, open: RemoteGitStatusSource.filesOpen, paused: false) { [weak self] event in
                self?.handleFiles(event)
            }
            guard let subscription else {
                filesUnavailable = true
                pending = nil
                return
            }
            files = subscription
            filesOpened = false
        }
        guard filesOpened, let files else {
            pending = query
            return
        }
        pending = nil
        inFlight = query
        lastSent = query.key
        sentListRequestCount += 1
        // Never `touch`: a list must not raise a privacy prompt on the server.
        let params = try? JSONValue(encoding: FileListParams(path: query.listPath, directoriesOnly: true,
                                                             includeHidden: query.includeHidden ? true : nil))
        requestTask = Task { [weak self] in
            let outcome: Result<JSONValue, RemoteTerminalError>
            do throws(RemoteTerminalError) {
                outcome = .success(try await files.request(DataRequest(name: FilesService.Request.list, params: params)))
            } catch {
                outcome = .failure(error)
            }
            self?.handleAnswer(outcome, for: query)
        }
    }

    private func handleFiles(_ event: RemoteDataEvent) {
        guard !isClosed else { return }
        switch event {
        case .opened:
            filesOpened = true
            if inFlight == nil { requestPending() }
        case .notPermitted(let error), .ended(let error):
            logger.info("files/1 for folder suggestions on \(self.server.logLabel, privacy: .public) ended: \(error.kind.rawValue, privacy: .public)")
            if case .notPermitted = event { files?.cancel() }
            files = nil
            filesOpened = false
            filesUnavailable = true
            pending = nil
        case .snapshot, .events, .interrupted:
            break
        }
    }

    private func handleAnswer(_ outcome: Result<JSONValue, RemoteTerminalError>, for query: ServerFolderCompletion.Query) {
        guard !isClosed else { return }
        inFlight = nil
        var listing: FileListing?
        switch outcome {
        case .success(let json):
            if let decoded = try? json.decode(FileListing.self) {
                listing = decoded
                cache[query.key] = decoded
                symlinks.formUnion(ServerFolderCompletion.symlinks(in: decoded, query: query))
            } else {
                logger.info("list answer from \(self.server.logLabel, privacy: .public) didn't decode")
            }
        case .failure(let error):
            logger.info("list on \(self.server.logLabel, privacy: .public) failed: \(error.kind.rawValue, privacy: .public)")
        }
        if ServerFolderCompletion.query(for: currentText, symlinks: symlinks)?.key == query.key {
            setAnswer(CompletionAnswer(key: query.key, listing: listing))
        }
        requestPending()
    }

    /// A pending query was built before the last answer, which may have shown
    /// a symlink on its path, so it is built again from the current text with
    /// what is known now, and dropped if that refuses it.
    private func requestPending() {
        guard pending != nil else { return }
        pending = nil
        guard let query = ServerFolderCompletion.query(for: currentText, symlinks: symlinks) else { return }
        request(query)
    }

    private func setAnswer(_ new: CompletionAnswer) {
        if answer != new { answer = new }
    }

    // MARK: Terminal folders

    /// The folders of the open remote Tabs on the server `pin`, in order.
    static func terminalFolders(pin: String, tabs: some Sequence<TabRuntime>) -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        for tab in tabs {
            guard let remote = tab.remote, remote.server.pin == pin else { continue }
            let candidates = [remote.metadata?.workingDirectory, tab.terminal.workingDirectory, remote.requestedWorkingDirectory]
            guard let folder = candidates.lazy.compactMap({ $0 }).first(where: { !$0.isEmpty }) else { continue }
            if seen.insert(ServerFolderCompletion.comparisonKey(folder)).inserted {
                result.append(folder)
            }
        }
        return result
    }

    /// Every Window's Tabs, in Window, Session, Pane and Tab order.
    public static func terminalFolders(pin: String, windows: [WindowRuntime]) -> [String] {
        terminalFolders(pin: pin, tabs: windows.lazy.flatMap(\.sessions).flatMap(\.tree.allPanes).flatMap(\.tabs))
    }

    // MARK: Test support

    var debounceTaskForTesting: Task<Void, Never>? { debounceTask }
    var requestTaskForTesting: Task<Void, Never>? { requestTask }
    var pendingListPathForTesting: String? { pending?.listPath }
}
