// BellFeedStore.swift

import CryptoKit
import Foundation
import Observation

extension Notification.Name {
    public static let battyToggleBellFeed = Notification.Name("co.sstools.Batty.toggleBellFeed")
    public static let battyCloseBellFeed = Notification.Name("co.sstools.Batty.closeBellFeed")
}

/// The permission prompt a Bell Feed entry shows.
public nonisolated struct PromptRef: Codable, Sendable, Hashable {
    /// The paired server whose screen shows it; nil for this Mac.
    public var pin: String?
    public var id: String
    /// The server's name when the entry was made, for when it is no longer paired.
    public var serverName: String?

    public init(pin: String?, id: String, serverName: String? = nil) {
        self.pin = pin
        self.id = id
        self.serverName = serverName
    }

    /// The same after a relaunch, so that a new notification for the prompt
    /// replaces the old one.
    public var entryID: UUID {
        let digest = SHA256.hash(data: Data("\(pin ?? "")\0\(id)".utf8))
        return digest.withUnsafeBytes { NSUUID(uuidBytes: $0.bindMemory(to: UInt8.self).baseAddress!) as UUID }
    }
}

public struct BellFeedEntry: Codable, Sendable, Hashable, Identifiable {
    public var id: UUID
    public var timestamp: Date
    public var windowID: UUID
    public var sessionID: UUID
    public var paneID: UUID
    public var tabID: UUID
    public var surfaceID: UUID
    public var message: String?
    /// AI-generated summary of the notification content. Populated
    /// asynchronously after the entry is recorded; nil until the model
    /// responds or when Foundation Models is unavailable / disabled.
    public var summary: String?
    public var seen: Bool
    /// #0298: how many raw bell/notification occurrences this entry
    /// represents. Starts at 1; `BellFeedStore.recordOrCollapse` increments
    /// it in place instead of appending a new entry when a repeat matches
    /// the collapse rule (same `tabID`, identical `message` including
    /// `nil`-vs-`nil` for bare BEL, still unseen or not come back to, within
    /// `BellFeedStore.collapseWindow`). Unread rows come back after a relaunch
    /// through `HostLayoutSnapshot.Bell`, not through this type's `Codable`,
    /// which is exercised only through raw `JSONDecoder` in tests simulating older data shapes
    /// (`BellNotificationSummaryTests.oldDataWithoutSummaryDecodesSuccessfully`)
    /// — see the custom `init(from:)` below, which defaults a missing key
    /// to 1 the same way `summary` defaults to nil, so decoding data from
    /// before this field existed doesn't throw.
    public var repeatCount: Int
    /// #0298 round 2 (review): the collapse-window anchor. Set once, at
    /// construction, to this entry's own `timestamp`, and never touched
    /// again by `recordOrCollapse` — `timestamp` itself keeps refreshing to
    /// the latest occurrence so the row still surfaces "when did this most
    /// recently happen," but the 30-minute bound is measured against this
    /// fixed point, not the sliding `timestamp`. Anchoring to `timestamp`
    /// (round 1's shape) let a chain of sub-30-minute gaps drift the row's
    /// displayed time arbitrarily far from the event that actually opened
    /// it — reviewer's repro: `8E75F975`'s real four-event chain
    /// (05:58:46 → 06:20:00 → 06:23:32 → 06:44:38) has every consecutive
    /// gap under 30 minutes but spans 45m52s end to end, which is exactly
    /// the "timestamp silently jumps forward" failure the 30-minute bound
    /// exists to prevent (see `collapseWindow`'s doc comment). Same
    /// `init(from:)` forward-compatibility treatment as `repeatCount`:
    /// missing in older-shaped data, defaults to `timestamp`.
    public var firstOccurrenceAt: Date
    /// Where the row came from. Not part of the collapse rule: a collapsed
    /// repeat keeps the existing row's source. Missing in older-shaped data,
    /// it decodes as `.bell` without a message and `.osc` with one.
    public var source: BellSource
    /// Set when the row shows a permission prompt. Such a row takes no repeat,
    /// and its message is Batty's own sentence, shown as it is.
    public var prompt: PromptRef?

