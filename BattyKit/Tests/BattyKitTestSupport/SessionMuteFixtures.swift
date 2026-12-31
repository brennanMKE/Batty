// SessionMuteFixtures.swift

import Foundation
@testable import BattyKit

@MainActor
final class SpyBellNotifier: BellNotifying {
    private(set) var postedEntries: [BellFeedEntry] = []
    private(set) var postedPlaySoundFlags: [Bool] = []
    private(set) var postedBanners: [BellBannerText] = []
    /// The ids of each `withdraw` call.
    private(set) var withdrawn: [[UUID]] = []

    private(set) var summaries: [(body: String, newest: BellFeedEntry, id: UUID)] = []

    func withdraw(entryIDs: [UUID]) { withdrawn.append(entryIDs) }

    func postMissedSummary(_ body: String, newest: BellFeedEntry, id: UUID) { summaries.append((body, newest, id)) }

    func post(for entry: BellFeedEntry, banner: BellBannerText, playSound: Bool) {
        postedEntries.append(entry)
        postedBanners.append(banner)
        postedPlaySoundFlags.append(playSound)
    }
}
