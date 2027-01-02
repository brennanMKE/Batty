// AppStateStore+PromptAlerts.swift

import BattyChannelCore
import BelfryProtocol
import Foundation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "AppStateStore+PromptAlerts")

/// What the Bell Feed does with a permission prompt.
enum PromptDelivery {
    /// An unread entry, without a sound or a notification.
    case listed
    /// An entry and a notification.
    case announced
}

/// The new prompts of one snapshot, which share one notification.
@MainActor
final class PromptBatch {
    let pin: String
    /// Of their Bell Feed entries.
    let entryIDs: Set<UUID>
    /// The wait for the details, for tests to await.
    fileprivate(set) var task: Task<Void, Never>?

    init(pin: String, entryIDs: Set<UUID>) {
        self.pin = pin
        self.entryIDs = entryIDs
    }
}

/// The Bell Feed entries and notifications for macOS permission prompts on the
/// paired servers. Every write here comes from a subscription's event, the clock
/// or a user's action, never from a view body.
extension AppStateStore {
    /// How long a notification waits for the details of its prompts
    /// (`PromptAlertText.hasDetails`): the server sends them a moment later.
    static let promptDetailsWait: Duration = .seconds(4)

    /// How many of `settledPrompts` are kept, the newest.
    static let settledPromptsLimit = 1024

    /// The one place that says what a muted Session does to its prompts.
    static func promptDelivery(muted: Bool) -> PromptDelivery { muted ? .listed : .announced }

    func makePromptAlerts() -> RemotePromptAlerts {
        let alerts = RemotePromptAlerts(
            data: remoteViewData,
            clock: promptClock,
            isEnabled: { [weak self] in
                guard let self else { return false }
                return SettingsPreference.promptAlertsEnabled(flags: featureFlags, defaults: preferences, hasPairedServer: !remoteServerDirectory.servers.isEmpty)
            },
            servers: { [weak self] in self?.remoteServerDirectory.servers ?? [] },
            pins: { [weak self] in self?.remoteTerminalRegistry.pollablePins() ?? [] },
            capabilities: { [weak self] pin in self?.remoteServerDirectory.capabilities[pin] }
        )
        alerts.onPrompts = { [weak self] change, server, asOf in self?.takePrompts(change, from: server, asOf: asOf) }
        alerts.onLeft = { [weak self] pin in self?.dropPrompts(pin: pin) ?? [] }
        alerts.onChecked = { [weak self] in self?.refreshPromptEntries() }
        return alerts
    }

    /// The setting, the paired servers, their capabilities or the open Tabs may
    /// have changed. Event-origin only.
    func updatePromptAlerts() {
        guard featureFlags.promptAlerts else { return }
        promptAlerts.update()
    }

    // MARK: - Entries

    private struct PromptPlace {
        let window: WindowRuntime
        let location: WindowRuntime.BellLocation
    }

    private func takePrompts(_ change: PromptLedger.Change, from subscribed: RemoteServerRef, asOf: Date) {
        // Renamed since the subscription began.
        let server = remoteServerDirectory.servers.first { $0.pin == subscribed.pin } ?? subscribed
        let gone = Set(change.gone.map { PromptRef(pin: server.pin, id: $0).entryID })
        // Also for an entry that the Feed's limit pushed out, whose own banner nobody remembers.
        withdrawBanners(forEntryIDs: gone, evenIfForgotten: true)
        removePromptEntries(gone)
        if !change.changed.isEmpty { refreshPromptEntries() }
        let recorded = (change.returned + change.new).compactMap { recordPrompt($0, on: server, asOf: asOf) }
        let new = Set(recorded).subtracting(settledPrompts)
        if !new.isEmpty { promptBatches.append(PromptBatch(pin: server.pin, entryIDs: new)) }
        settlePromptBatches()
    }

