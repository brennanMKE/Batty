// LocalFolders.swift

import Foundation

/// What a folder's own files say its project is called, and what was looked
/// at to find out.
nonisolated struct FolderNames: Equatable, Sendable {
    var projectName: String?
    /// The first rule that matches the folder, named or not.
    var ruleID: String?
    var isGitWithReadme = false
    /// As they were before they were read. A folder without a stamp couldn't
    /// be looked at and is read again each time.
    var folder: FolderStamp?
    var files: [String: FolderStamp] = [:]
    /// Nothing looked at had changed shortly before. Shares keep whole
    /// seconds, so a change right after that would leave the same stamp.
    var isSettled = false

    var hasProjectSignal: Bool { ruleID != nil || isGitWithReadme }
}

/// The top of a folder as a model prompt shows it.
nonisolated struct FolderPromptListing: Equatable, Sendable {
    var entries: [String] = []
    /// `entries` with the folders marked.
    var lines: [String] = []
}

/// What Batty knows about folders on this Mac, and the only way the app asks
/// about one: off the main thread and with a limit on the wait. Not
/// observed; what a view shows is stored on its Tab or Session.
@MainActor
public final class LocalFolders {
    nonisolated enum ProjectSignal: Equatable, Sendable {
        case project(ProjectFolderSignal.Resolution)
        case notProject
        case noAnswer
    }

    nonisolated static let keptLimit = 256
    /// See `FolderNames.isSettled`.
    nonisolated static let settledAge: TimeInterval = 2

    private let disk: FolderDisk
    private let reads: FolderReads
    private let resolver: ProjectNameResolver.Resolver
    private var kept: [String: FolderNames] = [:]
    private var keptPresences: [String: FolderPresence] = [:]
    /// The folders of `keptPresences`, oldest first.
    private var keptPresenceOrder: [String] = []
    /// The folders something open depends on. They are kept whatever the
    /// limit, and their answers whoever asked.
    var foldersInUse: () -> Set<String> = { [] }
    /// Called with a folder whose kept presence changed, also by an answer
    /// that came after everybody stopped waiting for it.
    var presenceChanged: ((String) -> Void)?

    init(disk: FolderDisk, reads: FolderReads, resolver: ProjectNameResolver.Resolver = ProjectNameResolver.shared) {
        self.disk = disk
        self.reads = reads
        self.resolver = resolver
    }

    public convenience init() {
        self.init(disk: .real, reads: FolderReads())
    }

    // MARK: - Names

    /// The last answer for the folder. Looks at no disk.
    func keptNames(of path: String) -> FolderNames? {
        kept[path]
    }

    /// The folder's names as they are now, or nil when it doesn't answer in
    /// time. An answer that comes later is kept for the next question.
    func names(of path: String, atMost limit: Duration = FolderReads.waitLimit) async -> FolderNames? {
        guard !path.isEmpty else { return nil }
        let known = kept[path]
        let now = reads.clock.now
        let answer: FolderNames?? = await reads.read(path, .names, atMost: limit, keep: { [weak self] names in
            if let names { self?.keep(names, for: path) }
        }) { [disk, resolver] in
            Self.readNames(of: path, known: known, now: now, resolver: resolver, disk: disk)
        }
        return answer ?? nil
    }

    private func keep(_ names: FolderNames, for path: String) {
        if kept[path] == nil, kept.count >= Self.keptLimit { kept.removeAll(keepingCapacity: true) }
        kept[path] = names
    }

    /// Nil when the disk says that it can't answer.
    private nonisolated static func readNames(
        of path: String, known: FolderNames?, now: Date, resolver: ProjectNameResolver.Resolver, disk: FolderDisk
    ) -> FolderNames? {
        let folder: FolderStamp?
        switch disk.stamp(path) {
        case .success(let stamp): folder = stamp
        case .failure(let error):
            if error.meansNoAnswer { return nil }
            folder = nil
        }
        if let known, known.isSettled, known.folder == folder,
           known.files.allSatisfy({ disk.stampIfThere($0.key) == $0.value }) {
            return known
        }
        var names = resolver.resolve(at: path, disk: disk)
        names.folder = folder
        names.isSettled = folder.map { stamp in
            ([stamp] + names.files.values).allSatisfy { now.timeIntervalSince($0.modified) >= settledAge }
        } ?? false
        return names
    }

    // MARK: - Project and repository

    func projectSignal(cwd: String, home: String) async -> ProjectSignal {
        guard let names = await names(of: cwd) else { return .noAnswer }
        let ruleID = names.ruleID
        let answer: ProjectFolderSignal.Resolution?? = await reads.read(cwd, .signal) { [disk, resolver] in
            ProjectFolderSignal.resolve(cwd: cwd, home: home, ruleID: ruleID, resolver: resolver, disk: disk)
        }
        guard let answer else { return .noAnswer }
        return answer.map(ProjectSignal.project) ?? .notProject
    }