    /// Sentinel `windowID`/`sessionID`/`paneID`/`tabID`/`surfaceID` for
    /// entries that don't originate from a real Terminal Session — currently
    /// only the memory-footprint warning. Fixed and never produced by
    /// `UUID()`, so `BellFeedView.pathLabel` can tell "system entry" apart
    /// from "the tab this bell came from has since closed" (which shows
    /// "(closed)"). Every routing path that resolves an entry back to a
    /// session/pane/tab (`jumpToBellEntry`, `pathLabel`) already treats an
    /// unresolvable id as a graceful no-op, so this sentinel needs no special
    /// casing anywhere except the label.
    public static let systemID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    public init(
        id: UUID = UUID(),
        timestamp: Date,
        windowID: UUID,
        sessionID: UUID,
        paneID: UUID,
        tabID: UUID,
        surfaceID: UUID,
        message: String? = nil,
        summary: String? = nil,
        seen: Bool = false,
        repeatCount: Int = 1,
        firstOccurrenceAt: Date? = nil,
        source: BellSource? = nil,
        prompt: PromptRef? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.windowID = windowID
        self.sessionID = sessionID
        self.paneID = paneID
        self.tabID = tabID
        self.surfaceID = surfaceID
        self.message = message
        self.summary = summary
        self.seen = seen
        self.repeatCount = repeatCount
        self.firstOccurrenceAt = firstOccurrenceAt ?? timestamp
        self.source = source ?? (message == nil ? .bell : .osc)
        self.prompt = prompt
    }

    private enum CodingKeys: String, CodingKey {
        case id, timestamp, windowID, sessionID, paneID, tabID, surfaceID, message, summary, seen, repeatCount, firstOccurrenceAt, source, prompt
    }

    /// Manual `Decodable` so a `repeatCount`/`firstOccurrenceAt` key missing
    /// from older-shaped data (from before #0298) defaults to 1 / `timestamp`
    /// instead of throwing `keyNotFound` — the same forward-compatibility
    /// treatment `summary` already gets via its `Optional` type. Keys not
    /// listed in `CodingKeys` (such as an older entry's `kind`) are ignored.
    /// `encode(to:)` stays compiler-synthesized: writing a custom
    /// `init(from:)` doesn't disable synthesis of the other `Codable`
    /// requirement.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        timestamp = try container.decode(Date.self, forKey: .timestamp)
        windowID = try container.decode(UUID.self, forKey: .windowID)
        sessionID = try container.decode(UUID.self, forKey: .sessionID)
        paneID = try container.decode(UUID.self, forKey: .paneID)
        tabID = try container.decode(UUID.self, forKey: .tabID)
        surfaceID = try container.decode(UUID.self, forKey: .surfaceID)
        message = try container.decodeIfPresent(String.self, forKey: .message)
        summary = try container.decodeIfPresent(String.self, forKey: .summary)
        seen = try container.decode(Bool.self, forKey: .seen)
        repeatCount = try container.decodeIfPresent(Int.self, forKey: .repeatCount) ?? 1
        firstOccurrenceAt = try container.decodeIfPresent(Date.self, forKey: .firstOccurrenceAt) ?? timestamp
        source = try container.decodeIfPresent(BellSource.self, forKey: .source) ?? (message == nil ? .bell : .osc)
        prompt = try container.decodeIfPresent(PromptRef.self, forKey: .prompt)
    }
}

extension BellFeedEntry {
    /// The row's body text: the AI summary if present, else the message,
    /// cleaned for display by `BellText.feedRowText`, and nil when that is
    /// empty (`BellFeedRow` omits the line then). A prompt's text isn't
    /// cleaned: the rules for Markdown and prefixes would change the names in it.
    var displayText: String? {
        if prompt != nil { return message.flatMap { $0.isEmpty ? nil : $0 } }
        return BellText.feedRowText(message: message, summary: summary, source: source)
    }

    /// The row's path label, shared by `BellFeedView` and the capture log.
    static func pathLabel(sessionTitle: String, paneIndex: Int, tabLabel: String) -> String {
        String(localized: "\(sessionTitle) › Pane \(paneIndex) › \(BellText.cleanTabLabel(tabLabel))")
    }
}

@Observable
@MainActor
public final class BellFeedStore {
    public static let cap: Int = 200