    /// The id of the entry, or nil when the prompt has one already.
    @discardableResult
    private func recordPrompt(_ prompt: PermissionPrompt, on server: RemoteServerRef, asOf: Date) -> UUID? {
        let ref = PromptRef(pin: server.pin, id: prompt.id, serverName: promptServerName(server))
        guard !bellFeed.entries.contains(where: { $0.id == ref.entryID }) else { return nil }
        let place = promptPlace(of: prompt, pin: server.pin, current: nil)
        // By the server's clock, whatever this Mac's says.
        let age = max(0, asOf.timeIntervalSince(prompt.firstSeenAt))
        let system = BellFeedEntry.systemID
        var entry = BellFeedEntry(id: ref.entryID, timestamp: promptClock.now.addingTimeInterval(-age), windowID: system, sessionID: system,
                                  paneID: system, tabID: system, surfaceID: system,
                                  message: promptText(prompt, on: server, hasTab: place != nil), source: .remote, prompt: ref)
        Self.put(&entry, at: place)
        bellFeed.record(entry, byTime: true)
        place.map { $0.window.propagateUnseenForced(at: $0.location) }
        settleIfMuted(entry.id, at: place)
        return entry.id
    }

    /// Makes the text and the place of every prompt's entry again. One that
    /// left the Feed stays away. None is put on a Tab that is `closing`.
    private func refreshPromptEntries(closing: Set<UUID> = []) {
        let servers = Dictionary(remoteServerDirectory.servers.map { ($0.pin, $0) }, uniquingKeysWith: { first, _ in first })
        for entry in bellFeed.entries {
            guard let ref = entry.prompt, let server = ref.pin.flatMap({ servers[$0] }),
                  let prompt = promptAlerts.prompt(pin: server.pin, id: ref.id) else { continue }
            refreshPromptEntry(entry, prompt, on: server, closing: closing)
        }
    }

    /// Moves the prompts' entries off Tabs that are closing and still in the
    /// model, read or unread as they are: to another Tab of the terminal, else
    /// to the server.
    func movePromptEntries(offClosing tabIDs: Set<UUID>) {
        func areThere() -> [BellFeedEntry] { bellFeed.entries.filter { $0.prompt != nil && tabIDs.contains($0.tabID) } }
        guard !areThere().isEmpty else { return }
        refreshPromptEntries(closing: tabIDs)
        // Of a server or a prompt that Batty no longer knows. No entry may point to a closed Tab.
        removePromptEntries(Set(areThere().map(\.id)))
    }

    private func refreshPromptEntry(_ entry: BellFeedEntry, _ prompt: PermissionPrompt, on server: RemoteServerRef, closing: Set<UUID>) {
        let place = promptPlace(of: prompt, pin: server.pin, current: entry.tabID, closing: closing)
        if place?.location.session.id != entry.sessionID { settleIfMuted(entry.id, at: place) }
        var new = entry
        new.message = promptText(prompt, on: server, hasTab: place != nil)
        Self.put(&new, at: place)
        guard let old = bellFeed.update(id: entry.id, { $0 = new }), !old.seen,
              (old.sessionID, old.paneID, old.tabID) != (new.sessionID, new.paneID, new.tabID) else { return }
        for window in windows { window.decrementUnseen(for: old) }
        place.map { $0.window.propagateUnseenForced(at: $0.location) }
    }

    /// An entry that is listed silently never rings later, also when its
    /// Session is unmuted.
    private func settleIfMuted(_ id: UUID, at place: PromptPlace?) {
        guard let place, Self.promptDelivery(muted: place.location.session.notificationsMuted) == .listed else { return }
        settlePrompts([id])
    }

    private func settlePrompts(_ ids: [UUID]) {
        let new = ids.filter { !settledPrompts.contains($0) }
        settledPrompts = (settledPrompts + new).suffix(Self.settledPromptsLimit)
    }

    private func removePromptEntries(_ ids: Set<UUID>) {
        for entry in bellFeed.remove(ids: ids) where !entry.seen {
            for window in windows { window.decrementUnseen(for: entry) }
        }
    }

    /// Nobody will hear any more when the prompts of this server are gone.
    private func dropPrompts(pin: String) -> Set<String> {
        for batch in promptBatches where batch.pin == pin { batch.task?.cancel() }
        promptBatches.removeAll { $0.pin == pin }
        let entries = bellFeed.entries.filter { $0.prompt?.pin == pin }
        removePromptEntries(Set(entries.map(\.id)))
        return Set(entries.lazy.filter { !$0.seen }.compactMap(\.prompt?.id))
    }

