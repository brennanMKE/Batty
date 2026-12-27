// HostLayoutPendingImages.swift

import Foundation

/// Nobody removed an image that a Pane or Tab shows none of because its file
/// isn't on this Mac. Over a relaunch the layout keeps what is waited for, and
/// one whose file went meanwhile is waited for from then on.
extension HostLayoutSnapshot {
    /// `pendingImages`, and for a file from before that key what its runs say.
    var knownPendingImages: [String: [String: ProjectTabImage]] {
        var known = pendingImages ?? [:]
        for session in restorable.flatMap(\.sessions) where known[session.id.uuidString] == nil {
            // A run of another Project says nothing.
            guard let projectID = session.projectID, let run = projectRuns?[session.id.uuidString], run.projectID.flatMap(UUID.init(uuidString:)) == projectID else { continue }
            known[session.id.uuidString] = run.pendingImages
        }
        return known
    }

    /// Those of the Project Sessions in `snapshot`: an open one's own, and for
    /// what of it was held back, or a held Session, the ones it had.
    @MainActor
    static func pendingImages(of windows: [WindowRuntime], held: HeldRemote?, in snapshot: HostLayoutSnapshot) -> [String: [String: ProjectTabImage]]? {
        var pending = held?.pendingImages ?? [:]
        for session in windows.flatMap(\.sessions) {
            let panes = session.tree.allPanes, tabs = panes.flatMap(\.tabs)
            var own = Dictionary((panes.map { ($0.id, $0.pendingImage) } + tabs.map { ($0.id, $0.pendingTabImage) })
                .compactMap { id, image in image.map { (id.uuidString, $0) } }, uniquingKeysWith: { first, _ in first })
            let key = session.id.uuidString
            if let held, held.holds(sessionID: session.id) {
                guard let waiting = held.pendingImages[key] else {
                    pending[key] = nil
                    continue
                }
                let shown = Set((panes.map(\.id) + tabs.map(\.id)).map(\.uuidString))
                own.merge(waiting.filter { !shown.contains($0.key) }) { own, _ in own }
            }
            pending[key] = own
        }
        let kept = Set(snapshot.restorable.flatMap(\.sessions).filter { $0.projectID != nil }.map(\.id.uuidString))
        pending = pending.filter { kept.contains($0.key) }
        return pending.isEmpty ? nil : pending
    }
}

