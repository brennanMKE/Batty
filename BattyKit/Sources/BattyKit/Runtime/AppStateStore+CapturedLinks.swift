// AppStateStore+CapturedLinks.swift

import Foundation

extension LocalFolders {
    /// Asks about every folder on its own and returns when all have answered,
    /// or after `limit`.
    func links(for questions: FolderQuestions, atMost limit: Duration = FolderReads.waitLimit) async -> FolderLinks {
        async let presences = presence(of: Dictionary(uniqueKeysWithValues: questions.presence.map { ($0, limit) }))
        var links = await withTaskGroup(of: (String, String?).self) { group in
            for path in questions.links { group.addTask { (path, await self.resolvedPath(path, atMost: limit)) } }
            var links = FolderLinks()
            for await (path, resolved) in group { links.setResolved(resolved, for: path) }
            return links
        }
        for (path, presence) in await presences { links.setPresence(presence, of: path) }
        return links
    }

    /// The answers a capture needs. `questions` is what it asks when it runs on
    /// the given ones. A Session can change during the wait, so that is asked
    /// once more; what is new after that counts as not answering.
    func links(answering questions: @MainActor (FolderLinks) -> FolderQuestions) async -> FolderLinks {
        var links = FolderLinks()
        for _ in 0..<2 {
            let open = links.unasked(questions(links))
            if open.isEmpty { break }
            links.merge(await self.links(for: open))
        }
        return links
    }
}

extension AppStateStore {
    /// The answers for a capture, once the startup commands of the restored
    /// Sessions are settled.
    func folderLinks(answering questions: @MainActor (FolderLinks) -> FolderQuestions) async -> FolderLinks {
        await startupCommandSettling?.value
        return await localFolders.links(answering: questions)
    }

    /// Calls `then` with the answers: in this turn when no disk is needed,
    /// which is nearly always, else from the task it returns.
    @discardableResult
    func withFolderLinks(
        answering questions: @escaping @MainActor (FolderLinks) -> FolderQuestions, then: @escaping @MainActor (FolderLinks) -> Void
    ) -> Task<Void, Never>? {
        if startupCommandSettling == nil, questions(FolderLinks()).isEmpty {
            then(FolderLinks())
            return nil
        }
        return Task { then(await self.folderLinks(answering: questions)) }
    }
}