    /// The Tab that shows the prompt's terminal; nil when none does, and the
    /// entry belongs to the server. With several, the one the entry is on
    /// keeps it, else the one in control gets it. A Tab that is `closing`
    /// doesn't count.
    private func promptPlace(of prompt: PermissionPrompt, pin: String, current: UUID?, closing: Set<UUID> = []) -> PromptPlace? {
        // Only this origin comes with a proven terminal.
        guard prompt.origin == .thisServer, let terminalID = prompt.terminalID else { return nil }
        let tabs = remoteCLIOpenTabs().filter { $0.pin == pin && $0.terminalID == terminalID && !closing.contains($0.tabID) }
        guard let tabID = (tabs.first { $0.tabID == current } ?? tabs.first(where: \.isController) ?? tabs.first)?.tabID,
              let window = window(holdingTab: tabID), let location = window.locate(tabID: tabID) else { return nil }
        return PromptPlace(window: window, location: location)
    }

    private static func put(_ entry: inout BellFeedEntry, at place: PromptPlace?) {
        entry.windowID = place?.window.id.value ?? BellFeedEntry.systemID
        entry.sessionID = place?.location.session.id ?? BellFeedEntry.systemID
        entry.paneID = place?.location.pane.id ?? BellFeedEntry.systemID
        entry.tabID = place?.location.tab.id ?? BellFeedEntry.systemID
        entry.surfaceID = entry.tabID
    }

    private func promptText(_ prompt: PermissionPrompt, on server: RemoteServerRef, hasTab: Bool) -> String {
        PromptAlertText.text(for: prompt, confidence: .init(prompt.confidence), reason: .init(promptAlerts.reason(pin: server.pin)),
                             server: promptServerName(server), hasTab: hasTab)
    }

    /// A server may have suggested its own name when it was paired.
    func promptServerName(_ server: RemoteServerRef) -> String {
        let name = ChannelText.clean(server.name)
        return name.isEmpty ? String(server.pin.prefix(8)) : name
    }

    // MARK: - Notifications

    /// Sends the notification of each batch whose details are there, and lets
    /// the others wait for them.
    private func settlePromptBatches() {
        for batch in promptBatches {
            let waiting = waitingPrompts(of: batch)
            let isReady = waiting.allSatisfy { entry in
                guard let ref = entry.prompt, let prompt = ref.pin.flatMap({ promptAlerts.prompt(pin: $0, id: ref.id) }) else { return true }
                return PromptAlertText.hasDetails(prompt, confidence: .init(prompt.confidence))
            }
            if isReady {
                batch.task?.cancel()
                finish(batch)
            } else if batch.task == nil {
                batch.task = Task { [weak self, weak batch, promptClock] in
                    await promptClock.sleepStrictly(for: Self.promptDetailsWait)
                    guard !Task.isCancelled, let self, let batch else { return }
                    finish(batch)
                }
            }
        }
    }

    /// Those that are still open, that the user hasn't read and that weren't
    /// listed silently meanwhile.
    private func waitingPrompts(of batch: PromptBatch) -> [BellFeedEntry] {
        bellFeed.entries.filter { batch.entryIDs.contains($0.id) && !$0.seen && !settledPrompts.contains($0.id) }
    }

    private func finish(_ batch: PromptBatch) {
        promptBatches.removeAll { $0 === batch }
        let waiting = waitingPrompts(of: batch)
        settlePrompts(waiting.map(\.id))
        let entries = waiting.filter { entry in
            let session = window(holdingTab: entry.tabID)?.locate(tabID: entry.tabID)?.session
            return Self.promptDelivery(muted: session?.notificationsMuted ?? false) == .announced
        }
        guard let newest = entries.max(by: { $0.timestamp < $1.timestamp }) else { return }
        logger.notice("one notification for \(entries.count, privacy: .public) permission prompts")
        let server = remoteServerDirectory.servers.first { $0.pin == batch.pin }.map(promptServerName) ?? newest.prompt?.serverName ?? "Batty"
        if entries.count > 1 {
            // The same after a relaunch, so that it replaces this one. No prompt's id has a comma.
            let ids = entries.compactMap(\.prompt?.id).sorted().joined(separator: ",")
            postPromptSummary(of: entries, newest: newest, body: Self.promptsMessage(count: entries.count, server: server),
                              id: PromptRef(pin: batch.pin, id: ids).entryID)
        } else if newest.tabID == BellFeedEntry.systemID {
            postBannerWithoutTab(for: newest, title: server)
        } else {
            postOwnBanner(for: newest)
        }
    }

    static func promptsMessage(count: Int, server: String, bundle: Bundle = .main, locale: Locale = .autoupdatingCurrent) -> String {
        String(localized: "\(count) permission prompts wait on \(server).", bundle: bundle, locale: locale)
    }
}