    /// #0298: the collapse rule's time bound. A repeat matching an existing
    /// unread entry (same `tabID`, identical `message`) collapses into it
    /// only when within this many seconds of that entry's
    /// `firstOccurrenceAt` — a fixed anchor set once when the entry is
    /// first created, not the entry's (repeatedly refreshed) `timestamp`;
    /// beyond it, the repeat posts as its own new entry instead. Chosen
    /// from the real #0297 export (`issues/0298/bell-decisions-2026-08-05.txt`):
    /// finding 5 showed an unbounded rule folding a repeat 3h48m later into
    /// a pre-midnight entry, silently jumping that row's timestamp forward
    /// four hours with no trace of the earlier event. Finding 1 showed
    /// every real repeat gap in the sample was either well under a minute
    /// or well over 30 — nothing landed near this boundary, so 30 minutes
    /// costs at most a couple of extra banners across the ~6-hour sample
    /// while eliminating the multi-hour-jump failure mode. Anchoring to
    /// `firstOccurrenceAt` rather than `timestamp` matters precisely
    /// because that failure mode isn't only reachable via one big gap: a
    /// chain of small, individually-compliant gaps can walk the same
    /// distance if the anchor is allowed to slide forward on every
    /// collapse — see `firstOccurrenceAt`'s doc comment for the real-data
    /// repro (round 2 review).
    public static let collapseWindow: TimeInterval = 30 * 60

    /// Result of `recordOrCollapse`: either a brand-new entry was appended
    /// (`recorded`), or a repeat matched an existing entry and was
    /// folded into it in place (`collapsed`) — its `repeatCount`
    /// incremented and its `timestamp` refreshed to the repeat's own,
    /// rather than a new row appended.
    public enum RecordOutcome: Equatable, Sendable {
        case recorded(BellFeedEntry)
        case collapsed(BellFeedEntry)
    }

    public internal(set) var entries: [BellFeedEntry] = [] {
        didSet { refreshAggregates() }
    }

    /// Views read these stored aggregates instead of scanning `entries`, so a
    /// Feed write that changes neither value (a collapse, a summary, a seen
    /// mark on an already-seen entry) doesn't invalidate them. Each is written
    /// only as a whole value and only when it differs.
    public private(set) var unseenCount: Int = 0
    /// Every read row: what Clear Read would remove.
    public private(set) var readCount: Int = 0

    /// The newest unread row that belongs to a Terminal Session (the system
    /// entry has nowhere to go). `entries` is newest-first.
    public var latestUnreadEntry: BellFeedEntry? {
        entries.first { !$0.seen && $0.windowID != BellFeedEntry.systemID }
    }

    private func refreshAggregates() {
        let unseen = entries.lazy.filter { !$0.seen }.count
        if unseen != unseenCount { unseenCount = unseen }
        let read = entries.count - unseen
        if read != readCount { readCount = read }
    }

    /// Entry ids that have an `event` record in the capture log (#0523), and
    /// the latest verdict given to each this launch (#0524). In-memory only:
    /// nothing reads the capture file back. Both are pruned whenever an entry
    /// leaves the feed.
    public internal(set) var capturedEntryIDs: Set<UUID> = []
    public internal(set) var ratingVerdicts: [UUID: BellRatingVerdict] = [:]

    /// Called with the ids of rows that left the Feed: Tab removal, Clear
    /// Read, a permission prompt that is gone, or cap eviction. Not called for
    /// a collapse (same row id) or `updateSummary`. Set by `AppStateStore` to
    /// cancel those rows' summarizations.
    @ObservationIgnored var onEntriesRemoved: ((Set<UUID>) -> Void)?
    /// Called with the ids of rows the user has dealt with: marked read,
    /// cleared, their Tab visited, come back to, or closed. `AppStateStore`
    /// withdraws their banners. A row the cap pushes out isn't among them,
    /// since its alert still waits, nor is a permission prompt's unread row
    /// whose Tab closes.
    @ObservationIgnored var onEntriesSettled: ((Set<UUID>) -> Void)?
    /// Called with the unread rows the cap pushed out, whose unseen counts
    /// `AppStateStore` then lowers. `onEntriesRemoved` names them too.
    @ObservationIgnored var onUnreadEvicted: (([BellFeedEntry]) -> Void)?

