// CapturedLinksTestSupport.swift

import Foundation
@testable import BattyKit

/// Capturing a Session with the folders as they are on the test's real disk,
/// in one turn. The app never does this: it asks through `LocalFolders` and
/// captures with the answers.
extension FolderLinks {
    static func real(
        directoryExists: (String) -> Bool = { FolderDisk.real.presence($0) == .folder }, answering questions: (FolderLinks) -> FolderQuestions
    ) -> FolderLinks {
        var links = FolderLinks()
        for _ in 0..<2 {
            let open = links.unasked(questions(links))
            for path in open.links { links.setResolved(FolderDisk.real.resolved(path), for: path) }
            for path in open.presence { links.setPresence(directoryExists(path) ? .folder : .missing, of: path) }
        }
        return links
    }
}

extension SessionProjectCapture {
    static func relativePath(of path: String, in root: String) -> String? {
        var links = FolderLinks()
        for folder in [path, root] { links.setResolved(FolderDisk.real.resolved(folder), for: Project.standardizedRoot(folder)) }
        return relativePath(of: path, in: root, links: links).path
    }

    @MainActor
    static func capture(
        session: SessionRuntime,
        root: String? = nil,
        homeDirectory: String = NSHomeDirectory(),
        remote: ProjectRemote? = nil,
        gitDirectory: (@MainActor (PaneRuntime) -> String?)? = nil
    ) -> SessionProjectCapture {
        func captured(_ links: FolderLinks) -> SessionProjectCapture {
            guard let gitDirectory else { return capture(session: session, root: root, homeDirectory: homeDirectory, remote: remote, links: links) }
            return capture(session: session, root: root, homeDirectory: homeDirectory, remote: remote, links: links, gitDirectory: gitDirectory)
        }
        return captured(.real { captured($0).folders.questions })
    }
}

extension SaveSessionAsProject {
    static func draft(
        for session: SessionRuntime,
        destination: Destination,
        place: NewProjectPlace = NewProjectPlace(),
        store: AppStateStore,
        gitDirectory: (@MainActor (PaneRuntime) -> String?)? = nil,
        directoryExists: (String) -> Bool = { FolderDisk.real.presence($0) == .folder },
        nameForRoot: (@MainActor (String) -> String?)? = nil
    ) -> ProjectDraft {
        let links = FolderLinks.real(directoryExists: directoryExists) { links in
            questions(for: session, destination: destination, place: place, store: store, links: links)
        }
        return draft(for: session, destination: destination, place: place, store: store, links: links, gitDirectory: gitDirectory, nameForRoot: nameForRoot)
    }

    static func draft(for session: SessionRuntime, onto project: Project, sessionRemote: ProjectRemote?, store: AppStateStore) -> ProjectDraft {
        let links = FolderLinks.real { questions(for: session, onto: project, sessionRemote: sessionRemote, store: store, links: $0) }
        return draft(for: session, onto: project, sessionRemote: sessionRemote, store: store, links: links)
    }

    static func copy(of session: SessionRuntime, into draft: ProjectDraft, store: AppStateStore) -> SessionCopy {
        copy(of: session, into: draft, store: store, links: .real { copy(of: session, into: draft, store: store, links: $0).capture.folders.questions })
    }

    /// For `ProjectEditorViewModel(copySession:)`, with the answers given at once.
    static func copyingInOneTurn(_ closure: @escaping ProjectEditorViewModel.CopySession) -> ProjectEditorViewModel.CopySession {
        { draft, _, id in closure(draft, .real { closure(draft, $0, id)?.capture.folders.questions ?? FolderQuestions() }, id) }
    }
}

extension AppStateStore {
    func settleRestoredStartupCommands(of session: SessionRuntime, from project: Project) {
        let links = FolderLinks.real { links in
            SessionProjectCapture.capture(
                session: session, root: project.storedRootPath, localRoots: localRoots(of: session, for: project),
                remote: project.opensRemotely ? project.remote : nil, sessionRemote: session.oneOffRemote(for: project), links: links, savedIn: project).folders.questions
        }
        settleRestoredStartupCommands(of: session, from: project, links: links)
    }
}
