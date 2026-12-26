// AppStateStore+ProjectStartupCommands.swift

import Foundation

/// Keeps each open Tab's record of its saved startup command current. Nothing
/// here types a command or touches an approval.
extension AppStateStore {
    /// The folders on this Mac that `session`'s local folders are measured
    /// from when it is saved in `project`, best first. For a Session
    /// that opened in the Project's own folder it is the stored root alone.
    /// One that opened here because this Mac is the server, also as a one-off
    /// of a Project with no Remote, has its Tabs in that server's folder.
    func localRoots(of session: SessionRuntime, for project: Project) -> [String] {
        let home = NSHomeDirectory()
        let isItsSession = session.projectID == project.id
        let landed = isItsSession ? session.landedHere : nil
        let remoteFolder = project.remote?.rootPathOnThisMac(home: home)
        var roots: [String] = []
        func add(_ folder: String?) {
            if let folder, !roots.contains(folder) { roots.append(folder) }
        }
        let landedOnItsServer = project.opensRemotely && landed != nil && landed?.serverKeyHash == project.remote?.serverKeyHash
        var opensHere = !project.opensRemotely
        if project.opensRemotely {
            if case .thisMac(let root)? = try? keptProjectOpenTarget(for: project) {
                add(root)
                opensHere = true
            }
            // Also when it opens elsewhere now: this Mac's key may not be known yet.
            if landedOnItsServer { add(remoteFolder) }
        }
        add(project.storedRootPath)
        if !landedOnItsServer { add(landed?.rootPathOnThisMac(home: home)) }
        // Opened before the record existed. Not when the Project opens here: a
        // Session in its own folder has no record either.
        if isItsSession, !opensHere, landed == nil, let pin = project.remote?.serverKeyHash,
           !SessionTerminalHome.terminalTabs(of: session.tree).contains(where: \.isRemote) {
            let keys = remoteServerDirectory.localServerKeyHashes
            if keys.isEmpty || keys.contains(pin) { add(remoteFolder) }
        }
        return roots
    }

    /// The same for a Project that isn't stored yet. When it opens here because
    /// this Mac is its server, its Tabs will be in the Remote folder. While
    /// this Mac's key isn't known the Remote folder is only a guess, so it never
    /// comes before the root.
    func localRoots(forNew project: Project, from session: SessionRuntime) -> [String] {
        var roots: [String] = []
        if project.opensRemotely, case .thisMac(let root)? = try? keptProjectOpenTarget(for: project) { roots.append(root) }
        if !roots.contains(project.storedRootPath) { roots.append(project.storedRootPath) }
        if project.opensRemotely, remoteServerDirectory.localServerKeyHashes.isEmpty,
           !SessionTerminalHome.terminalTabs(of: session.tree).contains(where: \.isRemote),
           let folder = project.remote?.rootPathOnThisMac(home: NSHomeDirectory()), !roots.contains(folder) {
            roots.append(folder)
        }
        return roots
    }

    /// The folders the captured Session in `draft` is measured from as `draft`
    /// is now, or nil when that Session is gone.
    func localRoots(for draft: ProjectDraft) -> [String]? {
        guard let session = draft.capturedFolders.sessionID.flatMap({ session(id: $0) }) else { return nil }
        let project = draft.makeProject()
        return projectStore.project(id: project.id) == nil ? localRoots(forNew: project, from: session) : localRoots(of: session, for: project)
    }

