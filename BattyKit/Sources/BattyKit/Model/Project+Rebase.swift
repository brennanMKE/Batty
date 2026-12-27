// Project+Rebase.swift

import Foundation

/// A part of a Project that a rebase takes whole, from the draft or from what
/// is stored.
enum ProjectRebaseGroup: Hashable {
    case name, root, color, symbol, theme, remote, background
    case shared, runStartupCommandsOnOpen, notificationsMuted, paneListExpanded
    /// The whole layout, when it isn't certain which Tab is which.
    case layout
    case paneHidden(slot: Int)
    case repository(slot: Int)
    case logs(slot: Int)
    case unrecognizedPane(slot: Int)
    case paneBackground(slot: Int)
    case tabTitle(slot: Int, tab: Int)
    /// One group: a command must never run in a folder it wasn't saved with.
    case tabFolderAndCommand(slot: Int, tab: Int)
    case tabBackground(slot: Int, tab: Int)

    /// Whether the group names a place in the layout.
    var isInLayout: Bool {
        switch self {
        case .paneHidden, .repository, .logs, .unrecognizedPane, .paneBackground, .tabTitle, .tabFolderAndCommand, .tabBackground: true
        case .name, .root, .color, .symbol, .theme, .remote, .background, .shared, .runStartupCommandsOnOpen, .notificationsMuted,
             .paneListExpanded, .layout: false
        }
    }

    /// Every group outside the layout.
    static let outsideLayout: [ProjectRebaseGroup] = [
        .name, .root, .color, .symbol, .theme, .remote, .background, .shared, .runStartupCommandsOnOpen, .notificationsMuted, .paneListExpanded,
    ]
}

extension Set<ProjectRebaseGroup> {
    /// The same conflicts after the layout changed from `old` to `new`. One in a
    /// Tab follows that Tab if its title and folder name it certainly in both.
    /// Otherwise, and for one in a Pane, the place says nothing any more, and
    /// the whole layout is in conflict.
    func following(_ old: ProjectLayout, to new: ProjectLayout) -> Set<ProjectRebaseGroup> {
        guard contains(where: \.isInLayout), !new.keepsTabs(of: old) else { return self }
        func place(of slot: Int, _ index: Int) -> (slot: Int, tab: Int)? {
            let panes = old.panes
            guard panes.indices.contains(slot), panes[slot].tabs.indices.contains(index) else { return nil }
            let key = panes[slot].tabs[index].placeKey
            guard panes.flatMap(\.tabs).filter({ $0.placeKey == key }).count == 1 else { return nil }
            var places: [(slot: Int, tab: Int)] = []
            for (newSlot, pane) in new.panes.enumerated() {
                for (newIndex, tab) in pane.tabs.enumerated() where tab.placeKey == key { places.append((newSlot, newIndex)) }
            }
            return places.count == 1 ? places[0] : nil
        }
        return Set(map { group in
            switch group {
            case .tabTitle(let slot, let tab): place(of: slot, tab).map { .tabTitle(slot: $0.slot, tab: $0.tab) } ?? .layout
            case .tabFolderAndCommand(let slot, let tab): place(of: slot, tab).map { .tabFolderAndCommand(slot: $0.slot, tab: $0.tab) } ?? .layout
            case .tabBackground(let slot, let tab): place(of: slot, tab).map { .tabBackground(slot: $0.slot, tab: $0.tab) } ?? .layout
            default: group.isInLayout ? .layout : group
            }
        })
    }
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

        // A number that only this Mac put after a shared name is nobody's change.
        let isRenamed = (stored.sharedName ?? stored.name) != (base.sharedName ?? base.name)
        if choice.takesStored(isRenamed ? .name : nil, own, base, stored, { $0.name == $1.name }) { result.name = stored.name }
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

    /// The groups of `groups` in which this Project still differs from
    /// `stored`. A place in the layout counts only while every Tab is certainly
    /// the same one; otherwise the question is about the whole layout. Sizes,
    /// focus and active Tabs are never a difference.
    func groups(_ groups: Set<ProjectRebaseGroup>, stillDifferingFrom stored: Project) -> Set<ProjectRebaseGroup> {
        let sameTabs = layout.hasCertainlySameTabs(as: stored.layout)
        return Set(groups.map { $0.isInLayout && !sameTabs ? .layout : $0 }).filter { taking([$0], from: stored).isDifferent(from: self) }
    }