    func repositoryName(atFolder path: String) async -> String? {
        let answer: String?? = await reads.read(path, .repository) { [disk] in
            GitRepositoryName.repositoryName(atFolder: path, disk: disk)
        }
        return answer ?? nil
    }

    // MARK: - Presence

    /// The last answer for the folder, never `noAnswer`. Looks at no disk.
    func keptPresence(of path: String) -> FolderPresence? {
        keptPresences[path]
    }

    /// Always looks again. With `keeping` false the answer only updates a
    /// folder that is known already or in use.
    func presence(of path: String, atMost limit: Duration = FolderReads.waitLimit, keeping: Bool = true) async -> FolderPresence {
        let answer = await reads.read(path, .presence, atMost: limit, keep: { [weak self] presence in
            guard let self, keeping || keptPresences[path] != nil || foldersInUse().contains(path) else { return }
            keep(presence, for: path)
        }) { [disk] in
            disk.presence(path)
        }
        // The read may have been started by a caller that doesn't keep it.
        if keeping, keptPresences[path] == nil, let answer { keep(answer, for: path) }
        return answer ?? .noAnswer
    }

    /// Asks about each folder on its own, so one that doesn't answer holds up
    /// no other, and returns when all have answered or their time is up.
    func presence(of limits: [String: Duration], keeping: Bool = true) async -> [String: FolderPresence] {
        await withTaskGroup(of: (String, FolderPresence).self) { group in
            for (path, limit) in limits {
                group.addTask { (path, await self.presence(of: path, atMost: limit, keeping: keeping)) }
            }
            var answers: [String: FolderPresence] = [:]
            for await (path, presence) in group { answers[path] = presence }
            return answers
        }
    }

    func keep(_ presence: FolderPresence, for path: String) {
        guard presence != .noAnswer, keptPresences[path] != presence else { return }
        if keptPresences[path] == nil {
            if keptPresences.count >= Self.keptLimit { forgetOldestPresence() }
            keptPresenceOrder.append(path)
        }
        keptPresences[path] = presence
        presenceChanged?(path)
    }

    private func forgetOldestPresence() {
        let inUse = foldersInUse()
        guard let index = keptPresenceOrder.firstIndex(where: { !inUse.contains($0) }) else { return }
        keptPresences[keptPresenceOrder.remove(at: index)] = nil
    }

    /// `path` with its links followed, or nil when a folder on the way
    /// doesn't answer.
    func resolvedPath(_ path: String, atMost limit: Duration = FolderReads.waitLimit) async -> String? {
        await reads.read(path, .links, atMost: limit) { [disk] in disk.resolved(path) }
    }

    // MARK: - The same folder

    nonisolated static let sameFolderWait: Duration = .seconds(3)

    private nonisolated enum Identity: Equatable, Sendable {
        case folder(device: Int32, inode: UInt64)
        case notThere
    }

    /// Whether two paths lead to one folder, as `/tmp` and `/private/tmp`, a
    /// link, or another case do. Nil when a disk can't tell or doesn't answer
    /// in time.
    func isSameFolder(_ one: String, _ other: String) async -> Bool? {
        async let first = identity(of: one)
        async let second = identity(of: other)
        let found = await (first, second)
        if found.0 == .notThere || found.1 == .notThere { return false }
        guard let one = found.0, let other = found.1 else { return nil }
        return one == other
    }

    private func identity(of path: String) async -> Identity? {
        let answer: Identity?? = await reads.read(path, .identity, atMost: Self.sameFolderWait) { [disk] in
            switch disk.stamp(path) {
            case .success(let stamp): .folder(device: stamp.device, inode: stamp.inode)
            case .failure(let error): error.code == ENOENT || error.code == ENOTDIR ? .notThere : nil
            }
        }
        return answer ?? nil
    }

    // MARK: - Model prompts

    func promptListing(of path: String) async -> FolderPromptListing? {
        await reads.read(path, .listing) { [disk] in
            let entries = FoundationModelsNameSuggester.topLevelEntries(atPath: path, disk: disk)
            return FolderPromptListing(
                entries: entries,
                lines: entries.map { FoundationModelsNameSuggester.listingLine(forEntry: $0, inFolderAtPath: path, disk: disk) }
            )
        }
    }

    func readExcerpt(fileName: String, folderPath: String, allowedNames: Set<String>) async -> String {
        await reads.read(folderPath, .excerpt(fileName)) { [disk] in
            // Opening a pipe or device could hold the thread for good.
            let path = (folderPath as NSString).appendingPathComponent(fileName)
            if allowedNames.contains(fileName), disk.stampIfThere(path)?.kind == .other {
                return SessionNameToolSupport.unreadableFileMessage
            }
            return SessionNameToolSupport.readExcerpt(fileName: fileName, folderPath: folderPath, allowedNames: allowedNames)
        } ?? SessionNameToolSupport.readErrorMessage
    }
}