    /// Rows recorded as read whose Tab the user hasn't come back to since: the
    /// only read rows a repeat merges into. A row leaves the set when the user
    /// returns or marks it read, so the same text after that alerts again.
    @ObservationIgnored private var openReadIDs: Set<UUID> = []

    public init(entries: [BellFeedEntry] = []) {
        var sorted = entries.sorted { $0.timestamp > $1.timestamp }
        _ = Self.evictOverCap(&sorted)
        self.entries = sorted
        refreshAggregates()
    }

    /// Brings `entries` down to `cap`: the oldest read row goes first. With
    /// none, it is the oldest unread row of the Tab that has the most, so a
    /// Tab that rings a lot pushes out its own rows and not the one row of a
    /// Session that waits. `keeping` never goes.
    private static func evictOverCap(_ entries: inout [BellFeedEntry], keeping newID: UUID? = nil) -> [BellFeedEntry] {
        var evicted: [BellFeedEntry] = []
        while entries.count > cap {
            let candidates = entries.indices.filter { entries[$0].id != newID }
            func oldest(_ indices: [Int]) -> Int? {
                indices.min { entries[$0].timestamp < entries[$1].timestamp }
            }
            var index = oldest(candidates.filter { entries[$0].seen })
            if index == nil {
                let unreadPerTab = Dictionary(entries.lazy.filter { !$0.seen }.map { ($0.tabID, 1) }, uniquingKeysWith: +)
                let most = candidates.map { unreadPerTab[entries[$0].tabID] ?? 0 }.max()
                index = oldest(candidates.filter { unreadPerTab[entries[$0].tabID] == most })
            }
            guard let index else { break }
            evicted.append(entries.remove(at: index))
        }
        return evicted
    }

    /// Above every row that isn't newer, for an alert from the time Batty was
    /// closed. One that arrives now goes on top whatever the times say: with the
    /// Mac's clock set back, the rows there would lie in the future.
    private static func place(of entry: BellFeedEntry, in entries: [BellFeedEntry]) -> Int {
        entries.firstIndex { $0.timestamp <= entry.timestamp } ?? entries.count
    }

    @discardableResult
    public func record(_ entry: BellFeedEntry, byTime: Bool = false) -> BellFeedEntry {
        var updated = entries
        updated.insert(entry, at: byTime ? Self.place(of: entry, in: updated) : 0)
        let evicted = Self.evictOverCap(&updated, keeping: entry.id)
        entries = updated
        if entry.seen, entry.tabID != BellFeedEntry.systemID { openReadIDs.insert(entry.id) }
        if !evicted.isEmpty {
            noteRemoved(evicted)
            let unread = evicted.filter { !$0.seen }
            if !unread.isEmpty { onUnreadEvicted?(unread) }
        }
        return entry
    }

    /// Adds unread rows from before a relaunch, newest first with what is
    /// there. Returns those that are in the Feed now: the cap or a repeated id
    /// may leave some out.
    func restore(_ rows: [BellFeedEntry]) -> [BellFeedEntry] {
        var known = Set(entries.map(\.id))
        let new = rows.filter { known.insert($0.id).inserted }
        guard !new.isEmpty else { return [] }
        var updated = (entries + new).sorted { $0.timestamp > $1.timestamp }
        let evicted = Set(Self.evictOverCap(&updated).map(\.id))
        entries = updated
        return new.filter { !evicted.contains($0.id) }
    }

    private func noteRemoved(_ removed: [BellFeedEntry]) {
        let ids = Set(removed.map(\.id))
        openReadIDs.subtract(ids)
        pruneRatingState()
        onEntriesRemoved?(ids)
    }

    /// The user came back to Tab `tabID`: its read rows take no more repeats.
    /// Writes no observed state.
    func userReturned(toTabID tabID: UUID) {
        settle(Set(entries.lazy.filter { $0.tabID == tabID }.map(\.id)))
    }

    private func settle(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        openReadIDs.subtract(ids)
        onEntriesSettled?(ids)
    }

    func markCaptured(_ id: UUID) {
        if !capturedEntryIDs.contains(id) { capturedEntryIDs.insert(id) }
    }

