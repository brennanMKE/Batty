// RunTabPairing.swift

import Foundation

/// The Tabs of a Session on a running Project that no place in the saved
/// Project is known for: what runs decides which Tabs there are. An Update
/// combines the Session with the saved Project by place, so without this a Tab
/// could be taken for a saved one that isn't running.
struct UnplacedRunTabs: Equatable {
    /// By the Tab's number in the captured layout: whether the user added it to
    /// the running Project, so that it is certainly no saved one.
    var isAdded: [Int: Bool]

    /// Whether combining the three layouts may give an edit of one of these
    /// Tabs to a saved Tab that isn't it, or the reverse. Then the user is
    /// asked instead. `base` is what the Session showed before the edits. Where
    /// a Tab and the saved one at its place are the same in everything, there
    /// is nothing to mix up.
    func mayMispair(_ own: ProjectLayout, base: ProjectLayout, stored: ProjectLayout) -> Bool {
        // Otherwise the saved Tabs weren't edited in place, and nothing is
        // combined by place.
        guard !isAdded.isEmpty, stored.hasCertainlySameTabs(as: base),
              !own.isSameDefinition(as: base), !own.isSameDefinition(as: stored) else { return false }
        let (mine, before, now) = (own.panes.flatMap(\.tabs), base.panes.flatMap(\.tabs), stored.panes.flatMap(\.tabs))
        let isInPlace = own.hasCertainlySameTabs(as: base)
        return before.indices.contains { place in
            guard !before[place].isSameContent(as: now[place]) else { return false }
            return isAdded.contains { index, isAdded in
                guard mine.indices.contains(index) else { return false }
                // Moved, it is found by its name and folder.
                let isAffected = isInPlace
                    ? index == place && !mine[place].isSameContent(as: before[place])
                    : mine[index].placeKey == before[place].placeKey
                return isAffected && (isAdded || Self.counterpart(of: place, in: before, now) != place)
            }
        }
    }

    /// The saved Tab that certainly is `before[place]`: the only one with its
    /// name, or without names the only one with its folder and command.
    private static func counterpart(of place: Int, in before: [ProjectTab], _ now: [ProjectTab]) -> Int? {
        func isLike(_ tab: ProjectTab) -> Bool {
            let wanted = before[place]
            guard tab.titleText == wanted.titleText else { return false }
            return wanted.titleText != nil || (wanted.commandText != nil && tab.commandText == wanted.commandText && tab.workingDirectory == wanted.workingDirectory)
        }
        let places = now.indices.filter { isLike(now[$0]) }
        return before.filter(isLike).count == 1 && places.count == 1 ? places[0] : nil
    }
}

extension ProjectTab {
    /// The same name, folder, command and look. Where this Mac keeps an image
    /// is no difference.
    func isSameContent(as other: ProjectTab) -> Bool {
        isSamePlace(as: other) && commandText == other.commandText
            && ProjectBackgroundEntry(background: background, image: image).isSameLook(as: ProjectBackgroundEntry(background: other.background, image: other.image))
    }
}

extension ProjectBackgroundEntry {
    func isSameLook(as other: ProjectBackgroundEntry) -> Bool {
        guard image == other.image else { return false }
        return image == nil ? background == other.background : background?.withImagePath(nil) == other.background?.withImagePath(nil)
    }
}