extension AppStateStore {
    /// Gives each restored Project Session what its Panes and Tabs wait for.
    /// Looks at files only, and asks no server and no other Mac for one.
    func restorePendingImages(in restored: [WindowRuntime], from snapshot: HostLayoutSnapshot, checkBackground: HostLayoutRestorer.CheckBackground) {
        let known = snapshot.knownPendingImages
        let sessions = Dictionary(snapshot.restorable.flatMap(\.sessions).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for session in restored.flatMap(\.sessions) {
            guard let id = session.projectID, let was = sessions[session.id] else { continue }
            restorePendingImages(of: session, was: was, known: known[session.id.uuidString], stored: projectStore.project(id: id), checkBackground: checkBackground)
        }
    }

    private func restorePendingImages(
        of session: SessionRuntime, was: HostLayoutSnapshot.Session, known: [String: ProjectTabImage]?, stored: Project?, checkBackground: HostLayoutRestorer.CheckBackground
    ) {
        let base = session.projectID.flatMap(session.projectBase(for:))
        if session.pendingProjectImage {
            // An image that arrives is the stored Project's. One that is here by
            // now isn't what this Session waits for.
            let isStoredHere = stored?.background.map { checkBackground($0).settings.imagePath != nil } ?? false
            if let project = isStoredHere ? base ?? stored : stored ?? base { noteWaitedImage(of: project, in: session) }
        }
        let records = ProjectImageRecords(stored: stored?.layout, base: base?.layout)
        let identity = tabImageIdentity
        func isGone(_ background: TerminalBackgroundSettings) -> Bool {
            background.imagePath != nil && checkBackground(background).settings.imagePath == nil
        }
        let unsaid = known == nil ? (base ?? stored).flatMap { UnsaidImages(session, compared: $0.layout, isGone: isGone) } : nil
        func pending(_ id: UUID, _ was: TerminalBackgroundSettings?, _ seed: HostLayoutSnapshot.Seed?, _ own: TerminalBackgroundSettings, _ slot: Int, _ index: Int?) -> ProjectTabImage? {
            if let image = known?[id.uuidString] { return image }
            guard let was, let path = was.imagePath else { return unsaid?.image(for: own, slot: slot, tab: index) }
            let seed = seed.map { ProjectBackgroundSeed(slot: $0.slot, tab: $0.tab, value: $0.value) }
            if let entry = records.entry(forGone: was, seed: seed) { return entry.image }
            return identity.identity(forPath: path, keeping: nil)
        }
        // As at an Open: a file that is gone is marked, an image that only
        // hasn't arrived isn't.
        func mark(_ image: ProjectTabImage?, _ was: TerminalBackgroundSettings?) {
            guard session.projectBackgroundImageProblem == nil,
                  let path = was?.imagePath ?? image.flatMap(records.storedPath(of:)) else { return }
            session.projectBackgroundImageProblem = checkBackground(TerminalBackgroundSettings(imagePath: path)).problem
        }
        let panes = Dictionary(was.layout.panes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for (slot, pane) in session.tree.allPanes.enumerated() where pane.kind == .terminal {
            guard let was = panes[pane.id] else { continue }
            if let own = pane.backgroundOverride, own.imagePath == nil {
                pane.pendingImage = pending(pane.id, was.background, was.projectSeed, own, slot, nil)
                mark(pane.pendingImage, was.background)
            }
            for (index, tab) in pane.tabs.enumerated() {
                guard let own = tab.backgroundOverride, own.imagePath == nil else { continue }
                let was = was.tabs.first { $0.id == tab.id }
                tab.pendingTabImage = pending(tab.id, was?.background, was?.projectSeed, own, slot, index)
                mark(tab.pendingTabImage, was?.background)
            }
        }
        // An image without an identity can't be waited for. Its gone file is no
        // difference from what the Session is compared with.
        guard var base, base.layout.backgroundEntries.contains(where: { $0.image == nil && $0.background?.imagePath != nil }) else { return }
        base.layout = base.layout.mappingBackgroundEntries { entry in
            guard entry.image == nil, let background = entry.background, isGone(background) else { return entry }
            return ProjectBackgroundEntry(background: background.withImagePath(nil))
        }
        session.setProjectBase(base)
    }
}

/// What the Panes and Tabs of a Session wait for when the layout file doesn't
/// say it: an image that wasn't on this Mac either when the Session was last
/// compared, or isn't now, and whose background is otherwise as it was. A wrong
/// guess keeps an image; none would remove it from the Project without a
/// question.
private struct UnsaidImages {
    private let entries: [ProjectBackgroundEntry]
    /// The compared Panes, if the Session still has the same places.
    private let panes: [ProjectPane]?

    init?(_ session: SessionRuntime, compared layout: ProjectLayout, isGone: (TerminalBackgroundSettings) -> Bool) {
        let layout = layout.mappingBackgroundEntries { entry in
            guard entry.image != nil, let background = entry.background, background.imagePath == nil || isGone(background) else { return ProjectBackgroundEntry() }
            return ProjectBackgroundEntry(background: background.withImagePath(nil), image: entry.image)
        }
        entries = layout.backgroundEntries.filter { $0.image != nil }
        guard !entries.isEmpty else { return nil }
        let shown = session.tree.allPanes, compared = layout.panes
        let isSame = shown.count == compared.count && zip(shown, compared).allSatisfy { $0.kind == $1.kind && ($0.kind != .terminal || $0.tabs.count == $1.tabs.count) }
        panes = isSame ? compared : nil
    }

    func image(for own: TerminalBackgroundSettings, slot: Int, tab: Int?) -> ProjectTabImage? {
        if let pane = panes?[slot] {
            let (background, image) = tab.map { (pane.tabs[$0].background, pane.tabs[$0].image) } ?? (pane.background, pane.image)
            return background == own ? image : nil
        }
        let images = Set(entries.filter { $0.background == own }.compactMap(\.image))
        return images.count == 1 ? images.first : nil
    }
}
