// ProjectImageRecords.swift

import Foundation

/// The images that a Session's Project names, to find again what a Pane or Tab
/// showed when its file isn't on this Mac any more. Only the user takes an
/// image away, so an Update and a relaunch both ask here before they treat one
/// as gone.
struct ProjectImageRecords {
    private var byDigest: [String: ProjectBackgroundEntry] = [:]
    private var storedPaths: [ProjectTabImage: String] = [:]
    /// Panes of the base, when a slot names the same place in the stored Project.
    private var places: [ProjectPane] = []

    /// `base` is what the Session was last compared with. `stored` comes first.
    init(stored: ProjectLayout?, base: ProjectLayout?) {
        let entries = ((stored?.backgroundEntries ?? []) + (base?.backgroundEntries ?? [])).filter { $0.background != nil }
        // By the file here before by the name, which a Background Sets image doesn't share with it.
        for entry in entries { add(entry, digest: entry.background?.imagePath.flatMap(TerminalBackgroundImageImporter.digest(ofPath:))) }
        for entry in entries { add(entry, digest: entry.image?.digest) }
        for entry in stored?.backgroundEntries ?? [] {
            if let image = entry.image, let path = entry.background?.imagePath, storedPaths[image] == nil { storedPaths[image] = path }
        }
        if let base, stored.map(base.hasSameBackgroundSlots(as:)) ?? true { places = base.panes }
    }

    private mutating func add(_ entry: ProjectBackgroundEntry, digest: String?) {
        guard let digest, byDigest[digest] == nil || (byDigest[digest]?.image == nil && entry.image != nil) else { return }
        byDigest[digest] = entry
    }

    /// Where the stored Project has `image`, also when the file there is gone.
    func storedPath(of image: ProjectTabImage) -> String? { storedPaths[image] }

    /// The Project's own entry for the image at `path`.
    func entry(forPath path: String) -> ProjectBackgroundEntry? {
        TerminalBackgroundImageImporter.digest(ofPath: path).flatMap { byDigest[$0] }
    }

    /// What a level that showed `value`, whose image file is gone, has in the
    /// Project: the image as the Project stores it, with the level's own
    /// settings. Nil for an image that the Project doesn't have.
    func entry(forGone value: TerminalBackgroundSettings, seed: ProjectBackgroundSeed?) -> ProjectBackgroundEntry? {
        guard let path = value.imagePath else { return nil }
        guard let known = entry(forPath: path) ?? seed.flatMap({ $0.value == value ? entry(at: $0) : nil }) else { return nil }
        return ProjectBackgroundEntry(background: value.withImagePath(known.background?.imagePath), image: known.image)
    }

    private func entry(at seed: ProjectBackgroundSeed) -> ProjectBackgroundEntry? {
        guard places.indices.contains(seed.slot) else { return nil }
        let pane = places[seed.slot]
        guard let tab = seed.tab else { return pane.image == nil ? nil : ProjectBackgroundEntry(background: pane.background, image: pane.image) }
        guard pane.tabs.indices.contains(tab), let image = pane.tabs[tab].image else { return nil }
        return ProjectBackgroundEntry(background: pane.tabs[tab].background, image: image)
    }
}
