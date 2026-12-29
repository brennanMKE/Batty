// CapturedFolders.swift

import Foundation

/// Where the captured Session's Tabs and Git Status Panes really were, so that
/// they can be measured again when the root changes.
/// Measuring always starts from the full folder, never from an earlier result.
/// Not part of the Project, and never shown: the folders can be anywhere.
struct CapturedFolders: Equatable {
    struct Folder: Equatable {
        /// Its place in the draft. Nil once the user has set that folder, or
        /// the Tab or Pane is gone.
        fileprivate(set) var field: ProjectEditorField?
        /// Its place in the capture (`ProjectSessionSource.captured`).
        fileprivate(set) var capturedField: ProjectEditorField
        let place: CaptureOrigins.Place
        let path: String
        /// For a Tab that couldn't use its folder: that folder as the Project
        /// has it. `path` is that folder too.
        let meant: UnopenedProjectFolder?
        /// What the last measuring gave, `.` for the root and for a folder
        /// that doesn't fit.
        fileprivate(set) var value: String
        fileprivate(set) var state: RelativeFolder
        /// What the Project has saved for it, and keeps while the disk doesn't answer.
        fileprivate(set) var saved: String?

        fileprivate mutating func take(_ measured: RelativeFolder) {
            state = measured
            value = measured.path ?? (measured.isUnanswered ? saved : nil) ?? "."
        }
    }

    private struct Server: Equatable {
        /// What a folder there is measured from: the first that contains it. Empty while none is known.
        var folders: [String]
        var home: String?
    }

    /// The captured Session.
    var sessionID: UUID?
    private(set) var folders: [Folder] = []
    /// The Project's own root, one of `localRoots`.
    private(set) var root: String
    /// What a folder on this Mac is measured from: the first that contains it.
    private(set) var localRoots: [String]
    private var servers: [String: Server] = [:]
    /// What the disk said. Nothing here looks at it.
    private(set) var links: FolderLinks
    /// Folders whose links decide whether a Tab is still where Batty put it.
    private var compared: Set<String> = []

    init(root: String = Project.noLocalFolderPath, localRoots: [String] = [], links: FolderLinks = FolderLinks()) {
        self.root = root
        self.localRoots = localRoots
        self.links = links
    }

    /// The folders whose links somebody has to follow before the measuring is
    /// certain. Empty when each is inside a root by its path.
    var questions: FolderQuestions {
        var questions = FolderQuestions()
        for folder in folders where folder.place == .thisMac && folder.state == .notAsked {
            questions.links.formUnion([folder.path] + localRoots.filter { $0 != Project.noLocalFolderPath })
        }
        questions.links.formUnion(compared)
        return links.unasked(questions)
    }

    var isEmpty: Bool { folders.isEmpty }
    var hasServerFolder: Bool { servers.values.contains { !$0.folders.isEmpty } }

    // MARK: - Capturing

    /// The folders given first for a server count, best first.
    mutating func addServer(_ pin: String, folders: [String], home: String?) {
        if servers[pin] == nil { servers[pin] = Server(folders: folders, home: home) }
    }

    /// Records the folder and returns where it is, seen from the Project's.
    mutating func add(_ path: String, at field: ProjectEditorField, on place: CaptureOrigins.Place, meant: UnopenedProjectFolder? = nil) -> RelativeFolder {
        let path = place == .thisMac ? Project.standardizedRoot(path) : path
        let measured = measured(path, on: place, meant: meant)
        folders.append(Folder(field: field, capturedField: field, place: place, path: path, meant: meant, value: measured.path ?? ".", state: measured))
        return measured
    }

    /// Whether two paths are one folder, links followed. False without an answer.
    mutating func isSameFolder(_ one: String, _ other: String) -> Bool {
        let (one, other) = (Project.standardizedRoot(one), Project.standardizedRoot(other))
        if one == other { return true }
        compared.formUnion([one, other])
        guard case .path(let first) = links.resolved(one), case .path(let second) = links.resolved(other) else { return false }
        return first == second
    }

    /// Gives a folder whose disk didn't answer the one that `saved` has for it.
    /// Returns the fields that keep one.
    mutating func keepSaved(_ saved: (ProjectEditorField) -> String?) -> [ProjectEditorField: String] {
        var kept: [ProjectEditorField: String] = [:]
        for index in folders.indices where folders[index].state.isUnanswered {
            guard let field = folders[index].field, let folder = saved(field) else { continue }
            folders[index].saved = folder
            folders[index].value = folder
            kept[field] = folder
        }
        return kept
    }

    /// The capture put its Panes in another order.
    mutating func reorder(_ moved: (ProjectEditorField) -> ProjectEditorField) {
        for index in folders.indices {
            folders[index].field = folders[index].field.map(moved)
            folders[index].capturedField = moved(folders[index].capturedField)
        }
    }

