// SessionProjectBase.swift

import Foundation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "SessionProjectBase")

/// The Project as a Session last agreed with it: as stored when the Session
/// opened it, or as the Session itself showed it when it was last saved from
/// there. An Update compares the Session with this, to tell the user's changes
/// in the Session from changes made to the Project since.
struct SessionProjectBase: Equatable {
    let project: Project
    /// `project` for the terminal layout file. Encoded here, once, and not at
    /// each write of that file.
    let text: String
    /// The server that Batty 1.6.10 or older opened the Session on, because the
    /// Project was set to it then. Nil for any other base.
    let formerRemote: ProjectRemote?

    /// Nil when `project` can't be encoded; the Session then has no base.
    init?(_ project: Project) {
        let project = Self.withoutUse(project)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        do {
            text = String(decoding: try encoder.encode(project), as: UTF8.self)
        } catch {
            logger.error("a Session's Project can't be encoded: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        self.project = project
        formerRemote = nil
    }

    /// Approvals and use are never compared, and no host is part of a Project.
    private static func withoutUse(_ project: Project) -> Project {
        var project = project.withoutRemote
        project.approvedCommandsHash = nil
        project.hosts = [:]
        project.lastOpenedAt = nil
        return project
    }

    /// Nil for damaged text, which costs only the comparison.
    init?(text: String) {
        guard let project = try? JSONDecoder().decode(Project.self, from: Data(text.utf8)) else {
            logger.error("a restored Session's Project can't be read; an Update asks when something would go")
            return nil
        }
        self.project = Self.withoutUse(project)
        self.text = text
        let place = try? JSONDecoder().decode(FormerPlace.self, from: Data(text.utf8))
        formerRemote = place?.opensOn == ProjectOpensOn.remote.rawValue ? place?.remote : nil
    }

    private struct FormerPlace: Decodable {
        let remote: ProjectRemote?
        let opensOn: String?
    }
}

extension SessionRuntime {
    /// What a Session of Project `id` is compared with; nil when it isn't one
    /// or Batty doesn't know.
    func projectBase(for id: UUID) -> Project? {
        guard projectID == id, let project = projectBase?.project, project.id == id else { return nil }
        return project
    }

    func setProjectBase(_ project: Project?) {
        guard let project else {
            projectBase = nil
            return
        }
        let base = SessionProjectBase(project)
        if base != projectBase { projectBase = base }
    }

    /// After a save or a synced change of this Session's Project. `captured` is
    /// what the Session showed when the save was made from it, and becomes the
    /// base. `applied` are the parts the Session was just given, which it now
    /// shows as `saved` has them. The layout isn't one: open Tabs keep theirs.
    func followProjectBase(captured: Project?, applied: Set<ProjectRebaseGroup>, saved: Project) {
        guard var base = captured ?? projectBase(for: saved.id) else { return }
        guard captured != nil || !applied.isEmpty else { return }
        base = base.taking(applied, from: saved)
        base.id = saved.id
        if applied.contains(.name) { base.sharedName = saved.sharedName }
        setProjectBase(base)
    }
}
