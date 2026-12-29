// ProjectStore.swift

import BattyXPCCore
import Foundation
import Observation
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "ProjectStore")

public enum ProjectStoreError: Error, Sendable, Equatable {
    case emptyName
    case duplicateName(String)
    case applicationSupportUnavailable
    case noFileURL
    case unknownProject(UUID)
    /// `projects.json` exists but this store has never read it, so a write
    /// could replace Projects it knows nothing about.
    case fileUnreadable(path: String)
}

struct ProjectsFile: Encodable {
    static let currentVersion = 1
    var version: Int = ProjectsFile.currentVersion
    var projects: [Project]

    nonisolated private static func makeFormatter(fractional: Bool) -> ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = fractional ? [.withInternetDateTime, .withFractionalSeconds] : [.withInternetDateTime]
        return f
    }

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(makeFormatter(fractional: true).string(from: date))
        }
        return e
    }()

    /// `home` is this Mac's home folder.
    static func decoder(home: String = NSHomeDirectory()) -> JSONDecoder {
        let d = JSONDecoder()
        d.userInfo[.projectHome] = home
        d.dateDecodingStrategy = .custom { decoder in
            let string = try decoder.singleValueContainer().decode(String.self)
            guard let date = makeFormatter(fractional: true).date(from: string)
                    ?? makeFormatter(fractional: false).date(from: string) else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "invalid ISO 8601 date: \(string)"))
            }
            return date
        }
        return d
    }
}

/// The stored objects as they are, keys this Batty doesn't know included.
private struct RawProjectsFile: Decodable {
    let projects: [ProjectJSONValue]
}

/// Decodes one element without ever throwing, so a bad Project cannot drop
/// its neighbours.
private struct LossyProject: Decodable {
    let project: Project?
    init(from decoder: Decoder) throws {
        do {
            project = try Project(from: decoder)
        } catch {
            logger.error("dropping undecodable project: \(String(describing: error), privacy: .public)")
            project = nil
        }
    }
}

private struct LossyProjectsFile: Decodable {
    let version: Int?
    let elements: [LossyProject]
    enum CodingKeys: String, CodingKey { case version, projects }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version)
        elements = try c.decode([LossyProject].self, forKey: .projects)
    }
}

/// Hears of every change to the list, from any writer: a merge, the CLI, a
/// checkbox, an arriving image. Called synchronously from the event that made
/// the change, once it is stored, and never from a view update.
@MainActor
protocol ProjectStoreObserver: AnyObject {
    func projectStoreDidChange()
}

@MainActor
@Observable
public final class ProjectStore {
    public static let fileName = "projects.json"
    public static let backupFileName = "projects.json.bak"

    /// What the store last learned about `projects.json`. `loaded` means the
    /// bytes were read, even if they then failed to decode
    /// (`unreadableOriginal` covers that case). A store that wrote the file is
    /// loaded too, with no read behind it.
    private enum FileState { case loaded, absent, readFailed }

    public private(set) var projects: [Project]
    /// Why the last attempt to share failed, until a publish succeeds.
    public private(set) var syncError: String?

    private let fileURL: URL?
    private var fileState: FileState
    @ObservationIgnored private let fileManager: FileManager
    /// The bytes of a file that could not be fully loaded. Copied to the next
    /// unused `projects.json.bak…` before a save by the user overwrites it.
    @ObservationIgnored private var unreadableOriginal: Data?
    /// What `projects.json` held when this store last read or wrote it; nil
    /// when it was missing. Other bytes there are someone else's save.
    @ObservationIgnored private var seenBytes: Data?
    /// A merge skipped because the file couldn't be read or fully loaded, or
    /// one that couldn't be saved. It runs at the first read when it can,
    /// because the backend won't report that change again.
    @ObservationIgnored private var mergeIsDue = false
    /// Records already in the history as `olderThanThisMac`, so that not every
    /// merge reads it again.
    @ObservationIgnored private var keptOlderRecords: Set<ProjectSyncRecord> = []
    /// Random, so two Macs whose clocks are behind don't give two edits of one
    /// version the same date; neither Mac would then take the other's.
    @ObservationIgnored private let stampStep: Int
    @ObservationIgnored private let clock: @MainActor () -> Date
    @ObservationIgnored private let readFile: @MainActor (URL) throws -> Data
    @ObservationIgnored private let backend: (any ProjectSyncBackend)?
    @ObservationIgnored private let home: String
    /// Runs while a backend is present; ends when its `changes` stream does.
    @ObservationIgnored private(set) var syncTask: Task<Void, Never>?
    /// With false, records, merges and `projects.json` are what they were
    /// before images synced (`docs/feature-flags.md`).
    @ObservationIgnored let sharedImagesEnabled: Bool
    /// After a commit that may change a Shared Project's image. True for a
    /// user's save or share, false for a merge, which must not prompt.
    @ObservationIgnored var onSharedImagesChanged: (@MainActor (_ userInitiated: Bool) -> Void)?