    /// At launch: a Tab takes the command saved at the place it opened at when
    /// it is still there under the same title and nothing says the saved Tabs
    /// moved. That settles Tabs from a layout file without commands, and a
    /// Project changed while Batty was closed. A file without commands may also
    /// lack those places; its Tabs are then settled when the whole layout
    /// matches the saved one. Any other Tab whose record
    /// disagrees with the Project is unsure; it is never given a guess.
    ///
    /// `links` is what the disk said. Without an answer a Tab keeps its record.
    /// Returns the Tabs that an answer could still settle, unless `isLast`;
    /// `tabIDs` limits the pass to those.
    @discardableResult
    func settleRestoredStartupCommands(
        of session: SessionRuntime, from project: Project, links: FolderLinks, tabIDs: Set<UUID>? = nil, isLast: Bool = true
    ) -> Set<UUID> {
        let slots = project.layout.panes
        func saved(_ tab: TabRuntime) -> ProjectTab? {
            guard let seed = tab.projectBackgroundSeed, let index = seed.tab, slots.indices.contains(seed.slot) else { return nil }
            let tabs = slots[seed.slot].tabs
            return tabs.indices.contains(index) ? tabs[index] : nil
        }
        let live = session.tree.allPanes.filter { $0.kind == .terminal }.flatMap(\.tabs)
        let open = live.filter { tab in
            switch tab.startupCommandRecord {
            case .sure: tab.projectBackgroundSeed != nil && saved(tab)?.commandText != StartupCommandText.normalized(tab.projectStartupCommand)
            case .notRecorded: true
            case .unsure: false
            }
        }
        .filter { tabIDs?.contains($0.id) ?? true }
        guard !open.isEmpty else { return [] }
        let captured = startupCapture(of: session, for: project, links: links)
        let capturedPanes = captured.layout.panes
        let savedTabs = slots.flatMap(\.tabs)
        let recorded = live.map { (id: $0.id, command: StartupCommandText.normalized($0.projectStartupCommand)) }

        /// A note means the folder isn't known relative to the root, except on
        /// a remote Tab with no server to measure from, which is saved as the root.
        func folderIsKnown(_ slot: Int, _ index: Int) -> Bool {
            guard captured.notes[.tabDirectory(slot: slot, tab: index)] != nil else { return true }
            return captured.tabIDs[slot].map { captured.remoteTabsWithoutAServer.contains($0[index]) } ?? false
        }

        func settled(_ tab: TabRuntime) -> ProjectTab? {
            guard let candidate = saved(tab), let seed = tab.projectBackgroundSeed, let index = seed.tab,
                  let ids = captured.tabIDs[seed.slot], ids.indices.contains(index), ids[index] == tab.id
            else { return nil }
            let now = capturedPanes[seed.slot].tabs[index]
            guard StartupCommandText.normalized(now.title) == StartupCommandText.normalized(candidate.title) else { return nil }
            if folderIsKnown(seed.slot, index), now.workingDirectory != candidate.workingDirectory,
               savedTabs.contains(where: { $0.workingDirectory == now.workingDirectory }) { return nil }
            if let command = candidate.commandText, recorded.contains(where: { $0.id != tab.id && $0.command == command }) { return nil }
            if let own = StartupCommandText.normalized(tab.projectStartupCommand), savedTabs.contains(where: { $0.commandText == own }) { return nil }
            return candidate
        }
        let everyFolderIsKnown = captured.notes.keys.allSatisfy { if case .tabDirectory(let slot, let index) = $0 { folderIsKnown(slot, index) } else { true } }
        let wholeLayoutMatches = everyFolderIsKnown && live.allSatisfy { $0.startupCommandRecord == .notRecorded }
            && SessionProjectCapture.shape(of: captured.layout.root) == SessionProjectCapture.shape(of: project.layout.root)
            && captured.layout.hasSameBackgroundSlots(as: project.layout)
            && zip(capturedPanes.flatMap(\.tabs), savedTabs).allSatisfy { $0.isSamePlace(as: $1) }
        func settledByLayout(_ tab: TabRuntime) -> ProjectTab? {
            guard wholeLayoutMatches,
                  let (slot, ids) = captured.tabIDs.first(where: { $0.value.contains(tab.id) }), let index = ids.firstIndex(of: tab.id)
            else { return nil }
            let candidate = slots[slot].tabs[index]
            // Tabs that look alike may have been swapped.
            return savedTabs.allSatisfy { !$0.isSamePlace(as: candidate) || $0.commandText == candidate.commandText } ? candidate : nil
        }
        let unanswered = Set(captured.origins.unanswered.compactMap { field -> UUID? in
            guard case .tabDirectory(let slot, let index) = field else { return nil }
            return captured.tabIDs[slot]?[index]
        })
        var waiting: Set<UUID> = []
        for (tab, match) in open.map({ ($0, unanswered.contains($0.id) ? nil : settled($0) ?? settledByLayout($0)) }) {
            if match == nil, unanswered.contains(tab.id) || (!isLast && !captured.folders.questions.isEmpty) {
                waiting.insert(tab.id)
            } else if let match {
                tab.projectStartupCommand = match.startupCommand
                tab.startupCommandRecord = .sure
            } else if tab.startupCommandRecord == .sure {
                tab.startupCommandRecord = .unsure
            }
        }
        return isLast ? [] : waiting
    }