    /// Whether anything but device state differs. An image with an identity is
    /// compared by it, so one that only reached this Mac is no difference.
    func isDifferent(from other: Project) -> Bool {
        let imageArrived = isShowingSharedImage && other.isShowingSharedImage && sharedImage == other.sharedImage
        func definition(_ project: Project) -> Project {
            var copy = project
            copy.approvedCommandsHash = nil
            copy.approvedHereHash = nil
            copy.lastOpenedAt = nil
            copy.modifiedAt = nil
            copy.sharedName = nil
            copy.layout = ProjectLayout(root: .pane(.terminal()))
            if imageArrived { copy.background = copy.background?.withImagePath(nil) }
            return copy
        }
        return definition(self) != definition(other) || !layout.isSameDefinition(as: other.layout)
    }

    /// The stored path is the shared image's own, or that image hasn't arrived.
    private var isShowingSharedImage: Bool {
        guard case .named(let digest, _)? = sharedImage else { return false }
        guard let path = background?.imagePath else { return true }
        return TerminalBackgroundImageImporter.digest(ofPath: path) == digest
    }

    /// This Project with `groups` as they are in `stored`.
    func taking(_ groups: Set<ProjectRebaseGroup>, from stored: Project) -> Project {
        var result = self
        var panes = layout.panes
        let storedPanes = stored.layout.panes
        func edit(_ slot: Int, _ change: (inout ProjectPane, ProjectPane) -> Void) {
            guard panes.indices.contains(slot), storedPanes.indices.contains(slot) else { return }
            change(&panes[slot], storedPanes[slot])
        }
        func editTab(_ slot: Int, _ index: Int, _ change: (inout ProjectTab, ProjectTab) -> Void) {
            edit(slot) { pane, storedPane in
                guard pane.tabs.indices.contains(index), storedPane.tabs.indices.contains(index) else { return }
                change(&pane.tabs[index], storedPane.tabs[index])
            }
        }
        for group in groups {
            switch group {
            case .name: result.name = stored.name
            case .root: result.rootPath = stored.rootPath
            case .color: (result.color, result.customColorHex) = (stored.color, stored.customColorHex)
            case .symbol: (result.symbol, result.customSymbolName) = (stored.symbol, stored.customSymbolName)
            case .theme: result.theme = stored.theme
            case .remote: (result.remote, result.opensOn) = (stored.remote, stored.opensOn)
            case .background: (result.background, result.sharedImage) = (stored.background, stored.sharedImage)
            case .shared: result.isShared = stored.isShared
            case .runStartupCommandsOnOpen: result.runStartupCommandsOnOpen = stored.runStartupCommandsOnOpen
            case .notificationsMuted: result.notificationsMuted = stored.notificationsMuted
            case .paneListExpanded: result.paneListExpanded = stored.paneListExpanded
            case .layout: break
            case .paneHidden(let slot): edit(slot) { $0.isHidden = $1.isHidden }
            case .repository(let slot): edit(slot) { $0.repositoryPath = $1.repositoryPath }
            case .logs(let slot): edit(slot) { ($0.logPredicate, $0.logLevel) = ($1.logPredicate, $1.logLevel) }
            case .unrecognizedPane(let slot): edit(slot) { $0.unrecognized = $1.unrecognized }
            case .paneBackground(let slot): edit(slot) { ($0.background, $0.image) = ($1.background, $1.image) }
            case .tabTitle(let slot, let tab): editTab(slot, tab) { $0.title = $1.title }
            case .tabFolderAndCommand(let slot, let tab):
                editTab(slot, tab) { ($0.workingDirectory, $0.startupCommand) = ($1.workingDirectory, $1.startupCommand) }
            case .tabBackground(let slot, let tab): editTab(slot, tab) { ($0.background, $0.image) = ($1.background, $1.image) }
            }
        }
        result.layout.root = layout.root.withPanes(panes)
        if groups.contains(.layout) { result.layout = stored.layout }
        return result
    }

