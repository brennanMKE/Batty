// Project+Rebase.swift

import Foundation

/// A part of a Project that a rebase takes whole, from the draft or from what
/// is stored.
enum ProjectRebaseGroup: Hashable {
    case name, root, color, symbol, theme, remote, background
    case shared, runStartupCommandsOnOpen, notificationsMuted, paneListExpanded
    /// The whole layout, when it isn't certain which Tab is which.
    case layout
    case splitSizes
    case paneHidden(slot: Int)
    case repository(slot: Int)
    case logs(slot: Int)
    case unrecognizedPane(slot: Int)
    case paneBackground(slot: Int)
    case tabTitle(slot: Int, tab: Int)
    /// One group: a command must never run in a folder it wasn't saved with.
    case tabFolderAndCommand(slot: Int, tab: Int)
    case tabBackground(slot: Int, tab: Int)
}

extension Project {
    /// This Project, edited from `loaded`, with every group it left alone taken
    /// from `stored`. A group that was changed differently on both sides keeps
    /// this Project's value and is a conflict. All three must be normalized
    /// alike (`ProjectDraft.normalized(_:)`).
    func rebased(from loaded: Project, onto stored: Project) -> (project: Project, conflicts: Set<ProjectRebaseGroup>) {
        let (own, base) = carryingArrivedImage(from: loaded, stored: stored)
        var result = own
        var choice = RebaseChoice()

        if choice.takesStored(.name, own, base, stored, { $0.name == $1.name }) { result.name = stored.name }
        if choice.takesStored(.root, own, base, stored, { $0.rootPath == $1.rootPath }) { result.rootPath = stored.rootPath }
        if choice.takesStored(.color, own, base, stored, { $0.color == $1.color && $0.customColorHex == $1.customColorHex }) {
            result.color = stored.color
            result.customColorHex = stored.customColorHex
        }
        if choice.takesStored(.symbol, own, base, stored, { $0.symbol == $1.symbol && $0.customSymbolName == $1.customSymbolName }) {
            result.symbol = stored.symbol
            result.customSymbolName = stored.customSymbolName
        }
        if choice.takesStored(.theme, own, base, stored, { $0.theme == $1.theme }) { result.theme = stored.theme }
        if choice.takesStored(.remote, own, base, stored, { $0.remote == $1.remote && $0.opensOn == $1.opensOn }) {
            result.remote = stored.remote
            result.opensOn = stored.opensOn
        }
        if choice.takesStored(.background, own, base, stored, { $0.background == $1.background && $0.sharedImage == $1.sharedImage }) {
            result.background = stored.background
            result.sharedImage = stored.sharedImage
        }
        if choice.takesStored(.shared, own, base, stored, { $0.isShared == $1.isShared }) { result.isShared = stored.isShared }
        if choice.takesStored(.runStartupCommandsOnOpen, own, base, stored, { $0.runStartupCommandsOnOpen == $1.runStartupCommandsOnOpen }) {
            result.runStartupCommandsOnOpen = stored.runStartupCommandsOnOpen
        }
        if choice.takesStored(.notificationsMuted, own, base, stored, { $0.notificationsMuted == $1.notificationsMuted }) {
            result.notificationsMuted = stored.notificationsMuted
        }
        if choice.takesStored(.paneListExpanded, own, base, stored, { $0.paneListExpanded == $1.paneListExpanded }) {
            result.paneListExpanded = stored.paneListExpanded
        }
        result.layout = choice.layout(own.layout, base: base.layout, stored: stored.layout)

        result.approvedCommandsHash = stored.approvedCommandsHash
        result.approvedHereHash = stored.approvedHereHash
        result.lastOpenedAt = stored.lastOpenedAt
        result.modifiedAt = stored.modifiedAt
        result.sharedName = stored.sharedName
        return (result, choice.conflicts)
    }

    /// The shared image reaching this Mac changes only the stored path, which
    /// is no edit of the background. A path the draft changed is left alone.
    private func carryingArrivedImage(from base: Project, stored: Project) -> (own: Project, base: Project) {
        guard case .named(let digest, _)? = stored.sharedImage, base.sharedImage == stored.sharedImage,
              let path = stored.background?.imagePath, TerminalBackgroundImageImporter.digest(ofPath: path) == digest
        else { return (self, base) }
        var own = self
        var carried = base
        if own.sharedImage == base.sharedImage, own.background?.imagePath == base.background?.imagePath {
            own.background = own.background?.withImagePath(path)
        }
        carried.background = base.background?.withImagePath(path)
        return (own, carried)
    }
}