    /// `session` as an Update of `project` captures it, without the backgrounds.
    func startupCapture(of session: SessionRuntime, for project: Project, links: FolderLinks) -> SessionProjectCapture {
        SessionProjectCapture.capture(
            session: session, root: project.storedRootPath, localRoots: localRoots(of: session, for: project),
            remote: project.opensRemotely ? project.remote : nil, sessionRemote: session.oneOffRemote(for: project), links: links, savedIn: project)
    }

    /// The second pass after launch. A Session that lost its Project meanwhile
    /// is left alone.
    func settleStartupCommandsWhenFoldersAnswer(_ waiting: [(session: SessionRuntime, tabs: Set<UUID>)]) {
        func project(of session: SessionRuntime) -> Project? { session.projectID.flatMap { projectStore.project(id: $0) } }
        startupCommandSettling = Task { [weak self] in
            guard let folders = self?.localFolders else { return }
            let links = await folders.links { [weak self] links in
                var questions = FolderQuestions()
                guard let self else { return questions }
                for (session, _) in waiting {
                    guard let project = project(of: session) else { continue }
                    questions.formUnion(startupCapture(of: session, for: project, links: links).folders.questions)
                }
                return questions
            }
            guard let self else { return }
            for (session, tabs) in waiting {
                guard let project = project(of: session) else { continue }
                settleRestoredStartupCommands(of: session, from: project, links: links, tabIDs: tabs)
            }
            startupCommandSettling = nil
        }
    }

    /// After a save captured from `session`: each Tab takes the command saved
    /// for it. Returns false, leaving every Tab unsure, when the layout was
    /// restructured in the Project Editor or the Session changed since.
    @discardableResult
    func recordStartupCommands(of session: SessionRuntime, source: ProjectSessionSource, saved: Project) -> Bool {
        guard !source.layoutRestructured, let matched = matchedSlots(of: session, source: source, layout: saved.layout) else {
            markStartupCommandsUnsure(of: session)
            return false
        }
        let slots = saved.layout.panes
        for (slot, _, tabs) in matched {
            for (index, tab) in tabs.enumerated() {
                guard isSavedTab(tab, of: session, slots[slot].tabs[index], capturedAs: source.captured?.layout, slot: slot, index: index) else {
                    tab.startupCommandRecord = .unsure
                    continue
                }
                tab.projectStartupCommand = slots[slot].tabs[index].startupCommand
                tab.startupCommandRecord = .sure
                tab.isAddedToRun = false
            }
        }
        return true
    }

    /// Whether `saved`, at the place `tab` was captured at, is that Tab. In a
    /// Session of a running Project a Tab without a known place is, only if it
    /// was saved as it is: an Update can also have kept another one there,
    /// which isn't running.
    private func isSavedTab(_ tab: TabRuntime, of session: SessionRuntime, _ saved: ProjectTab, capturedAs captured: ProjectLayout?, slot: Int, index: Int) -> Bool {
        guard session.showsWhatRuns, tab.projectBackgroundSeed == nil else { return true }
        guard let panes = captured?.panes, panes.indices.contains(slot), panes[slot].tabs.indices.contains(index) else { return false }
        return saved.isSameContent(as: panes[slot].tabs[index])
    }