    /// Idempotent: `ratingVerdicts[id] = verdict` is an in-place dictionary
    /// write, which notifies even when the value is unchanged.
    func setVerdict(_ verdict: BellRatingVerdict?, for id: UUID) {
        guard ratingVerdicts[id] != verdict else { return }
        ratingVerdicts[id] = verdict
    }

    func resetCaptureState() {
        if !capturedEntryIDs.isEmpty { capturedEntryIDs = [] }
        if !ratingVerdicts.isEmpty { ratingVerdicts = [:] }
    }

    private func pruneRatingState() {
        guard !capturedEntryIDs.isEmpty || !ratingVerdicts.isEmpty else { return }
        let live = Set(entries.map(\.id))
        let captured = capturedEntryIDs.intersection(live)
        if captured.count != capturedEntryIDs.count { capturedEntryIDs = captured }
        let verdicts = ratingVerdicts.filter { live.contains($0.key) }
        if verdicts.count != ratingVerdicts.count { ratingVerdicts = verdicts }
    }

    /// #0298: records `entry` unless it is a redundant repeat of an
    /// existing entry, in which case that entry absorbs it instead of a
    /// duplicate row being appended.
    ///
    /// Matching rule (the user's settled decision, see `issues/0298.md`):
    /// same `tabID` (never global — two unrelated Sessions can share
    /// identical text, e.g. two Claude Code panes both "waiting for your
    /// input"), identical `message` including `nil == nil` for bare BEL
    /// (deliberate: a bare bell carries no information beyond "it rang
    /// again," and collapsing a BEL flood is this issue's motivating case),
    /// the candidate still open (below), and within `collapseWindow` of the
    /// candidate's **`firstOccurrenceAt`** — deliberately not its current
    /// `timestamp`. Matching against `timestamp` lets the window slide
    /// forward on every collapse, so a chain of individually-compliant
    /// gaps can walk the row's displayed time arbitrarily far from the
    /// event that actually opened it; see `firstOccurrenceAt`'s doc
    /// comment for the real-data repro that round 2 review caught. Anchor
    /// fixed, `timestamp` still refreshed: the bound is measured from
    /// where the chain started, but the row still surfaces the latest
    /// occurrence. `entry.tabID == BellFeedEntry.systemID` (the #0290
    /// footprint warning) always skips collapse outright — never matches,
    /// never used as a match candidate — since a same-`tabID` rule would
    /// otherwise wrongly fold distinct footprint steps together.
    ///
    /// On a match, the existing entry is removed from its current position,
    /// `repeatCount` incremented, `timestamp` set to `entry.timestamp`
    /// (`firstOccurrenceAt` untouched), and reinserted at index 0 —
    /// "collapse it to the latest one" means the feed row moves to the top
    /// with a refreshed time, not that it stays put. `seen`, `id`, and
    /// `summary` are left untouched: the point is this is still the *same*
    /// unread thing, just rung again. With `byTime`, for an alert from while
    /// Batty was closed, the time never moves back and decides the place.
    ///
    /// Read and unread never merge with each other. An unread `entry` merges
    /// into an unread row. A read one (the front Tab, with Batty in the
    /// background) merges into a row in `openReadIDs`, so a run of the same
    /// bell gives one row and one banner until the user comes back.
    ///
    /// A row with a `prompt` never merges, or a terminal could print the same
    /// text and vanish in it.
    @discardableResult
    public func recordOrCollapse(_ entry: BellFeedEntry, byTime: Bool = false, collapseWindow: TimeInterval = collapseWindow) -> RecordOutcome {
        guard entry.tabID != BellFeedEntry.systemID else {
            return .recorded(record(entry))
        }
        guard let matchIndex = entries.firstIndex(where: { candidate in
            candidate.prompt == nil && entry.prompt == nil
                && candidate.seen == entry.seen
                && (!candidate.seen || openReadIDs.contains(candidate.id))
                && candidate.tabID == entry.tabID
                && candidate.message == entry.message
                && abs(entry.timestamp.timeIntervalSince(candidate.firstOccurrenceAt)) <= collapseWindow
        }) else {
            return .recorded(record(entry, byTime: byTime))
        }
        // One whole-array write: a remove-then-insert would pass through a
        // state without the row and flip the aggregates twice.
        var reordered = entries
        var collapsed = reordered.remove(at: matchIndex)
        collapsed.repeatCount += 1
        collapsed.timestamp = byTime ? max(collapsed.timestamp, entry.timestamp) : entry.timestamp
        reordered.insert(collapsed, at: byTime ? Self.place(of: collapsed, in: reordered) : 0)
        entries = reordered
        return .collapsed(collapsed)
    }