    /// Called after a merge commit with the Projects whose definition a newer
    /// remote record replaced; never new Projects, deletions or withdrawals.
    /// Runs before `onSharedImagesChanged`, so a Session it marks as waiting
    /// on an image is marked when the image pass runs.
    @ObservationIgnored var onRemoteMerge: (@MainActor ([ProjectRemoteChange]) -> Void)?

    private struct WeakObserver { weak var value: (any ProjectStoreObserver)? }
    @ObservationIgnored private var observers: [WeakObserver] = []

    /// Held weakly.
    func addObserver(_ observer: any ProjectStoreObserver) {
        observers.removeAll { $0.value == nil }
        observers.append(WeakObserver(value: observer))
    }

    private func tellObservers() {
        for observer in observers { observer.value?.projectStoreDidChange() }
    }

    /// While the file isn't fully loaded, a change stays in memory.
    private func replaceInMemory(_ updated: [Project]) {
        projects = updated
        tellObservers()
    }

    /// Without a `fileURL` nothing is loaded and every write throws
    /// `noFileURL`. The app passes `canonicalFileURL()`.
    public init(
        fileURL: URL? = nil,
        fileManager: FileManager = .default,
        clock: @escaping @MainActor () -> Date = { Date() },
        backend: (any ProjectSyncBackend)? = nil,
        home: String = NSHomeDirectory(),
        readFile: @escaping @MainActor (URL) throws -> Data = { try Data(contentsOf: $0) },
        sharedImagesEnabled: Bool = false,
        stampStep: Int = .random(in: 1...999)
    ) {
        self.stampStep = stampStep
        self.sharedImagesEnabled = sharedImagesEnabled
        self.fileManager = fileManager
        self.clock = clock
        self.backend = backend
        self.home = home
        self.readFile = readFile
        UserDataFolders.checkNotRealUserData(fileURL, "ProjectStore")
        self.fileURL = fileURL
        let bytes: Data?
        let state: FileState
        switch Self.read(fileURL: fileURL, readFile: readFile, isRetry: false) {
        case .absent: (bytes, state) = (nil, .absent)
        case .failed: (bytes, state) = (nil, .readFailed)
        case .contents(let data): (bytes, state) = (data, .loaded)
        }
        let loaded = bytes.map { Self.parse($0, home: home) }
        self.projects = loaded?.projects ?? []
        self.unreadableOriginal = loaded?.unreadableOriginal
        self.seenBytes = bytes
        self.fileState = state
        if let backend {
            backend.onSyncError = { [weak self] error in
                self?.syncError = error.localizedDescription
            }
            let changes = backend.changes
            syncTask = Task { [weak self] in
                for await _ in changes {
                    guard let self else { return }
                    self.mergeRemote()
                }
            }
        }
    }

    public static func canonicalFileURL(
        fileManager: FileManager = .default,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        processBundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) throws -> URL {
        guard let appSupport = UserDataFolders.applicationSupport(fileManager: fileManager, processBundleIdentifier: processBundleIdentifier) else {
            throw ProjectStoreError.applicationSupportUnavailable
        }
        return appSupport
            .appendingPathComponent(SessionNameCache.resolvedDirectoryName(bundleIdentifier: bundleIdentifier), isDirectory: true)
            .appendingPathComponent(fileName)
    }

    public var url: URL? { fileURL }

    /// The path of a `projects.json` this store could not read. While set the
    /// list is empty and every write is refused.
    public var unreadableFilePath: String? {
        fileState == .readFailed ? fileURL?.path : nil
    }