    /// `recordStartupCommands`, and points each Pane's and Tab's seed at its
    /// place in the saved layout, keeping the background value it was given.
    func refreshProjectPlaces(of session: SessionRuntime, source: ProjectSessionSource, saved: Project) -> Bool {
        guard recordStartupCommands(of: session, source: source, saved: saved),
              let matched = matchedSlots(of: session, source: source, layout: saved.layout)
        else { return false }
        // What an attach gave it, or the user, is what is saved now.
        func given(_ own: TerminalBackgroundSettings?, _ seed: ProjectBackgroundSeed?) -> TerminalBackgroundSettings? {
            seed == nil && session.showsWhatRuns ? own : seed?.value
        }
        for (slot, pane, tabs) in matched {
            let stored = saved.layout.panes[slot]
            func isSavedPane() -> Bool {
                guard session.showsWhatRuns, pane.projectBackgroundSeed == nil else { return true }
                guard let panes = source.captured?.layout.panes, panes.indices.contains(slot) else { return false }
                let own = panes[slot]
                return ProjectBackgroundEntry(background: own.background, image: own.image)
                    .isSameLook(as: ProjectBackgroundEntry(background: stored.background, image: stored.image))
            }
            if isSavedPane() { pane.projectBackgroundSeed = ProjectBackgroundSeed(slot: slot, tab: nil, value: given(pane.backgroundOverride, pane.projectBackgroundSeed)) }
            for (index, tab) in tabs.enumerated() {
                guard isSavedTab(tab, of: session, stored.tabs[index], capturedAs: source.captured?.layout, slot: slot, index: index) else { continue }
                tab.projectBackgroundSeed = ProjectBackgroundSeed(slot: slot, tab: index, value: given(tab.backgroundOverride, tab.projectBackgroundSeed))
            }
        }
        return true
    }

    /// After a save `session` wasn't the source of, or a synced change: a Tab
    /// follows an edit of its saved command only when the saved Tab was edited
    /// in place. Anything that may be a move leaves the Tab's command as it
    /// was, unsure.
    func updateStartupCommands(of session: SessionRuntime, previous: ProjectLayout, saved: ProjectLayout) {
        guard previous.root != saved.root else { return }
        guard previous.hasSameBackgroundSlots(as: saved) else { return markStartupCommandsUnsure(of: session) }
        let old = previous.panes.flatMap(\.tabs)
        let new = saved.panes.flatMap(\.tabs)
        let (oldCommands, newCommands) = (old.map(\.commandText), new.map(\.commandText))
        let starts = previous.panes.reduce(into: [0]) { $0.append($0[$0.count - 1] + $1.tabs.count) }

        func editedInPlace(_ index: Int) -> Bool {
            let (from, to) = (old[index], new[index])
            guard from.isSamePlace(as: to) || !(new.contains { $0.isSamePlace(as: from) } || old.contains { $0.isSamePlace(as: to) }) else { return false }
            return !StartupCommandText.moved(at: index, from: oldCommands, to: newCommands)
        }
        for tab in session.tree.allPanes.flatMap(\.tabs) where tab.startupCommandRecord != .unsure {
            guard let seed = tab.projectBackgroundSeed, let place = seed.tab else { continue }
            guard previous.panes.indices.contains(seed.slot), previous.panes[seed.slot].tabs.indices.contains(place) else {
                tab.startupCommandRecord = .unsure
                continue
            }
            let index = starts[seed.slot] + place
            guard editedInPlace(index) else {
                tab.startupCommandRecord = .unsure
                continue
            }
            guard tab.startupCommandRecord == .sure else { continue }
            if StartupCommandText.normalized(tab.projectStartupCommand) == old[index].commandText {
                tab.projectStartupCommand = new[index].startupCommand
            } else {
                tab.startupCommandRecord = .unsure
            }
        }
    }