extension ProjectLayout {
    /// The same Splits, Pane kinds and Tab counts, and no doubt that a slot and
    /// an index name the same Tab in both. False whenever that isn't certain:
    /// two Tabs with one title and folder, a Tab whose title and folder both
    /// changed, or a title, folder, command, repository or predicate that
    /// traded places.
    func hasCertainlySameTabs(as other: ProjectLayout) -> Bool {
        guard hasSameSplits(as: other), hasSameBackgroundSlots(as: other) else { return false }
        let (mine, theirs) = (panes.flatMap(\.tabs), other.panes.flatMap(\.tabs))
        let (myPlaces, theirPlaces) = (mine.map(\.placeKey), theirs.map(\.placeKey))
        guard Set(myPlaces).count == mine.count, Set(theirPlaces).count == theirs.count else { return false }
        let replaced = zip(mine, theirs).contains { $0.titleText != $1.titleText && $0.workingDirectory != $1.workingDirectory }
        return !replaced
            && !StartupCommandText.anyMoved(from: theirPlaces, to: myPlaces)
            && !StartupCommandText.anyMoved(from: theirs.map(\.titleText), to: mine.map(\.titleText))
            && !StartupCommandText.anyMoved(from: theirs.map(\.commandText), to: mine.map(\.commandText))
            && !StartupCommandText.anyMoved(from: other.panes.map(\.repositoryPath), to: panes.map(\.repositoryPath))
            && !StartupCommandText.anyMoved(from: other.panes.map(\.logPredicate), to: panes.map(\.logPredicate))
    }

    fileprivate func hasSameSplits(as other: ProjectLayout) -> Bool {
        SessionProjectCapture.shape(of: root) == SessionProjectCapture.shape(of: other.root)
    }

    fileprivate var commandTexts: Set<String> { Set(panes.flatMap(\.tabs).compactMap(\.commandText)) }

    /// Where the user was looking isn't an edit, and neither is an image
    /// reaching this Mac.
    fileprivate func isSameDefinition(as other: ProjectLayout, ignoringSizes: Bool) -> Bool {
        definition(ignoringSizes: ignoringSizes) == other.definition(ignoringSizes: ignoringSizes)
    }

    private func definition(ignoringSizes: Bool) -> ProjectLayout {
        var copy = mappingBackgroundEntries { entry in
            guard entry.image != nil else { return entry }
            var entry = entry
            entry.background = entry.background?.withImagePath(nil)
            return entry
        }
        copy.root = copy.root.mappingPanes { _, pane in
            var pane = pane
            pane.activeTab = nil
            return pane
        }
        copy.focusedSlot = nil
        if ignoringSizes {
            copy.splitFractions = nil
            copy.preset = nil
        }
        return copy
    }

    /// Unlike `carryingTabImagePaths(from:)`, an image `stored` has no path for
    /// keeps the one it has.
    fileprivate func takingKnownImagePaths(from stored: ProjectLayout) -> ProjectLayout {
        var paths: [ProjectTabImage: String] = [:]
        for entry in stored.backgroundEntries {
            guard let image = entry.image, let path = entry.background?.imagePath, paths[image] == nil else { continue }
            paths[image] = path
        }
        return mappingBackgroundEntries { entry in
            guard let path = entry.image.flatMap({ paths[$0] }) else { return entry }
            var entry = entry
            entry.background = entry.background?.withImagePath(path)
            return entry
        }
    }
}

/// Chooses between an edited value and a stored one, given the value both
/// came from.
private struct RebaseChoice {
    var conflicts: Set<ProjectRebaseGroup> = []

    /// A nil `group` never conflicts.
    mutating func takesStored<Value>(
        _ group: ProjectRebaseGroup?, _ own: Value, _ base: Value, _ stored: Value, _ same: (Value, Value) -> Bool
    ) -> Bool {
        if same(own, base) || same(own, stored) { return true }
        if let group, !same(stored, base) { conflicts.insert(group) }
        return false
    }

    /// Parts of two layouts are combined only when every Tab is certainly the
    /// same one in all three. Otherwise one layout is taken whole, and it is a
    /// conflict when both sides changed it.
    mutating func layout(_ own: ProjectLayout, base: ProjectLayout, stored: ProjectLayout) -> ProjectLayout {
        if own.hasCertainlySameTabs(as: base), stored.hasCertainlySameTabs(as: base) {
            var parts = self
            let combined = parts.combined(own, base: base, stored: stored)
            // Two Tabs can have one command, and each side can have dropped another of them.
            if own.commandTexts.intersection(stored.commandTexts).isSubset(of: combined.commandTexts) {
                self = parts
                return combined
            }
            conflicts.insert(.layout)
            return own.takingKnownImagePaths(from: stored)
        }
        let sameSplits = own.hasSameSplits(as: base) && stored.hasSameSplits(as: base)
        func same(_ one: ProjectLayout, _ other: ProjectLayout) -> Bool { one.isSameDefinition(as: other, ignoringSizes: sameSplits) }
        let isStored = takesStored(.layout, own, base, stored, same)
        guard isStored || same(stored, base) else { return own.takingKnownImagePaths(from: stored) }
        var result = isStored ? stored : own.takingKnownImagePaths(from: stored)
        guard sameSplits else { return result }
        takeView(own, base: base, stored: stored, into: &result)
        if own.hasSameBackgroundSlots(as: base), stored.hasSameBackgroundSlots(as: base) {
            let (ownPanes, basePanes, storedPanes) = (own.panes, base.panes, stored.panes)
            result.root = result.root.mappingPanes { slot, pane in
                var pane = pane
                pane.activeTab = ownPanes[slot].activeTab == basePanes[slot].activeTab ? storedPanes[slot].activeTab : ownPanes[slot].activeTab
                return pane
            }
        }
        return result
    }