    /// The shared image reaching this Mac changes only the stored path, which
    /// is no edit of the background. A path the draft changed is left alone.
    /// The same goes for a stored image that alone was replaced or removed:
    /// the draft's opacity or fit is another matter.
    private func carryingArrivedImage(from base: Project, stored: Project) -> (own: Project, base: Project) {
        if let before = base.background, before.withImagePath(nil) == stored.background?.withImagePath(nil) {
            var own = self
            var carried = base
            (carried.background, carried.sharedImage) = (stored.background, stored.sharedImage)
            if let background, sharedImage == base.sharedImage, background.imagePath == before.imagePath {
                own.background = background.withImagePath(stored.background?.imagePath)
                own.sharedImage = stored.sharedImage
                return (own, carried)
            }
            if background == nil, stored.background?.imagePath == nil { return (self, carried) }
        }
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

extension Project {
    /// This Project, captured from a Session whose base is `base`, without the
    /// differences that no user made: a capture is never exactly what was
    /// saved. Only for comparing. Where `stored` is still as in `base`, the
    /// capture is left as it is.
    ///
    /// - A field with a capture note couldn't be captured, so it says nothing.
    /// - Sizes move with the Window.
    /// - `isFresh`, while nothing was edited since the capture: a Session's
    ///   startup commands are never edited in it, and one that follows a
    ///   change of the Project, or was given a new background with it, didn't
    ///   get that from the user.
    func withoutCaptureNoise(notes: Set<ProjectEditorField>, isFresh: Bool, base: Project, stored: Project) -> Project {
        var result = self
        if notes.contains(.background), !stored.taking([.background], from: base).isSame(as: stored) {
            (result.background, result.sharedImage) = (base.background, base.sharedImage)
        }
        if layout.hasSameSplits(as: base.layout), base.layout.splitFractions != stored.layout.splitFractions, layout.hasNearlySameSizes(as: base.layout) {
            result.layout.splitFractions = base.layout.splitFractions
        }
        guard !stored.layout.isSameDefinition(as: base.layout) else { return result }
        if layout.hasSameArrangement(as: base.layout) {
            let before = base.layout.panes
            result.layout.root = result.layout.root.mappingPanes { slot, pane in
                var pane = pane
                if notes.contains(.repository(slot: slot)) { pane.repositoryPath = before[slot].repositoryPath }
                if notes.contains(.paneBackground(slot: slot)) { (pane.background, pane.image) = (before[slot].background, before[slot].image) }
                for index in pane.tabs.indices {
                    let tab = before[slot].tabs[index]
                    if notes.contains(.tabDirectory(slot: slot, tab: index)) { pane.tabs[index].workingDirectory = tab.workingDirectory }
                    if notes.contains(.tabBackground(slot: slot, tab: index)) {
                        (pane.tabs[index].background, pane.tabs[index].image) = (tab.background, tab.image)
                    }
                }
                return pane
            }
        }
        guard isFresh else { return result }
        let inBase = result.layout.counterparts(in: base.layout), inStored = result.layout.counterparts(in: stored.layout)
        let (basePanes, storedPanes) = (base.layout.panes, stored.layout.panes)
        let slotsAreSame = result.layout.hasSameArrangement(as: base.layout) && result.layout.hasSameArrangement(as: stored.layout)
        func isSame(_ one: ProjectBackgroundEntry, _ other: ProjectBackgroundEntry) -> Bool {
            one.image == other.image && one.background?.withImagePath(nil) == other.background?.withImagePath(nil)
                && (one.image != nil || one.background == other.background)
        }
        var place = 0
        result.layout.root = result.layout.root.mappingPanes { slot, pane in
            var pane = pane
            if slotsAreSame, isSame(
                ProjectBackgroundEntry(background: pane.background, image: pane.image),
                ProjectBackgroundEntry(background: storedPanes[slot].background, image: storedPanes[slot].image)) {
                (pane.background, pane.image) = (basePanes[slot].background, basePanes[slot].image)
            }
            for index in pane.tabs.indices {
                defer { place += 1 }
                guard let before = inBase[place] else { continue }
                pane.tabs[index].startupCommand = before.startupCommand
                guard let now = inStored[place] else { continue }
                let tab = pane.tabs[index]
                if isSame(ProjectBackgroundEntry(background: tab.background, image: tab.image), ProjectBackgroundEntry(background: now.background, image: now.image)) {
                    (pane.tabs[index].background, pane.tabs[index].image) = (before.background, before.image)
                }
            }
            return pane
        }
        return result
    }

    /// This Project's layout, a Session's base, with the folders of `captured`,
    /// measured from another root, where both lead to the same place: the
    /// Session didn't change those. Only where `stored` has another folder now.
    func layoutMeasured(like captured: Project, where stored: ProjectLayout) -> ProjectLayout {
        guard rootPath != captured.rootPath, !opensRemotely, !captured.opensRemotely,
              layout.hasSameArrangement(as: captured.layout), layout.hasSameArrangement(as: stored) else { return layout }
        let (own, now) = (captured.layout.panes, stored.panes)
        var result = layout
        result.root = layout.root.mappingPanes { slot, pane in
            var pane = pane
            for index in pane.tabs.indices {
                let (before, folder) = (pane.tabs[index].workingDirectory, own[slot].tabs[index].workingDirectory)
                guard now[slot].tabs[index].workingDirectory != before, let place = resolvedPath(before), place == captured.resolvedPath(folder) else { continue }
                pane.tabs[index].workingDirectory = folder
            }
            return pane
        }
        return result
    }

    private func isSame(as other: Project) -> Bool { !isDifferent(from: other) }
}

extension ProjectLayout {
    func hasSameArrangement(as other: ProjectLayout) -> Bool { hasSameSplits(as: other) && hasSameBackgroundSlots(as: other) }

    /// For each Tab, in order, the one of `other` that is certainly the same:
    /// found once in both by title and folder, or at the same place when every
    /// Tab is in its place and no command moved. Nil in doubt.
    fileprivate func counterparts(in other: ProjectLayout) -> [ProjectTab?] {
        let (mine, theirs) = (panes.flatMap(\.tabs), other.panes.flatMap(\.tabs))
        let (keys, otherKeys) = (mine.map(\.placeKey), theirs.map(\.placeKey))
        let inPlace = hasSameArrangement(as: other) && keys == otherKeys
            && !StartupCommandText.anyMoved(from: theirs.map(\.commandText), to: mine.map(\.commandText))
        return mine.indices.map { index in
            if inPlace { return theirs[index] }
            guard keys.filter({ $0 == keys[index] }).count == 1 else { return nil }
            let places = otherKeys.indices.filter { otherKeys[$0] == keys[index] }
            return places.count == 1 ? theirs[places[0]] : nil
        }
    }

    /// This layout, a Session's base, with each startup command that the
    /// Session, captured as `captured`, already has as `stored` has it: it was
    /// given that one with a change of the Project. Whatever is made of a wrong
    /// match, a captured folder keeps the command it was captured with.
    func takingGivenCommands(of captured: ProjectLayout, from stored: ProjectLayout) -> ProjectLayout {
        let (before, own) = (panes.flatMap(\.tabs), captured.panes.flatMap(\.tabs))
        let now = hasCertainlySameTabs(as: stored) ? stored.panes.flatMap(\.tabs) : counterparts(in: stored)
        let isInPlace = hasSameArrangement(as: captured)
        func match(_ index: Int) -> ProjectTab? {
            if isInPlace { return own[index] }
            // The shell may have changed folder, so the title alone counts.
            guard let title = before[index].titleText, before.filter({ $0.titleText == title }).count == 1 else { return nil }
            let found = own.filter { $0.titleText == title }
            return found.count == 1 ? found[0] : nil
        }
        var place = 0
        return mappingTabs { tab in
            defer { place += 1 }
            guard let given = now[place], let mine = match(place), mine.commandText == given.commandText else { return tab }
            var tab = tab
            tab.startupCommand = given.startupCommand
            return tab
        }
    }

    /// This layout, captured from a Session, with the startup command that `stored` has for each Tab
    /// that is certainly the same and has none here: a running Project that was started without its
    /// commands, or whose server doesn't name them to this Mac, doesn't say that they were removed.
    func takingMissingCommands(from stored: ProjectLayout) -> ProjectLayout {
        let (theirs, present) = (counterparts(in: stored), commandTexts)
        var place = 0
        return mappingTabs { tab in
            defer { place += 1 }
            guard tab.commandText == nil, let command = theirs[place]?.commandText, !present.contains(command) else { return tab }
            var tab = tab
            tab.startupCommand = theirs[place]?.startupCommand
            return tab
        }
    }

    /// Sizes that differ by no more than a Window's size and the Panes' minimum
    /// widths move them. No sizes are equal ones.
    fileprivate func hasNearlySameSizes(as other: ProjectLayout) -> Bool {
        func sizes(_ layout: ProjectLayout) -> [[Double]]? {
            if layout.splitFractions == nil { return layout.splitShape.map { Array(repeating: 1 / Double($0), count: $0) } }
            return layout.validFractions()
        }
        guard let mine = sizes(self), let theirs = sizes(other), mine.map(\.count) == theirs.map(\.count) else { return false }
        return zip(mine.joined(), theirs.joined()).allSatisfy { abs($0 - $1) <= 0.02 + 1e-9 }
    }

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

    /// Whether a slot and an index mean the same as in `other`, which this
    /// layout was made from: the Tabs are certainly the same, or nothing about
    /// a Pane or Tab changed at all.
    func keepsTabs(of other: ProjectLayout) -> Bool {
        hasCertainlySameTabs(as: other) || isSameDefinition(as: other)
    }

    fileprivate func hasSameSplits(as other: ProjectLayout) -> Bool {
        SessionProjectCapture.shape(of: root) == SessionProjectCapture.shape(of: other.root)
    }

    fileprivate var commandTexts: Set<String> { Set(panes.flatMap(\.tabs).compactMap(\.commandText)) }

    /// Where the user was looking isn't an edit, and neither are the sizes,
    /// which a Session nearly always has its own of, or an image reaching this
    /// Mac.
    func isSameDefinition(as other: ProjectLayout) -> Bool { definition == other.definition }

    private var definition: ProjectLayout {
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
        copy.splitFractions = nil
        copy.preset = nil
        return copy
    }

    /// Unlike `carryingTabImagePaths(from:)`, an image `stored` has no path for
    /// keeps the one it has.
    func takingKnownImagePaths(from stored: ProjectLayout) -> ProjectLayout {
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
    /// same one in all three, or when one side edited Tabs in place that are
    /// certainly still in the other's new arrangement. Otherwise one layout is
    /// taken whole, and it is a conflict when both sides changed it.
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
        func same(_ one: ProjectLayout, _ other: ProjectLayout) -> Bool { one.isSameDefinition(as: other) }
        let isStored = same(own, base) || same(own, stored)
        guard isStored || same(stored, base) else {
            if let moved = Self.moving(editsOf: own, from: base, into: stored) ?? Self.moving(editsOf: stored, from: base, into: own),
               own.commandTexts.intersection(stored.commandTexts).isSubset(of: moved.commandTexts) {
                return moved.takingKnownImagePaths(from: stored)
            }
            conflicts.insert(.layout)
            return own.takingKnownImagePaths(from: stored)
        }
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

    /// `arrangement` with the Tabs that `edited` changed in place, each put on
    /// the one Tab there that still is what it was in `base`. Nil when that
    /// isn't certain for every one of them, or when more than Tabs was edited.
    private static func moving(editsOf edited: ProjectLayout, from base: ProjectLayout, into arrangement: ProjectLayout) -> ProjectLayout? {
        guard edited.hasCertainlySameTabs(as: base) else { return nil }
        func withoutTabs(_ layout: ProjectLayout) -> ProjectLayout { layout.mappingTabs { _ in ProjectTab() } }
        guard withoutTabs(edited).isSameDefinition(as: withoutTabs(base)) else { return nil }
        func key(_ tab: ProjectTab) -> ProjectTab {
            var tab = tab
            if tab.image != nil { tab.background = tab.background?.withImagePath(nil) }
            return tab
        }
        let places = arrangement.panes.flatMap(\.tabs).map(\.placeKey)
        var edits: [String: (before: ProjectTab, after: ProjectTab)] = [:]
        for (before, after) in zip(base.panes.flatMap(\.tabs), edited.panes.flatMap(\.tabs)) where key(before) != key(after) {
            guard places.filter({ $0 == before.placeKey }).count == 1 else { return nil }
            edits[before.placeKey] = (before, after)
        }
        var isCertain = true
        let result = arrangement.mappingTabs { tab in
            guard let edit = edits[tab.placeKey] else { return tab }
            if key(tab) != key(edit.before) { isCertain = false }
            return edit.after
        }
        let resultPlaces = result.panes.flatMap(\.tabs).map(\.placeKey)
        // An edited Tab that now looks like another could be taken for it later.
        guard isCertain, !edits.values.contains(where: { edit in resultPlaces.filter { $0 == edit.after.placeKey }.count > 1 }) else { return nil }
        return result
    }

    /// The sizes, the focused Pane and the preset, which belong to the Splits.
    /// They never conflict.
    private mutating func takeView(_ own: ProjectLayout, base: ProjectLayout, stored: ProjectLayout, into result: inout ProjectLayout) {
        result.splitFractions = takesStored(nil, own, base, stored, { $0.splitFractions == $1.splitFractions }) ? stored.splitFractions : own.splitFractions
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