    /// `captured` without the commands an unsure Tab of `session` remembers but
    /// its Project no longer has: the user cleared or changed them, and saving
    /// one back could match the old approval. When more unsure Tabs hold a
    /// command than the Project has left, none of them keeps it.
    func droppingStaleStartupCommands(_ captured: SessionProjectCapture, of session: SessionRuntime) -> SessionProjectCapture {
        guard let project = session.projectID.flatMap({ projectStore.project(id: $0) }) else { return captured }
        let sure = Set(session.tree.allPanes.flatMap(\.tabs).filter { $0.startupCommandRecord == .sure }.map(\.id))
        // A Pane without Tabs, as a closed Session's, is captured with one that has no id.
        func isSure(_ slot: Int, _ index: Int) -> Bool { captured.tabIDs[slot].map { $0.indices.contains(index) && sure.contains($0[index]) } ?? true }
        var spare: [String: Int] = [:]
        for command in project.layout.panes.flatMap(\.tabs).compactMap(\.commandText) { spare[command, default: 0] += 1 }
        for pane in captured.layout.panes {
            for command in pane.tabs.compactMap(\.commandText) { spare[command, default: 0] -= 1 }
        }
        var result = captured
        result.layout.root = captured.layout.root.mappingPanes { slot, pane in
            var pane = pane
            for index in pane.tabs.indices where !isSure(slot, index) {
                if let command = pane.tabs[index].commandText, spare[command, default: 0] < 0 { pane.tabs[index].startupCommand = nil }
            }
            return pane
        }
        return result
    }

    private func markStartupCommandsUnsure(of session: SessionRuntime) {
        for tab in session.tree.allPanes.flatMap(\.tabs) { tab.startupCommandRecord = .unsure }
    }
}

enum StartupCommandText {
    static func normalized(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    /// Whether the text at `index` came from another Tab that no longer has
    /// it, or the one that was there went to another. Nil never moves.
    static func moved(at index: Int, from old: [String?], to new: [String?]) -> Bool {
        guard old[index] != new[index] else { return false }
        return old.indices.contains { other in
            guard other != index, old[other] != new[other] else { return false }
            return (new[index] != nil && old[other] == new[index]) || (old[index] != nil && new[other] == old[index])
        }
    }

    static func anyMoved(from old: [String?], to new: [String?]) -> Bool {
        old.indices.contains { moved(at: $0, from: old, to: new) }
    }
}

extension ProjectTab {
    var titleText: String? { StartupCommandText.normalized(title) }
    /// Equal for two Tabs exactly when `isSamePlace` is true.
    var placeKey: String { "\(titleText ?? "")\u{0}\(workingDirectory)" }
    var commandText: String? { StartupCommandText.normalized(startupCommand) }

    func isSamePlace(as other: ProjectTab) -> Bool {
        titleText == other.titleText && workingDirectory == other.workingDirectory
    }
}

extension Project {
    /// This Project's startup commands with no place in `layout`. Commands are
    /// matched by text, so one that only moved isn't missing.
    func startupCommands(missingFrom layout: ProjectLayout) -> [ProjectStartupCommand] {
        let panes = layout.panes
        var pool = panes.flatMap(\.tabs).compactMap(\.commandText)
        func take(_ command: ProjectStartupCommand) -> Bool {
            guard let index = pool.firstIndex(where: { $0 == StartupCommandText.normalized(command.command) }) else { return false }
            pool.remove(at: index)
            return true
        }
        // Of two equal commands, the one whose Tab still has it is kept.
        let moved = startupCommands.filter { command in
            guard panes.indices.contains(command.paneIndex), panes[command.paneIndex].tabs.indices.contains(command.tabIndex),
                  panes[command.paneIndex].tabs[command.tabIndex].commandText == StartupCommandText.normalized(command.command)
            else { return true }
            return !take(command)
        }
        return moved.filter { !take($0) }
    }
}