    /// Reads the file again, so Projects return without a relaunch once it can
    /// be read, and what another program saved in it shows. It may write
    /// `projects`: call it from an event, never from a view's body.
    public func retryLoadIfNeeded() {
        do {
            try reconcileWithFile()
        } catch {
            logger.debug("projects not read again: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Whether `projects` may leave out Projects the file holds: the file
    /// couldn't be read, couldn't be decoded, dropped entries, or is a newer
    /// version. A Project missing from the list then isn't known to be deleted.
    var listMayOmitProjects: Bool {
        fileState == .readFailed || unreadableOriginal != nil
    }

    /// Whether a Project this list doesn't show may still exist: in a file this
    /// store hasn't read, dropped from a file that didn't fully load, or kept
    /// in a `projects.json.bak…`. The history doesn't count: a Project
    /// restored from it may lack its image.
    var mayReferenceUnlistedImages: Bool {
        if listMayOmitProjects { return true }
        guard let fileURL else { return false }
        return !writer.backups(for: fileURL).isEmpty
    }

    private var writer: AtomicFileWriter { AtomicFileWriter(fileManager: fileManager) }

    /// The image paths `projects.json` names now, which another running copy may
    /// have saved since this list was read. Nil unless the whole file can be
    /// trusted: it is absent, can't be read or decoded, drops a Project, or has
    /// a newer version.
    func imagePathsInFile() -> Set<String>? {
        guard let fileURL,
              let data = try? readFile(fileURL),
              let file = try? Self.decodeFile(data, home: home),
              file.dropped == 0, file.newerVersion == nil
        else { return nil }
        return Set(file.projects.flatMap(\.allBackgroundImagePaths))
    }

    /// The digests `projects.json`'s `sharedImage` values name, which a Project
    /// waiting for its image has no path for. Nil on the same terms as
    /// `imagePathsInFile()`.
    func sharedImageDigestsInFile() -> Set<String>? {
        guard let fileURL,
              let data = try? readFile(fileURL),
              let file = try? Self.decodeFile(data, home: home),
              file.dropped == 0, file.newerVersion == nil
        else { return nil }
        return Set(file.projects.compactMap { $0.sharedImage?.digest }).union(file.projects.flatMap(\.tabCustomDigests))
    }

    /// Every digest some Project may still need: the backend's records, this
    /// list and `projects.json`. Nil unless all of them can be trusted, because
    /// the sweep deletes what this leaves out and another Mac may need it.
    func namedSharedImageDigestsIfTrusted() -> Set<String>? {
        guard let backend, backend.snapshotIsAuthoritative, !mayReferenceUnlistedImages else { return nil }
        let snapshot = backend.snapshot()
        guard !backend.snapshotSkippedEntries, imagePathsInFile() != nil, let inFile = sharedImageDigestsInFile() else { return nil }
        var named = inFile.union(projects.compactMap { $0.sharedImage?.digest }).union(projects.flatMap(\.tabCustomDigests))
        for entry in snapshot.values {
            guard case .record(let record) = entry else { continue }
            if case .named(let digest, _)? = record.background?.image {
                named.insert(digest)
            }
            for tab in record.layout.backgroundEntries {
                if let digest = tab.image?.digest { named.insert(digest) }
            }
        }
        return named
    }

    /// `imagePathsInFile()` can't tell an absent file from an unreadable one.
    var fileIsAbsent: Bool {
        guard let fileURL else { return true }
        return !fileManager.fileExists(atPath: fileURL.path)
    }

    /// Whether `projects.json` names this image for a Project whose entry in
    /// this list doesn't: another running copy saved it since this list was read.
    func fileNamesImageTheListDoesNot(digest: String) -> Bool {
        guard let fileURL, let data = try? readFile(fileURL), let file = try? Self.decodeFile(data, home: home) else { return false }
        func names(_ project: Project?) -> Bool {
            project?.allBackgroundImagePaths.contains { TerminalBackgroundImageImporter.digest(ofPath: $0) == digest } ?? false
        }
        return file.projects.contains { names($0) && !names(project(id: $0.id)) }
    }

    public func project(id: UUID) -> Project? {
        projects.first { $0.id == id }
    }

    /// Case-insensitive exact match on the trimmed name.
    public func project(named name: String) -> Project? {
        let key = Self.nameKey(name)
        return projects.first { Self.nameKey($0.name) == key }
    }

    /// Replaces the Project with the same id in place, or appends it. Throws
    /// `emptyName` / `duplicateName` (names are unique case-insensitively,
    /// since the CLI opens by name) without changing anything. A failed write
    /// rolls the in-memory list back and rethrows. `project` is taken as an
    /// edit of the version in this list: what the file or iCloud changed since
    /// is merged first, and kept where the edit left it alone.
    public func upsert(_ project: Project) throws {
        let edited = self.project(id: project.id)
        try requireReadableFile()
        try applyRemote()
        var project = project
        var overruled: [Project] = []
        if let edited, let stored = self.project(id: project.id), stored != edited {
            let rebased = ProjectDraft.normalized(project).rebased(from: ProjectDraft.normalized(edited), onto: ProjectDraft.normalized(stored))
            if !rebased.conflicts.isEmpty { overruled = [stored] }
            project = rebased.project
        }
        try put(project, replacing: self.project(id: project.id) ?? edited, overruled: overruled)
    }

    /// `upsert` for a caller that asks the user about conflicts. `seen` is the
    /// stored Project it checked against, nil when there was none. When the
    /// file or iCloud has another version by now, nothing is saved and this
    /// returns false; the list then has that version.
    func upsert(_ project: Project, replacing seen: Project?) throws -> Bool {
        try requireReadableFile()
        try applyRemote()
        guard self.project(id: project.id) == seen else { return false }
        try put(project, replacing: seen, overruled: [])
        return true
    }

    /// The save itself. The caller has just read the file and merged.
    private func put(_ project: Project, replacing replaced: Project?, overruled: [Project]) throws {
        var project = project.withoutRemote
        // What a host was used for since this edit began stays.
        project.hosts.merge(self.project(id: project.id)?.hosts ?? [:]) { _, stored in stored }
        project.name = project.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !project.name.isEmpty else { throw ProjectStoreError.emptyName }
        let key = Self.nameKey(project.name)
        if projects.contains(where: { $0.id != project.id && Self.nameKey($0.name) == key }) {
            throw ProjectStoreError.duplicateName(project.name)
        }
        // Another name is one the user chose, for every Mac.
        project.sharedName = project.isShared && replaced?.name == project.name ? replaced?.sharedName : nil
        project.modifiedAt = nextStamp(after: replaced)
        if sharedImagesEnabled {
            project.sharedImage = project.isShared
                ? ProjectSharedImage.forSave(draft: project, stored: self.project(id: project.id))
                : nil
        }
        var updated = projects
        let wasShared: Bool
        if let index = updated.firstIndex(where: { $0.id == project.id }) {
            wasShared = updated[index].isShared
            updated[index] = project
        } else {
            wasShared = false
            updated.append(project)
        }
        if project.isShared { try checkShare(project) }
        try addToHistory(overruled, as: .replacedByThisMac)
        try commit(updated)
        if project.isShared {
            publish(project)
        } else if wasShared {
            backend?.withdraw(id: project.id)
        }
        if project.isShared || wasShared { onSharedImagesChanged?(true) }
    }

    /// Later than now and than the version it replaces, in whole milliseconds,
    /// so an edit wins on every Mac over what it was made from, whatever this
    /// Mac's clock says.
    private func nextStamp(after replaced: Project?) -> Date {
        let now = clock().wholeMilliseconds
        guard let date = replaced?.modifiedAt?.wholeMilliseconds, date >= now else { return Date(wholeMilliseconds: now) }
        return Date(wholeMilliseconds: date + Int64(stampStep))
    }

    /// Runs before the local commit, so a refused share changes nothing.
    private func checkShare(_ project: Project) throws {
        do {
            try backend?.check(project.syncRecord(home: home, carriesSharedImage: sharedImagesEnabled))
        } catch {
            syncError = error.localizedDescription
            throw error
        }
    }

    /// Runs after the local commit, so a save that failed sends nothing. The
    /// Project is saved by now, so a refusal, which `checkShare` rules out, is
    /// only shown.
    private func publish(_ project: Project) {
        guard let backend else { return }
        do {
            try backend.publish(project.syncRecord(home: home, carriesSharedImage: sharedImagesEnabled))
            syncError = nil
        } catch {
            logger.error("publish failed after the save: \(error.localizedDescription, privacy: .public)")
            syncError = error.localizedDescription
        }
    }

    public func delete(id: UUID) throws {
        try requireReadableFile()
        guard let existing = project(id: id) else { throw ProjectStoreError.unknownProject(id) }
        try commit(projects.filter { $0.id != id })
        if existing.isShared { backend?.tombstone(id: id, deletedAt: clock()) }
    }

    /// Flips the flag and stamps `modifiedAt`, since sharing changes the
    /// definition's membership. While the file on disk could not be fully
    /// loaded, only memory is updated, as for `recordOpen`.
    public func setShared(id: UUID, _ shared: Bool) throws {
        try requireReadableFile()
        try applyRemote()
        guard let index = projects.firstIndex(where: { $0.id == id }) else { throw ProjectStoreError.unknownProject(id) }
        var updated = projects
        let wasShared = updated[index].isShared
        updated[index].isShared = shared
        if !shared { updated[index].sharedName = nil }
        updated[index].modifiedAt = nextStamp(after: updated[index])
        if sharedImagesEnabled {
            if !shared {
                updated[index].sharedImage = nil
            } else if !wasShared || updated[index].sharedImage == nil {
                updated[index].sharedImage = updated[index].background?.imagePath.flatMap(ProjectSharedImage.named(fromPath:))
            }
        }
        if shared { try checkShare(updated[index]) }
        if unreadableOriginal != nil {
            replaceInMemory(updated)
            logger.notice("setShared: projects file not fully loaded; keeping the flag in memory only")
        } else {
            try commit(updated)
        }
        if shared {
            publish(updated[index])
        } else if wasShared {
            backend?.withdraw(id: id)
        }
        onSharedImagesChanged?(true)
    }

    /// Applies the backend's entries to the list. This is the one write to
    /// `projects.json` that is not a direct user action. It runs on a backend
    /// change, and when the store first reads a file it couldn't read or find
    /// before. A file that could not be read or fully loaded is left alone.
    func mergeRemote() {
        guard let backend, backend.isAvailable else { return }
        do {
            try reconcileWithFile()
        } catch {
            mergeIsDue = true
            logger.notice("mergeRemote: projects file can't be read or taken over; skipping")
            return
        }
        mergeAfterRead()
    }

    /// A merge no save waits for. One that fails is tried again at the next read.
    private func mergeAfterRead() {
        do {
            try applyRemote()
        } catch {
            logger.error("mergeRemote: save failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// The merge itself. The caller has just read the file. Throws when the
    /// merged list, or a version it replaces, can't be saved; the list is then
    /// what it was.
    private func applyRemote() throws {
        guard let backend, backend.isAvailable else { return }
        // Until this one is done, whatever stops it.
        mergeIsDue = true
        guard unreadableOriginal == nil else {
            logger.notice("mergeRemote: projects file not fully loaded; skipping")
            return
        }
        let before = projects
        let remote = backend.snapshot()
        let merged = ProjectSyncMerge.apply(
            remote: remote, to: before, home: home, now: clock(),
            withdrawAbsent: backend.snapshotIsAuthoritative,
            honorsSharedImages: sharedImagesEnabled)
        keepOlderVersions(in: remote, than: before)
        if merged != before {
            try keepReplaced(before, by: merged)
            try commit(merged)
        }
        mergeIsDue = false
        guard merged != before else { return }
        let changes = merged.compactMap { project -> ProjectRemoteChange? in
            guard project.isShared,
                  let previous = before.first(where: { $0.id == project.id }),
                  previous.modifiedAt != project.modifiedAt || previous.name != project.name, previous != project else { return nil }
            return ProjectRemoteChange(previous: previous, merged: project)
        }
        if !changes.isEmpty { onRemoteMerge?(changes) }
        onSharedImagesChanged?(false)
    }

    /// Puts what a merge replaces or deletes in the history.
    private func keepReplaced(_ before: [Project], by merged: [Project]) throws {
        let current = Dictionary(merged.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let deleted = before.filter { current[$0.id] == nil }
        let replaced = before.filter { project in
            guard let successor = current[project.id] else { return false }
            return successor.modifiedAt != project.modifiedAt && Self.loses(project, to: successor)
        }
        guard !deleted.isEmpty || !replaced.isEmpty else { return }
        try history?.add(
            storedObjects(of: deleted).map { .init(project: $0, reason: .deletedByAnotherMac) }
                + storedObjects(of: replaced).map { .init(project: $0, reason: .replacedByAnotherMac) },
            at: clock())
    }

    /// iCloud's older versions of this Mac's Projects replace nothing here, so
    /// a failure to keep them stops nothing.
    private func keepOlderVersions(in remote: [UUID: ProjectSyncEntry], than local: [Project]) {
        var records: [ProjectSyncRecord] = []
        var objects: [ProjectJSONValue] = []
        for (record, project, older) in ProjectSyncMerge.olderVersions(remote: remote, than: local, home: home, honorsSharedImages: sharedImagesEnabled)
        where !keptOlderRecords.contains(record) {
            var renamed = older
            renamed.name = project.name
            guard Self.loses(renamed, to: project) else { continue }
            records.append(record)
            objects += storedObjects(of: [older])
        }
        guard !objects.isEmpty else { return }
        do {
            try history?.add(objects, reason: .olderThanThisMac, at: clock())
            keptOlderRecords.formUnion(records)
        } catch {
            logger.error("older iCloud versions not kept: \(error.localizedDescription, privacy: .public)")
        }
    }

    private var history: ProjectHistory? {
        guard let fileURL else { return nil }
        let url = fileURL.deletingLastPathComponent().appendingPathComponent(ProjectHistory.fileName)
        return ProjectHistory(url: url, fileManager: fileManager)
    }

    private func addToHistory(_ projects: [Project], as reason: ProjectHistory.Reason) throws {
        try history?.add(storedObjects(of: projects), reason: reason, at: clock())
    }

    /// Puts `ids` first in the given order; Projects not listed keep their
    /// relative order after them. Unknown ids are ignored.
    public func reorder(_ ids: [UUID]) throws {
        try requireReadableFile()
        var remaining = projects
        var ordered: [Project] = []
        for id in ids {
            if let index = remaining.firstIndex(where: { $0.id == id }) {
                ordered.append(remaining.remove(at: index))
            }
        }
        try commit(ordered + remaining)
    }

    /// Sets `lastOpenedAt` on the Project and saves. A failed write rolls the
    /// in-memory list back and rethrows. While the file on disk could not be
    /// fully loaded (a dropped Project or a newer version), only memory is
    /// updated: opening a Project must not rewrite a file the user has not
    /// explicitly saved.
    /// `pin` is the host it opened on, nil for this Mac.
    public func recordOpen(id: UUID, at date: Date, onHost pin: String? = nil) throws {
        try requireReadableFile()
        guard let index = projects.firstIndex(where: { $0.id == id }) else { throw ProjectStoreError.unknownProject(id) }
        var updated = projects
        updated[index].lastOpenedAt = date
        if let pin { updated[index].hosts[pin, default: ProjectHostUse()].lastOpenedAt = date }
        if unreadableOriginal != nil {
            replaceInMemory(updated)
            logger.notice("recordOpen: projects file not fully loaded; keeping lastOpenedAt in memory only")
            return
        }
        try commit(updated)
    }

    /// Stores one startup-command approval and leaves the others. Device state, like `recordOpen`:
    /// it does not stamp `modifiedAt` or reach the backend, and while the file
    /// on disk could not be fully loaded only memory is updated.
    public func recordApproval(id: UUID, _ approval: ProjectStartupApproval) throws {
        try requireReadableFile()
        guard let index = projects.firstIndex(where: { $0.id == id }) else { throw ProjectStoreError.unknownProject(id) }
        var updated = projects
        switch approval {
        case .thisMac(let hash): updated[index].approvedCommandsHash = hash
        case .host(let pin, let hash): updated[index].hosts[pin, default: ProjectHostUse()].approvedHash = hash
        }
        if unreadableOriginal != nil {
            replaceInMemory(updated)
            logger.notice("recordApproval: projects file not fully loaded; keeping the approval in memory only")
            return
        }
        try commit(updated)
    }

    /// Clears the path of every Project naming this image and keeps its fit,
    /// position and opacities. Device state, like `recordApproval`: the path
    /// never syncs, so this does not stamp `modifiedAt` or reach the backend.
    /// A `sharedImage` naming it goes too, so the image isn't downloaded again.
    func clearBackgroundImage(digest: String) throws {
        try requireReadableFile()
        var updated = projects
        var changed = false
        for index in updated.indices {
            if updated[index].sharedImage?.digest == digest {
                updated[index].sharedImage = nil
                changed = true
            }
            func names(_ settings: TerminalBackgroundSettings) -> Bool {
                settings.imagePath.flatMap(TerminalBackgroundImageImporter.digest(ofPath:)) == digest
            }
            if updated[index].layout.backgroundEntries.contains(where: { $0.background.map(names) ?? false }) {
                updated[index].layout = updated[index].layout.mappingTabBackgrounds { names($0) ? $0.withImagePath(nil) : $0 }
                changed = true
            }
            guard let background = updated[index].background, names(background) else { continue }
            updated[index].background = background.withImagePath(nil)
            changed = true
        }
        guard changed else { return }
        if unreadableOriginal != nil {
            replaceInMemory(updated)
            logger.notice("clearBackgroundImage: projects file not fully loaded; keeping the change in memory only")
            return
        }
        try commit(updated)
    }

    /// An image from another Mac has arrived. Device state, like
    /// `recordApproval`: no stamp and no publish. Does nothing, returning false,
    /// unless the Project still names this digest, since the user may have
    /// picked another image during the download.
    @discardableResult
    func setResolvedSharedImage(id: UUID, digest: String, path: String) throws -> Bool {
        try requireReadableFile()
        guard let index = projects.firstIndex(where: { $0.id == id }),
              projects[index].sharedImage?.digest == digest,
              let background = projects[index].background
        else { return false }
        var updated = projects
        updated[index].background = background.withImagePath(path)
        if unreadableOriginal != nil {
            replaceInMemory(updated)
            logger.notice("setResolvedSharedImage: projects file not fully loaded; keeping the path in memory only")
            return true
        }
        try commit(updated)
        return true
    }

    /// A Tab's image has been found or has arrived on this Mac. Device state:
    /// no stamp and no publish. Sets the path on every Tab of the Project that
    /// names `identity`; false when none does.
    @discardableResult
    func setResolvedTabImage(projectID: UUID, identity: ProjectTabImage, path: String) throws -> Bool {
        try requireReadableFile()
        guard let index = projects.firstIndex(where: { $0.id == projectID }) else { return false }
        let project = projects[index]
        guard project.layout.backgroundEntries.contains(where: { $0.image == identity && $0.background != nil && $0.background?.imagePath != path }) else {
            return false
        }
        var updated = projects
        updated[index].layout = project.layout.mappingBackgroundEntries { entry in
            guard entry.image == identity, let background = entry.background else { return entry }
            var entry = entry
            entry.background = background.withImagePath(path)
            return entry
        }
        try commitDeviceState(updated, "setResolvedTabImage")
        return true
    }

    /// Paths the downloaded cache evicted. Device state, like
    /// `setResolvedTabImage`: the identities stay, so a later open fetches again.
    func clearTabImagePaths(_ paths: Set<String>) throws {
        guard !paths.isEmpty else { return }
        try requireReadableFile()
        var updated = projects
        var changed = false
        for index in updated.indices where updated[index].tabBackgroundImagePaths.contains(where: paths.contains) {
            updated[index].layout = updated[index].layout.mappingTabBackgrounds { settings in
                settings.imagePath.map(paths.contains) == true ? settings.withImagePath(nil) : settings
            }
            changed = true
        }
        guard changed else { return }
        try commitDeviceState(updated, "clearTabImagePaths")
    }

    private func commitDeviceState(_ updated: [Project], _ caller: String) throws {
        if unreadableOriginal != nil {
            replaceInMemory(updated)
            logger.notice("\(caller, privacy: .public): projects file not fully loaded; keeping the change in memory only")
            return
        }
        try commit(updated)
    }

    private func commit(_ updated: [Project]) throws {
        let previous = projects
        projects = updated
        do {
            try writeFile()
        } catch {
            projects = previous
            logger.error("projects save failed: \(error.localizedDescription, privacy: .public)")
            throw error
        }
        if previous != updated { tellObservers() }
    }

    public func save() throws {
        try requireReadableFile()
        try writeFile()
    }

    /// Runs first in every mutator, because each builds its new list from
    /// `projects`, which a heal replaces.
    private func requireReadableFile() throws {
        try reconcileWithFile()
    }

    /// Reads the file and takes over what changed in it. Throws when it can't
    /// be read, or when what it replaces can't be stored in the history; the
    /// list then stays as it is, and nothing may be written.
    private func reconcileWithFile() throws {
        switch Self.read(fileURL: fileURL, readFile: readFile, isRetry: true) {
        case .absent:
            // A loaded list stays, and the next save creates the file again.
            seenBytes = nil
            if fileState != .loaded { setFileState(.absent) }
            if mergeIsDue { mergeAfterRead() }
        case .failed:
            if fileState != .loaded { setFileState(.readFailed) }
            throw ProjectStoreError.fileUnreadable(path: fileURL?.path ?? "")
        case .contents(let data):
            if fileState == .loaded, data == seenBytes {
                if mergeIsDue { mergeAfterRead() }
                return
            }
            try takeOver(data)
        }
    }

    /// Makes `data` the list. A file that didn't fully load can't show that a
    /// Project was deleted, so the ones only this list has are kept. A merge
    /// follows, because a backend change skipped while the file was unread
    /// won't be sent again.
    private func takeOver(_ data: Data) throws {
        let parsed = Self.parse(data, home: home)
        let isComplete = parsed.unreadableOriginal == nil
        let current = Dictionary(parsed.projects.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let replaced = projects.filter { project in
            guard let successor = current[project.id] else { return isComplete }
            return Self.loses(project, to: successor)
        }
        if !replaced.isEmpty {
            do {
                try addToHistory(replaced, as: .fileChanged)
            } catch {
                logger.error("projects file changed, but the replaced projects can't be kept: \(error.localizedDescription, privacy: .public)")
                throw error
            }
        }
        let updated = isComplete ? parsed.projects : Self.keeping(projects, notIn: parsed.projects)
        logger.notice("projects file read again (\(updated.count) projects, \(replaced.count) replaced)")
        let isChanged = projects != updated
        if isChanged { projects = updated }
        unreadableOriginal = parsed.unreadableOriginal
        seenBytes = data
        setFileState(.loaded)
        if isChanged { tellObservers() }
        mergeAfterRead()
    }

    /// Whether `other` lacks something set in `project`. Compared as a save and a
    /// read would leave them, since a value in memory can be written differently.
    private static func loses(_ project: Project, to other: Project) -> Bool {
        func saved(_ project: Project) -> Project {
            guard let data = try? ProjectsFile.encoder.encode(project) else { return project }
            return (try? ProjectsFile.decoder().decode(Project.self, from: data)) ?? project
        }
        return project.isReplaced(by: other) && saved(project).isReplaced(by: saved(other))
    }

    /// Each Project as `projects.json` holds it, with the keys this Batty
    /// doesn't know, or as a save would write it when the file has another
    /// version.
    private func storedObjects(of projects: [Project]) -> [ProjectJSONValue] {
        guard !projects.isEmpty else { return [] }
        let stored = seenBytes.map { Self.storedObjects(in: $0, home: home) } ?? [:]
        return projects.compactMap { project in
            if let (original, object) = stored[project.id], !Self.loses(project, to: original), original.modifiedAt?.wholeMilliseconds == project.modifiedAt?.wholeMilliseconds {
                return object
            }
            guard let encoded = try? ProjectsFile.encoder.encode(project) else { return nil }
            return try? ProjectsFile.decoder().decode(ProjectJSONValue.self, from: encoded)
        }
    }

    private static func storedObjects(in data: Data, home: String) -> [UUID: (project: Project, object: ProjectJSONValue)] {
        guard let file = try? ProjectsFile.decoder().decode(RawProjectsFile.self, from: data) else { return [:] }
        var result: [UUID: (project: Project, object: ProjectJSONValue)] = [:]
        for object in file.projects {
            guard let encoded = try? ProjectsFile.encoder.encode(object),
                  let project = try? ProjectsFile.decoder(home: home).decode(Project.self, from: encoded),
                  result[project.id] == nil
            else { continue }
            result[project.id] = (project, object)
        }
        return result
    }

    /// `list` in its order with the versions in `file`, then what only `file`
    /// has. One only `list` has gets another name if `file` uses its name,
    /// because a load drops the second of two.
    private static func keeping(_ list: [Project], notIn file: [Project]) -> [Project] {
        var rest = file
        var names = Set(file.map { nameKey($0.name) })
        var result: [Project] = []
        for project in list {
            if let index = rest.firstIndex(where: { $0.id == project.id }) {
                result.append(rest.remove(at: index))
                continue
            }
            var kept = project
            var counter = 2
            while !names.insert(nameKey(kept.name)).inserted {
                kept.name = "\(project.name) \(counter)"
                counter += 1
            }
            result.append(kept)
        }
        return result + rest
    }

    /// Idempotent, because every read sets it and views observe it.
    private func setFileState(_ state: FileState) {
        if fileState != state { fileState = state }
    }

    /// Encodes first, so an encode failure never touches the file.
    private func writeFile() throws {
        guard let fileURL else { throw ProjectStoreError.noFileURL }
        guard fileState != .readFailed else { throw ProjectStoreError.fileUnreadable(path: fileURL.path) }
        let data = try ProjectsFile.encoder.encode(ProjectsFile(projects: projects))
        if let original = unreadableOriginal {
            try writer.createFolder(for: fileURL)
            let backup = try writer.keepBackup(of: original, for: fileURL)
            logger.error("preserved unreadable projects file at \(backup.path, privacy: .public)")
        }
        try keepServers()
        try writer.write(data, to: fileURL, expecting: .contents(seenBytes))
        unreadableOriginal = nil
        seenBytes = data
        setFileState(.loaded)
        logger.debug("projects saved (\(self.projects.count) projects, \(data.count) bytes)")
    }

    /// Puts every Project the file still has with a server in the history,
    /// because the write leaves the server out. Throws when it can't be kept.
    private func keepServers() throws {
        guard let seenBytes, let file = try? JSONDecoder().decode(RawProjectsFile.self, from: seenBytes) else { return }
        let withServer = file.projects.filter { value in
            guard case .object(let object) = value, let remote = object["remote"] else { return false }
            return remote != .null
        }
        guard !withServer.isEmpty else { return }
        try history?.add(withServer, reason: .serverRemoved, at: clock())
    }

    private static func nameKey(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private enum ReadResult { case absent, failed, contents(Data) }

    /// The read alone tells a missing file from an unreadable one: `fileExists`
    /// is also false under a parent folder that can't be searched.
    private static func read(
        fileURL: URL?,
        readFile: @MainActor (URL) throws -> Data,
        isRetry: Bool
    ) -> ReadResult {
        guard let fileURL else { return .absent }
        do {
            return .contents(try readFile(fileURL))
        } catch {
            let nsError = error as NSError
            if nsError.domain == NSCocoaErrorDomain, nsError.code == NSFileReadNoSuchFileError {
                return .absent
            }
            if isRetry {
                logger.debug("projects read still failing (\(error.localizedDescription, privacy: .public))")
            } else {
                logger.error("projects read failed (\(error.localizedDescription, privacy: .public)); showing none and refusing writes until it can be read")
            }
            return .failed
        }
    }

    /// `unreadableOriginal` is `data` when it didn't fully load.
    private static func parse(_ data: Data, home: String) -> (projects: [Project], unreadableOriginal: Data?) {
        do {
            let file = try decodeFile(data, home: home)
            if let newerVersion = file.newerVersion {
                logger.error("projects file version \(newerVersion) is newer than \(ProjectsFile.currentVersion); keeping the original until the next save")
            }
            logger.debug("projects loaded (\(file.projects.count) projects, \(file.dropped) dropped)")
            return (file.projects, file.dropped > 0 || file.newerVersion != nil ? data : nil)
        } catch {
            logger.error("projects file unreadable (\(String(describing: error), privacy: .public)); keeping the original until the next save")
            return ([], data)
        }
    }

    private static func decodeFile(_ data: Data, home: String) throws -> (projects: [Project], dropped: Int, newerVersion: Int?) {
        let file = try ProjectsFile.decoder(home: home).decode(LossyProjectsFile.self, from: data)
        var seen = Set<UUID>()
        var names = Set<String>()
        var projects: [Project] = []
        var dropped = 0
        for element in file.elements {
            guard let project = element.project,
                  seen.insert(project.id).inserted,
                  names.insert(nameKey(project.name)).inserted,
                  !nameKey(project.name).isEmpty else {
                dropped += 1
                continue
            }
            projects.append(project)
        }
        let version = file.version ?? 0
        return (projects, dropped, version > ProjectsFile.currentVersion ? version : nil)
    }
}

extension Project {
    /// Whether `other` lost something the user set in this Project. When it was
    /// last opened, its startup approvals, its date and an image that only
    /// arrived don't count.
    fileprivate func isReplaced(by other: Project) -> Bool {
        func definition(_ project: Project) -> Project {
            var copy = project
            copy.lastOpenedAt = nil
            copy.approvedCommandsHash = nil
            copy.hosts = [:]
            copy.modifiedAt = nil
            copy.sharedName = nil
            return copy
        }
        let mine = definition(self)
        var theirs = definition(other)
        if mine == theirs { return false }
        theirs.background = theirs.background?.withImagePath(nil)
        theirs.layout = theirs.layout.mappingTabBackgrounds { $0.withImagePath(nil) }
        return mine != theirs
    }
}

/// A Project whose definition a remote merge replaced: the stored value
/// before the merge and after it.
struct ProjectRemoteChange: Equatable {
    let previous: Project
    let merged: Project
}