    public func markSeen(id: UUID) -> BellFeedEntry? {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return nil }
        settle([id])
        guard !entries[index].seen else { return entries[index] }
        entries[index].seen = true
        return entries[index]
    }

    @discardableResult
    public func markAllSeen() -> [BellFeedEntry] {
        settle(Set(entries.map(\.id)))
        let touched = entries.enumerated().compactMap { idx, entry -> BellFeedEntry? in
            guard !entry.seen else { return nil }
            entries[idx].seen = true
            return entries[idx]
        }
        return touched
    }

    /// Updates the AI summary for the entry with the given id. A no-op when
    /// the entry is not found or when `summary` is nil (preserves the existing
    /// value). This is the only sanctioned write path for async summarization.
    public func updateSummary(_ summary: String, forEntryID id: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].summary = summary
    }

    /// Changes the message and the place of one entry, in one whole-array
    /// write and only if something differs. Returns the entry as it was, whose
    /// unseen counts the caller moves, or nil when nothing changed.
    @discardableResult
    func update(id: UUID, _ change: (inout BellFeedEntry) -> Void) -> BellFeedEntry? {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return nil }
        let old = entries[index]
        var new = old
        change(&new)
        guard new != old else { return nil }
        entries[index] = new
        return old
    }

    /// The caller lowers the unseen counts of the unread ones it returns.
    @discardableResult
    func remove(ids: Set<UUID>) -> [BellFeedEntry] {
        let removed = entries.filter { ids.contains($0.id) }
        // `removeAll` writes even on no match, and an @Observable write
        // notifies (#0556).
        guard !removed.isEmpty else { return [] }
        entries.removeAll { ids.contains($0.id) }
        settle(Set(removed.map(\.id)))
        noteRemoved(removed)
        return removed
    }

    public func unseenCount(forTabID tabID: UUID) -> Int {
        entries.lazy.filter { !$0.seen && $0.tabID == tabID }.count
    }

    /// Of the rows that `removeEntries(matchingTabIDs:)` would drop.
    public func rowCounts(matchingTabIDs tabIDs: Set<UUID>) -> (total: Int, unread: Int) {
        var total = 0
        var unread = 0
        for entry in entries where entry.prompt == nil && tabIDs.contains(entry.tabID) {
            total += 1
            if !entry.seen { unread += 1 }
        }
        return (total, unread)
    }

    public func unseenCount(forPaneID paneID: UUID) -> Int {
        entries.lazy.filter { !$0.seen && $0.paneID == paneID }.count
    }

    public func unseenCount(forSessionID sessionID: UUID) -> Int {
        entries.lazy.filter { !$0.seen && $0.sessionID == sessionID }.count
    }

    /// Drops the rows of these Tabs, which were visited or are closing. A
    /// permission prompt's row stays, since the prompt still waits on its
    /// server: it leaves when the prompt is gone.
    @discardableResult
    public func removeEntries(matchingTabIDs tabIDs: Set<UUID>) -> [BellFeedEntry] {
        guard !tabIDs.isEmpty else { return [] }
        func leaves(_ entry: BellFeedEntry) -> Bool { entry.prompt == nil && tabIDs.contains(entry.tabID) }
        let removed = entries.filter(leaves)
        // `removeAll` writes even on no match, and an @Observable write
        // notifies; this runs on every terminal click (#0556).
        guard !removed.isEmpty else { return [] }
        entries.removeAll(where: leaves)
        settle(Set(removed.map(\.id)))
        noteRemoved(removed)
        return removed
    }

    /// Clear Read: drops every read row.
    @discardableResult
    public func removeReadEntries() -> [BellFeedEntry] {
        let removed = entries.filter(\.seen)
        // `removeAll` writes even on no match, and an @Observable write
        // notifies (#0556).
        guard !removed.isEmpty else { return [] }
        entries.removeAll(where: \.seen)
        settle(Set(removed.map(\.id)))
        noteRemoved(removed)
        return removed
    }
}