    private func measured(_ path: String, on place: CaptureOrigins.Place, meant: UnopenedProjectFolder?) -> RelativeFolder {
        switch place {
        case .thisMac:
            // As it was saved, to the letter: the approval of a command covers it.
            if let meant, localRoots.contains(Project.standardizedRoot(meant.root)) { return .inside(meant.relative) }
            // All of them by the path first, so that none waits for a disk
            // when another contains it.
            for folder in localRoots {
                if let relative = SessionProjectCapture.lexicalRelativePath(path, in: folder) { return .inside(relative) }
            }
            var result = RelativeFolder.outside
            for folder in localRoots where folder != Project.noLocalFolderPath {
                switch SessionProjectCapture.relativePath(of: path, in: folder, links: links) {
                case .inside(let relative): return .inside(relative)
                case .outside: break
                case .notAsked: result = .notAsked
                case .noAnswer: if result == .outside { result = .noAnswer }
                }
            }
            return result
        case .server(let pin, _):
            guard let server = servers[pin] else { return .outside }
            return server.folders.lazy.compactMap { SessionProjectCapture.remoteRelativePath(of: path, in: $0, home: server.home) }.first.map(RelativeFolder.inside) ?? .outside
        }
    }

    // MARK: - Measuring again

    struct Change {
        let folder: Folder
        let before: String
    }

    /// Measures everything from another root, what is on a server from the
    /// folder with that path there. `localRoots` nil keeps
    /// the ones there are, with `root` in the place of the old one.
    mutating func measure(fromRoot newRoot: String, localRoots newRoots: [String]? = nil) -> [Change] {
        var roots: [String] = []
        for folder in newRoots ?? localRoots.map({ $0 == root ? newRoot : $0 }) where !roots.contains(folder) { roots.append(folder) }
        if roots.isEmpty { roots = [newRoot] }
        let isMoved = root != newRoot
        let isNewHere = roots != localRoots
        root = newRoot
        localRoots = roots
        if isMoved {
            let folder = RemoteFolderPrefill.folder(forLocalPath: newRoot)
            for pin in servers.keys { servers[pin]?.folders = [folder] }
        }
        guard isMoved || isNewHere else { return [] }
        return measureAgain { $0.place == .thisMac ? isNewHere : isMoved }
    }

    /// Measures what waited for the disk again, with what it said.
    mutating func measure(with answers: FolderLinks) -> [Change] {
        links.merge(answers)
        return measureAgain { $0.state == .notAsked }
    }

    private mutating func measureAgain(where isMeasured: (Folder) -> Bool) -> [Change] {
        folders.indices.compactMap { index in
            let folder = folders[index]
            guard isMeasured(folder) else { return nil }
            folders[index].take(measured(folder.path, on: folder.place, meant: folder.meant))
            return Change(folder: folders[index], before: folder.value)
        }
    }

    // MARK: - Following the draft

    /// The draft's folder there is somebody's choice now.
    mutating func release(_ field: ProjectEditorField) {
        for index in folders.indices where folders[index].field == field { folders[index].field = nil }
    }

    mutating func release(where isReleased: (ProjectEditorField, CaptureOrigins.Place) -> Bool) {
        for index in folders.indices {
            if let field = folders[index].field, isReleased(field, folders[index].place) { folders[index].field = nil }
        }
    }

    mutating func releaseAll() { release { _, _ in true } }

    mutating func removeTab(_ tab: Int, slot: Int) {
        release(.tabDirectory(slot: slot, tab: tab))
        for index in folders.indices {
            guard case .tabDirectory(slot, let later)? = folders[index].field, later > tab else { continue }
            folders[index].field = .tabDirectory(slot: slot, tab: later - 1)
        }
    }

    /// A Pane's folders, put aside with it.
    struct Taken {
        fileprivate let entries: [(index: Int, field: ProjectEditorField, value: String)]
    }

    mutating func take(slot: Int) -> Taken {
        var entries: [(index: Int, field: ProjectEditorField, value: String)] = []
        for index in folders.indices {
            guard let field = folders[index].field, field.folderSlot == slot else { continue }
            entries.append((index, field, folders[index].value))
            folders[index].field = nil
        }
        return Taken(entries: entries)
    }

    /// Returns what was measured again meanwhile.
    mutating func putBack(_ taken: Taken) -> [Change] {
        taken.entries.compactMap { entry in
            guard folders.indices.contains(entry.index) else { return nil }
            folders[entry.index].field = entry.field
            return Change(folder: folders[entry.index], before: entry.value)
        }
    }
}

extension ProjectEditorField {
    /// The slot of a field that names a folder of a Pane or Tab.
    var folderSlot: Int? {
        switch self {
        case .tabDirectory(let slot, _), .repository(let slot): slot
        default: nil
        }
    }
}

extension ProjectLayout {
    /// The folder at `field` as a Project stores it, `.` for the root. Nil
    /// when there is no such Tab or Git Status Pane.
    func folder(at field: ProjectEditorField) -> String? {
        let panes = panes
        let text: String
        switch field {
        case .tabDirectory(let slot, let tab):
            guard panes.indices.contains(slot), panes[slot].tabs.indices.contains(tab) else { return nil }
            text = panes[slot].tabs[tab].workingDirectory
        case .repository(let slot):
            guard panes.indices.contains(slot), panes[slot].kind == .gitStatus else { return nil }
            text = panes[slot].repositoryPath ?? "."
        default:
            return nil
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "." : trimmed
    }

    mutating func setFolder(_ folder: String, at field: ProjectEditorField) {
        root = root.mappingPanes { index, pane in
            var pane = pane
            switch field {
            case .tabDirectory(index, let tab) where pane.tabs.indices.contains(tab): pane.tabs[tab].workingDirectory = folder
            case .repository(index) where pane.kind == .gitStatus: pane.repositoryPath = folder == "." ? nil : folder
            default: break
            }
            return pane
        }
    }
}