    /// The sizes, the focused Pane and the preset, which belong to the Splits.
    private mutating func takeView(_ own: ProjectLayout, base: ProjectLayout, stored: ProjectLayout, into result: inout ProjectLayout) {
        result.splitFractions = takesStored(.splitSizes, own, base, stored, { $0.splitFractions == $1.splitFractions }) ? stored.splitFractions : own.splitFractions
        result.focusedSlot = takesStored(nil, own, base, stored, { $0.focusedSlot == $1.focusedSlot }) ? stored.focusedSlot : own.focusedSlot
        result.preset = takesStored(nil, own, base, stored, { $0.preset == $1.preset }) ? stored.preset : own.preset
    }

    private mutating func combined(_ own: ProjectLayout, base: ProjectLayout, stored: ProjectLayout) -> ProjectLayout {
        var result = own
        takeView(own, base: base, stored: stored, into: &result)
        let (basePanes, storedPanes) = (base.panes, stored.panes)
        var panes = own.panes
        for slot in panes.indices {
            panes[slot] = pane(panes[slot], base: basePanes[slot], stored: storedPanes[slot], slot: slot)
        }
        result.root = own.root.withPanes(panes)
        return result
    }

    private mutating func pane(_ own: ProjectPane, base: ProjectPane, stored: ProjectPane, slot: Int) -> ProjectPane {
        var result = own
        if takesStored(.paneHidden(slot: slot), own, base, stored, { $0.isHidden == $1.isHidden }) { result.isHidden = stored.isHidden }
        if takesStored(nil, own, base, stored, { $0.activeTab == $1.activeTab }) { result.activeTab = stored.activeTab }
        if takesStored(.repository(slot: slot), own, base, stored, { $0.repositoryPath == $1.repositoryPath }) { result.repositoryPath = stored.repositoryPath }
        if takesStored(.logs(slot: slot), own, base, stored, { $0.logPredicate == $1.logPredicate && $0.logLevel == $1.logLevel }) {
            result.logPredicate = stored.logPredicate
            result.logLevel = stored.logLevel
        }
        if takesStored(.unrecognizedPane(slot: slot), own, base, stored, { $0.unrecognized == $1.unrecognized }) { result.unrecognized = stored.unrecognized }
        let entry = background(
            .paneBackground(slot: slot),
            own: ProjectBackgroundEntry(background: own.background, image: own.image),
            base: ProjectBackgroundEntry(background: base.background, image: base.image),
            stored: ProjectBackgroundEntry(background: stored.background, image: stored.image))
        result.background = entry.background
        result.image = entry.image
        for index in own.tabs.indices {
            result.tabs[index] = tab(own.tabs[index], base: base.tabs[index], stored: stored.tabs[index], slot: slot, index: index)
        }
        return result
    }

    private mutating func tab(_ own: ProjectTab, base: ProjectTab, stored: ProjectTab, slot: Int, index: Int) -> ProjectTab {
        var result = own
        if takesStored(.tabTitle(slot: slot, tab: index), own, base, stored, { $0.title == $1.title }) { result.title = stored.title }
        if takesStored(.tabFolderAndCommand(slot: slot, tab: index), own, base, stored, {
            $0.workingDirectory == $1.workingDirectory && $0.startupCommand == $1.startupCommand
        }) {
            result.workingDirectory = stored.workingDirectory
            result.startupCommand = stored.startupCommand
        }
        let entry = background(
            .tabBackground(slot: slot, tab: index),
            own: ProjectBackgroundEntry(background: own.background, image: own.image),
            base: ProjectBackgroundEntry(background: base.background, image: base.image),
            stored: ProjectBackgroundEntry(background: stored.background, image: stored.image))
        result.background = entry.background
        result.image = entry.image
        return result
    }

    /// An image with an identity is compared by it: its path is only where
    /// this Mac has it, and one that arrives is no edit.
    private mutating func background(
        _ group: ProjectRebaseGroup, own: ProjectBackgroundEntry, base: ProjectBackgroundEntry, stored: ProjectBackgroundEntry
    ) -> ProjectBackgroundEntry {
        func same(_ one: ProjectBackgroundEntry, _ other: ProjectBackgroundEntry) -> Bool {
            guard one.image == other.image else { return false }
            guard one.image != nil else { return one.background == other.background }
            return one.background?.withImagePath(nil) == other.background?.withImagePath(nil)
        }
        let isStored = takesStored(group, own, base, stored, same)
        var result = isStored ? stored : own
        guard own.image != nil, own.image == stored.image else { return result }
        if let path = stored.background?.imagePath {
            result.background = result.background?.withImagePath(path)
        } else if isStored, let path = own.background?.imagePath, path != base.background?.imagePath {
            result.background = result.background?.withImagePath(path)
        }
        return result
    }
}
