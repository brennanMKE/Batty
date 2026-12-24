// FolderLinks.swift

import Foundation

/// What a capture of a Session has to know from the disk.
struct FolderQuestions: Equatable {
    /// Folders to follow the links of.
    var links: Set<String> = []
    /// Folders that may not be there.
    var presence: Set<String> = []

    var isEmpty: Bool { links.isEmpty && presence.isEmpty }

    mutating func formUnion(_ other: FolderQuestions) {
        links.formUnion(other.links)
        presence.formUnion(other.presence)
    }
}

/// The answers. A capture runs on them and never looks at a disk itself: the
/// main thread would wait for as long as one that doesn't answer.
struct FolderLinks: Equatable {
    enum Resolved: Equatable {
        case notAsked
        /// Its disk didn't answer in time.
        case noAnswer
        case path(String)
    }

    private var resolved: [String: Resolved] = [:]
    private var presences: [String: FolderPresence] = [:]

    /// `path` with its links followed.
    func resolved(_ path: String) -> Resolved { resolved[path] ?? .notAsked }

    func presence(of path: String) -> FolderPresence? { presences[path] }

    mutating func setResolved(_ path: String?, for folder: String) {
        resolved[folder] = path.map(Resolved.path) ?? .noAnswer
    }

    mutating func setPresence(_ presence: FolderPresence, of folder: String) { presences[folder] = presence }

    mutating func merge(_ other: FolderLinks) {
        resolved.merge(other.resolved) { $1 }
        presences.merge(other.presences) { $1 }
    }

    /// What of `questions` nobody has asked yet.
    func unasked(_ questions: FolderQuestions) -> FolderQuestions {
        FolderQuestions(
            links: questions.links.filter { resolved($0) == .notAsked },
            presence: questions.presence.filter { presences[$0] == nil })
    }
}

/// Where a folder is, seen from another.
enum RelativeFolder: Equatable {
    /// `.` for the folder itself.
    case inside(String)
    case outside
    /// Not inside by its path, and nobody has followed the links yet.
    case notAsked
    /// Not inside by its path, and a disk didn't answer.
    case noAnswer

    var path: String? {
        if case .inside(let path) = self { path } else { nil }
    }

    var isUnanswered: Bool { self == .notAsked || self == .noAnswer }
}
