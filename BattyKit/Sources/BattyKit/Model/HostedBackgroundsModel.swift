// HostedBackgroundsModel.swift

import Foundation
import Observation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "HostedBackgroundsModel")

/// A hosted image's identity: its resolved full-size URL.
nonisolated struct HostedImageKey: Hashable, Sendable {
    let url: URL

    init(_ image: HostedBackgroundImage) { url = image.full }
    init(url: URL) { self.url = url }
}

nonisolated enum HostedFetchState: Equatable, Sendable {
    case fetching
    case failed(String)
}

nonisolated enum HostedCatalogProblem: Equatable, Sendable {
    case offlineShowingCache(String)
    case offlineNoCache(String)
    case invalid(String)
    case fetchFailed(String)
}

nonisolated struct HostedCatalogState: Equatable, Sendable, Identifiable {
    let url: URL
    let isBuiltIn: Bool
    var catalog: BackgroundCatalog?
    var isChecking = false
    var problem: HostedCatalogProblem?
    var lastChecked: Date?
    var failingSince: Date?

    var id: URL { url }
    var host: String { url.host ?? url.absoluteString }
    var content: HostedCatalogContent { HostedCatalogContent(url: url, catalog: catalog, problem: problem) }

    static let unreachableAfter: TimeInterval = 7 * 24 * 60 * 60

    /// Only a fetch failure counts, never an invalid body, and by elapsed time
    /// so repeated Check Now clicks can't trip it.
    func unreachableSince(now: Date) -> Date? {
        guard let failingSince, now.timeIntervalSince(failingSince) >= Self.unreachableAfter else { return nil }
        switch problem {
        case .offlineShowingCache, .offlineNoCache, .fetchFailed: return failingSince
        case .invalid, nil: return nil
        }
    }
}

/// What Background Sets shows of a catalog: none of a check's own bookkeeping,
/// so a check that finds the same catalog changes nothing here.
nonisolated struct HostedCatalogContent: Equatable, Sendable, Identifiable {
    let url: URL
    var catalog: BackgroundCatalog?
    var problem: HostedCatalogProblem?

    var id: URL { url }
}

/// What a hosted-background model needs from outside, so tests pass their own.
struct HostedBackgroundsDependencies {
    var fetcher: BackgroundCatalogFetching
    var cacheRoot: URL
    var temporaryRoot: URL
    var clock: SchedulingClock
    /// How long after a check Browse may check again.
    var checkInterval: TimeInterval = HostedBackgroundsModel.refreshInterval
}

/// The Background Sets tab. The built-in catalog is not fetched before
/// `browseAppeared`. A full-size image comes only from `select`. Every write follows a user action or an
/// `await`, and writes only on change.
@MainActor
@Observable
final class HostedBackgroundsModel {
    nonisolated static let refreshInterval: TimeInterval = 5 * 60
    static let maxConcurrentFetches = 2

    private(set) var catalogs: [HostedCatalogState] = []
    /// `catalogs` without the check state, written only when that changes.
    /// Background Sets reads this, so a check's start, finish and timestamps
    /// don't invalidate its grids.
    private(set) var contents: [HostedCatalogContent] = []
    private(set) var fetches: [HostedImageKey: HostedFetchState] = [:]
    private(set) var available: Set<HostedImageKey> = []
    /// In the order added. Written only by `addCatalog` and `removeCatalog`.
    private(set) var userCatalogURLs: [URL]
    private(set) var isAddingCatalog = false
    /// Written only by `refreshAll`.
    private(set) var isRefreshingAll = false

    @ObservationIgnored let store: HostedImageStore
    @ObservationIgnored let cache: BackgroundCatalogCache
    @ObservationIgnored let thumbnails: HostedThumbnailLoader
    @ObservationIgnored private let fetcher: BackgroundCatalogFetching
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored let clock: SchedulingClock
    @ObservationIgnored private let checkInterval: TimeInterval
    @ObservationIgnored private var running: [HostedImageKey: (id: UUID, task: Task<String?, Never>)] = [:]
    @ObservationIgnored private var lastRefresh: [URL: Date] = [:]
    @ObservationIgnored private var refreshing: [URL: Task<Void, Never>] = [:]
    @ObservationIgnored private var activeFetches = 0
    @ObservationIgnored private var fetchWaiters: [(key: HostedImageKey, continuation: CheckedContinuation<Bool, Never>)] = []
    @ObservationIgnored private var pickGeneration = 0
    /// `ownsFetch` is false when the pick joined a fetch something else started,
    /// so superseding the pick leaves that fetch running.
    @ObservationIgnored private var pendingPick: (key: HostedImageKey, ownsFetch: Bool)?
    /// Test seam: a fetch is waiting for a free slot.
    @ObservationIgnored var onFetchQueued: ((HostedImageKey) -> Void)?
    /// Test seam: `removeCatalog` has dropped the URL and is about to wait
    /// for a refresh still running.
    @ObservationIgnored var onCatalogForgotten: ((URL) -> Void)?

    init(imageDirectory: URL, dependencies: HostedBackgroundsDependencies, defaults: UserDefaults) {
        self.fetcher = dependencies.fetcher
        self.cache = BackgroundCatalogCache(root: dependencies.cacheRoot)
        self.store = HostedImageStore(directory: imageDirectory, fetcher: dependencies.fetcher, temporaryRoot: dependencies.temporaryRoot)
        self.thumbnails = HostedThumbnailLoader(fetcher: dependencies.fetcher, cache: cache)
        self.defaults = defaults
        self.clock = dependencies.clock
        self.checkInterval = dependencies.checkInterval
        self.userCatalogURLs = SettingsPreference.resolvedBackgroundCatalogURLs(defaults: defaults)
    }

    var catalogURLs: [URL] { [BackgroundCatalog.builtInURL] + userCatalogURLs }

    /// The built-in catalog waits for the first Browse; a user URL was asked for.
    var scheduledCatalogURLs: [URL] {
        hasBrowsed ? catalogURLs : userCatalogURLs
    }

    /// One per catalog, built-in first, including ones not loaded yet.
    var catalogRows: [HostedCatalogState] {
        catalogURLs.map { url in
            state(url) ?? HostedCatalogState(url: url, isBuiltIn: url == BackgroundCatalog.builtInURL)
        }
    }

    nonisolated var imageDirectory: URL { store.directory }

    var hasBrowsed: Bool { SettingsPreference.resolvedBackgroundCatalogsBrowsed(defaults: defaults) }

    /// Runs only from the Background Sets view's `.task`.
    func browseAppeared() async {
        BackgroundImagesDiagnostics.shared.record("Background Sets appeared")
        SettingsPreference.markBackgroundCatalogsBrowsed(defaults: defaults)
        await loadCachedStates()
        await refreshDue(catalogURLs)
        await reconcileAvailability()
    }

    /// `batty background list` and `project create`/`edit`: cached copies,
    /// then a check of the due catalogs. Unlike `browseAppeared` it never
    /// marks Browse as opened, so the built-in catalog is not fetched before
    /// the user's first Browse.
    func catalogsForCLI() async {
        await loadCachedStates()
        await refreshDue(catalogURLs)
        await reconcileAvailability()
    }

    /// A loaded image by set name and title, both case-insensitive and exact. Names copied from the
    /// catalog file itself match too, so they are cleaned as the parser cleans them.
    func hostedImage(set: String, title: String) -> CLIOutcome<HostedBackgroundImage> {
        let set = BackgroundCatalogParser.plainText(set), title = BackgroundCatalogParser.plainText(title)
        let sets = catalogs.compactMap(\.catalog).flatMap(\.sets).filter { $0.name.lowercased() == set.lowercased() }
        guard !sets.isEmpty else {
            let names = catalogs.compactMap(\.catalog).flatMap(\.sets).map(\.name)
            return .failure("no Background Set named \"\(set)\"" + (names.isEmpty ? "; open Background Sets in Batty once to load them" : "; sets: " + names.joined(separator: ", ")))
        }
        let matches = sets.flatMap(\.images).filter { $0.title.lowercased() == title.lowercased() }
        switch matches.count {
        case 1:
            return .success(matches[0])
        case 0:
            return .failure("no image titled \"\(title)\" in \"\(set)\"; titles: " + sets.flatMap(\.images).map(\.title).joined(separator: ", "))
        default:
            return .failure("more than one image is titled \"\(title)\" in \"\(set)\"; use --background-id with one of " + matches.map(\.full.absoluteString).joined(separator: ", "))
        }
    }

    struct ImageOnThisMac: Equatable {
        let set: String
        let image: HostedBackgroundImage
        let digest: String
    }

    /// The built-in catalog's pictures whose full copy is on this Mac, in the catalog's order. For
    /// programs in remote terminals: it reads what is loaded and the small records file, and never
    /// loads, checks or fetches anything. Pictures of catalogs the user added are left out.
    func builtInImagesOnThisMac() -> [ImageOnThisMac] {
        guard let catalog = catalogs.first(where: \.isBuiltIn)?.catalog else { return [] }
        let digests = Dictionary(HostedImageStore.records(in: imageDirectory).map { ($0.url, $0.digest) }) { $1 }
        return catalog.sets.flatMap { set in
            set.images.compactMap { image in
                guard let digest = digests[image.full], TerminalBackgroundImageImporter.isDigest(digest),
                      FileManager.default.fileExists(atPath: imageDirectory.appendingPathComponent(digest).path)
                else { return nil }
                return ImageOnThisMac(set: set.name, image: image, digest: digest)
            }
        }
    }

    struct BuiltInImage: Equatable {
        let set: String
        let image: HostedBackgroundImage
    }

    /// One picture of the loaded built-in catalog by set and title, both case-insensitive,
    /// downloaded or not. Nil when none or more than one has those names. Loads nothing.
    func builtInImage(set: String, title: String) -> BuiltInImage? {
        let set = BackgroundCatalogParser.plainText(set), title = BackgroundCatalogParser.plainText(title)
        let sets = catalogs.first(where: \.isBuiltIn)?.catalog?.sets.filter { $0.name.lowercased() == set.lowercased() } ?? []
        let matches = sets.flatMap { set in
            set.images.filter { $0.title.lowercased() == title.lowercased() }.map { BuiltInImage(set: set.name, image: $0) }
        }
        return matches.count == 1 ? matches[0] : nil
    }

    /// The pictures of the loaded built-in catalog that a program may name, in its order, downloaded
    /// or not. Nil when none is loaded, or before the user's first Browse. Loads nothing. A catalog
    /// may give a picture an address on another host; those are left out, because the question
    /// promises a download from Batty's own.
    func builtInPictures() -> [BuiltInImage]? {
        guard hasBrowsed, let catalog = catalogs.first(where: \.isBuiltIn)?.catalog else { return nil }
        return catalog.sets.flatMap { set in
            set.images.filter { $0.full.host == BackgroundCatalog.builtInURL.host }.map { BuiltInImage(set: set.name, image: $0) }
        }
    }

    enum BuiltInLookup: Equatable {
        case found(BuiltInImage), unknownSet, unknownImage, notLoaded
    }

    /// One of `builtInPictures` for a program's request, which is told which name is wrong. The
    /// names are cleaned and matched as in `builtInImage`. It never tells whether the picture is
    /// downloaded, and a set of a catalog the user added is as unknown as one that doesn't exist.
    func lookUpBuiltIn(set: String, title: String) -> BuiltInLookup {
        guard let pictures = builtInPictures() else { return .notLoaded }
        let set = BackgroundCatalogParser.plainText(set), title = BackgroundCatalogParser.plainText(title)
        let inSet = pictures.filter { $0.set.lowercased() == set.lowercased() }
        guard !inSet.isEmpty else { return .unknownSet }
        let matches = inSet.filter { $0.image.title.lowercased() == title.lowercased() }
        return matches.count == 1 ? .found(matches[0]) : .unknownImage
    }

    /// `builtInImage` with its full copy on this Mac, downloaded if it isn't here yet. For a
    /// program's request, after the user's click. Like `project create`, it checks a catalog that
    /// lacks the picture when a check is due, and never fetches the built-in catalog before the
    /// user's first Browse. `path` is nil when the download failed.
    func fetchBuiltInImage(set: String, title: String) async -> (found: BuiltInImage, path: String?)? {
        if builtInImage(set: set, title: title) == nil {
            await loadCachedStates()
            if builtInImage(set: set, title: title) == nil { await refreshDue([BackgroundCatalog.builtInURL]) }
        }
        guard let found = builtInImage(set: set, title: title) else { return nil }
        return (found, await select(found.image).value)
    }

    /// A loaded image by its full-size URL. Only a URL from a loaded
    /// catalog is accepted, so the CLI never downloads an arbitrary URL.
    func hostedImage(id: String) -> CLIOutcome<HostedBackgroundImage> {
        if let image = catalogs.compactMap(\.catalog).flatMap(\.allImages).first(where: { $0.full.absoluteString == id }) {
            return .success(image)
        }
        return .failure("no Background Sets image has the id \"\(id)\"; run `batty background list` to see the ids")
    }

    var isCheckingAny: Bool {
        isRefreshingAll || catalogs.contains(where: \.isChecking)
    }

    /// The Refresh button: every catalog, ignoring the throttle.
    func refreshAll() async {
        guard !isRefreshingAll else { return }
        BackgroundImagesDiagnostics.shared.record("Refresh")
        isRefreshingAll = true
        defer { isRefreshingAll = false }
        for url in catalogURLs { await refresh(url) }
        await reconcileAvailability()
    }

    /// A check in the future counts as due, so moving the clock back can't
    /// silence checks.
    nonisolated static func isCheckDue(lastCheck: Date?, now: Date, interval: TimeInterval = refreshInterval) -> Bool {
        guard let lastCheck else { return true }
        if now < lastCheck { return true }
        return now.timeIntervalSince(lastCheck) >= interval
    }

    private func lastCheck(_ url: URL) -> Date? {
        [lastRefresh[url], state(url)?.lastChecked].compactMap { $0 }.max()
    }

    private func refreshDue(_ urls: [URL]) async {
        let now = clock.now
        for url in urls where Self.isCheckDue(lastCheck: lastCheck(url), now: now, interval: checkInterval) {
            await refresh(url)
        }
    }

    /// Settings' `.task`: cached copies and check state only, no network.
    func loadCatalogRows() async {
        await loadCachedStates()
    }

    private func loadCachedStates() async {
        for url in catalogURLs where state(url) == nil {
            let cached = await cache.cachedCatalog(for: url)
            let checks = await cache.state(for: url)
            if state(url) == nil {
                update(url) {
                    $0.catalog = cached?.catalog
                    $0.lastChecked = checks.lastChecked
                    $0.failingSince = checks.failingSince
                }
            }
        }
    }

    /// `loadCachedStates` for the built-in catalog only, without an `await`, so that answering a
    /// program's request is one step. No network, and nothing before the user's first Browse. It
    /// writes observed state: call it from a request, never from a view.
    func loadBuiltInFromDisk() {
        let url = BackgroundCatalog.builtInURL
        guard hasBrowsed, state(url) == nil else { return }
        let cached = cache.readCatalog(for: url)
        let checks = cached?.state ?? cache.readState(for: url)
        update(url) {
            $0.catalog = cached?.catalog
            $0.lastChecked = checks.lastChecked
            $0.failingSince = checks.failingSince
        }
    }

    /// Validates, fetches once and parses before anything is saved. Doesn't
    /// mark Browse as opened.
    func addCatalog(_ text: String) async -> Result<URL, BackgroundCatalogURLRefusal> {
        let url: URL
        switch BackgroundCatalogURLs.normalize(text) {
        case .success(let normalized): url = normalized
        case .failure(let refusal): return .failure(refusal)
        }
        if let refusal = addRefusal(for: url) { return .failure(refusal) }
        guard !isAddingCatalog else { return .failure(.fetch("Another catalog is being added")) }
        isAddingCatalog = true
        defer { isAddingCatalog = false }

        let host = url.host ?? url.absoluteString
        let response: HostedFetchResponse
        do {
            response = try await fetcher.fetch(HostedFetchRequest(
                url: url,
                byteLimit: Int64(BackgroundCatalogLimits.catalogBytes),
                timeout: BackgroundCatalogLimits.catalogTimeout
            ), progress: nil)
        } catch {
            return .failure(.fetch(error.message(host: host)))
        }
        let body = response.body ?? Data()
        let catalog: BackgroundCatalog
        do {
            catalog = try BackgroundCatalogParser.parse(body, catalogURL: url)
        } catch {
            return .failure(.fetch(error.message))
        }
        if let refusal = addRefusal(for: url) { return .failure(refusal) }

        let now = clock.now
        await cache.store(body: body, validators: HostedValidators(etag: response.etag, lastModified: response.lastModified), for: url, at: now)
        userCatalogURLs.append(url)
        SettingsPreference.setBackgroundCatalogURLs(userCatalogURLs, defaults: defaults)
        update(url) {
            $0.catalog = catalog
            $0.lastChecked = now
            $0.failingSince = nil
            $0.problem = nil
        }
        lastRefresh[url] = now
        logger.info("added a background catalog")
        return .success(url)
    }

    private func addRefusal(for url: URL) -> BackgroundCatalogURLRefusal? {
        if catalogURLs.contains(url) { return .duplicate }
        if userCatalogURLs.count >= BackgroundCatalogURLs.maxUserCatalogs { return .tooMany }
        return nil
    }

    /// Hosted copy files and every use's own copy stay; only this catalog's
    /// records, cache and row go.
    func removeCatalog(_ url: URL) async {
        guard url != BackgroundCatalog.builtInURL, userCatalogURLs.contains(url) else { return }
        // First, so no refresh or `update` still running can bring it back.
        userCatalogURLs.removeAll { $0 == url }
        SettingsPreference.setBackgroundCatalogURLs(userCatalogURLs, defaults: defaults)
        onCatalogForgotten?(url)
        if let running = refreshing[url] { await running.value }

        var removedImages = Set(await catalog(for: url)?.allImages.map(\.full) ?? [])
        for other in catalogURLs {
            for image in await catalog(for: other)?.allImages ?? [] { removedImages.remove(image.full) }
        }
        await store.removeRecords(for: removedImages)
        await cache.removeAll(for: url)
        lastRefresh[url] = nil
        setCatalogs(catalogs.filter { $0.url != url })
        await reconcileAvailability()
    }

    private func catalog(for url: URL) async -> BackgroundCatalog? {
        if let held = state(url)?.catalog { return held }
        return await cache.cachedCatalog(for: url)?.catalog
    }

    /// Settings' Check Now. The built-in catalog is never fetched before the
    /// first Browse, which Help and the privacy page promise.
    func canCheckNow(_ state: HostedCatalogState) -> Bool {
        !state.isChecking && (!state.isBuiltIn || hasBrowsed)
    }

    /// The banner's Retry, and the hook a scheduled refresh calls. One per catalog at a time.
    func refresh(_ url: URL) async {
        if url == BackgroundCatalog.builtInURL, !hasBrowsed { return }
        if let running = refreshing[url] {
            await running.value
            return
        }
        let task = Task { await performRefresh(url) }
        refreshing[url] = task
        await task.value
        refreshing[url] = nil
    }

    private func performRefresh(_ url: URL) async {
        lastRefresh[url] = clock.now
        if state(url) == nil {
            let cached = await cache.cachedCatalog(for: url)
            update(url) { $0.catalog = cached?.catalog }
        }
        BackgroundImagesDiagnostics.shared.record("catalog check")
        update(url) { $0.isChecking = true }
        let validators = await cache.state(for: url)
        let hasCopy = state(url)?.catalog != nil
        let request = HostedFetchRequest(
            url: url,
            etag: hasCopy ? validators.etag : nil,
            lastModified: hasCopy ? validators.lastModified : nil,
            byteLimit: Int64(BackgroundCatalogLimits.catalogBytes),
            timeout: BackgroundCatalogLimits.catalogTimeout
        )
        let host = url.host ?? url.absoluteString
        let response: HostedFetchResponse
        do {
            response = try await fetcher.fetch(request, progress: nil)
        } catch {
            guard catalogURLs.contains(url) else { return }
            let message = error.message(host: host)
            await cache.markChecked(for: url, at: clock.now, error: message)
            await loadChecks(url)
            let problem: HostedCatalogProblem
            switch error {
            case .unreachable, .timedOut:
                problem = hasCopy ? .offlineShowingCache(host) : .offlineNoCache(host)
            default:
                problem = .fetchFailed(message)
            }
            update(url) { $0.isChecking = false; $0.problem = problem }
            return
        }
        // A catalog removed while this fetch ran must leave no cache behind.
        guard catalogURLs.contains(url) else { return }
        if response.status == 304 {
            await cache.markChecked(for: url, at: clock.now, error: nil)
            await loadChecks(url)
            update(url) { $0.isChecking = false; $0.problem = nil }
            return
        }
        let body = response.body ?? Data()
        do {
            let catalog = try BackgroundCatalogParser.parse(body, catalogURL: url)
            await cache.store(body: body, validators: HostedValidators(etag: response.etag, lastModified: response.lastModified), for: url, at: clock.now)
            await loadChecks(url)
            update(url) { $0.catalog = catalog; $0.isChecking = false; $0.problem = nil }
        } catch {
            await cache.markChecked(for: url, at: clock.now, error: error.message)
            await loadChecks(url)
            update(url) { $0.isChecking = false; $0.problem = .invalid(error.message) }
        }
    }

    private func loadChecks(_ url: URL) async {
        let checks = await cache.state(for: url)
        update(url) {
            $0.lastChecked = checks.lastChecked
            $0.failingSince = checks.failingSince
        }
    }

    /// Returns the local path once the full-size copy is held, or nil after a
    /// failure or cancellation. Selecting a key already fetching returns its
    /// task, unless that task was cancelled: then a new fetch starts once the
    /// cancelled one has unwound, so the two never overlap.
    @discardableResult
    func select(_ image: HostedBackgroundImage) -> Task<String?, Never> {
        let key = HostedImageKey(image)
        let previous = running[key]?.task
        if let previous, !previous.isCancelled { return previous }
        let id = UUID()
        let task = Task<String?, Never> { [weak self] in
            _ = await previous?.value
            guard let self else { return nil }
            return await self.runSelect(image, key: key, id: id)
        }
        running[key] = (id, task)
        return task
    }

    private func isFetching(_ key: HostedImageKey) -> Bool {
        guard let task = running[key]?.task else { return false }
        return !task.isCancelled
    }

    private func runSelect(_ image: HostedBackgroundImage, key: HostedImageKey, id: UUID) async -> String? {
        defer { if running[key]?.id == id { running[key] = nil } }
        guard !Task.isCancelled else {
            setFetch(key, nil)
            return nil
        }
        if let path = await store.localPath(for: image) {
            setFetch(key, nil)
            insertAvailable(key)
            return path
        }
        setFetch(key, .fetching)
        guard await acquireFetchSlot(for: key) else {
            setFetch(key, nil)
            return nil
        }
        defer { releaseFetchSlot() }
        guard !Task.isCancelled else {
            setFetch(key, nil)
            return nil
        }
        do {
            let path = try await store.fetch(image)
            setFetch(key, nil)
            insertAvailable(key)
            return path
        } catch {
            if error == .fetch(.cancelled) || Task.isCancelled {
                setFetch(key, nil)
            } else {
                logger.error("hosted image fetch failed: \(String(describing: error), privacy: .public)")
                setFetch(key, .failed(error.message(host: key.url.host ?? "")))
            }
            return nil
        }
    }

    func cancelFetch(_ key: HostedImageKey) {
        running[key]?.task.cancel()
        if let index = fetchWaiters.firstIndex(where: { $0.key == key }) {
            fetchWaiters.remove(at: index).continuation.resume(returning: false)
        }
    }

    func cancelAllFetches() {
        for entry in running.values { entry.task.cancel() }
        let waiters = fetchWaiters
        fetchWaiters.removeAll()
        for waiter in waiters { waiter.continuation.resume(returning: false) }
    }

    /// A Choose… sheet's pick: `onPicked` runs only if this is still the
    /// sheet's latest pick when the fetch finishes. A later pick of a different
    /// image, or `supersedePicks`, drops it and cancels its fetch, unless the
    /// pick joined a fetch something else started.
    @discardableResult
    func pick(_ image: HostedBackgroundImage, onPicked: @escaping @MainActor (String) -> Void) -> Task<Void, Never> {
        let key = HostedImageKey(image)
        let ownsFetch: Bool
        if let pendingPick, pendingPick.key == key {
            ownsFetch = pendingPick.ownsFetch || !isFetching(key)
        } else {
            releasePendingPick()
            ownsFetch = !isFetching(key)
        }
        pickGeneration += 1
        let generation = pickGeneration
        pendingPick = (key, ownsFetch)
        let fetch = select(image)
        return Task { [weak self] in
            let path = await fetch.value
            guard let self, generation == self.pickGeneration else { return }
            self.pendingPick = nil
            guard let path else { return }
            onPicked(path)
        }
    }

    /// A click on a cell in a Choose… sheet. A click on the image the sheet's
    /// pending pick is still downloading cancels that pick instead (a fetch it
    /// joined keeps running for whoever started it), unless it is a double
    /// click, which joins the download. Returns nil when it cancelled.
    @discardableResult
    func pickOrCancel(
        _ image: HostedBackgroundImage,
        clickCount: Int = 1,
        onPicked: @escaping @MainActor (String) -> Void
    ) -> Task<Void, Never>? {
        let key = HostedImageKey(image)
        // `fetches[key]` stays `.fetching` until a cancelled fetch unwinds, so
        // only a live task counts; a click in that window picks afresh.
        let click = BackgroundPickerClick.resolve(
            clickCount: clickCount,
            isDownloadingPendingPick: pendingPick?.key == key && isFetching(key)
        )
        if click == .cancelDownload {
            supersedePicks()
            return nil
        }
        // A double click on the downloading pick joins its fetch, and only the
        // newest callback delivers.
        return pick(image, onPicked: onPicked)
    }

    /// The sheet picked something else, was cancelled or went away: no
    /// earlier hosted pick may deliver, and a fetch it started stops.
    func supersedePicks() {
        pickGeneration += 1
        releasePendingPick()
    }

    private func releasePendingPick() {
        if let pendingPick, pendingPick.ownsFetch { cancelFetch(pendingPick.key) }
        pendingPick = nil
    }

    func reconcileAvailability() async {
        var found = Set<HostedImageKey>()
        for state in catalogs {
            for image in state.catalog?.allImages ?? [] where await store.localPath(for: image) != nil {
                found.insert(HostedImageKey(image))
            }
        }
        if found != available {
            BackgroundImagesDiagnostics.shared.record("download state")
            available = found
        }
    }

    func thumbnail(for image: HostedBackgroundImage, catalogURL: URL) async -> BackgroundImageThumbnail {
        let thumbnail = await thumbnails.thumbnail(for: image, catalogURL: catalogURL)
        BackgroundImagesDiagnostics.shared.record("thumbnail load")
        return thumbnail
    }

    /// False when `cancelFetch` takes the key out of the queue before a slot frees.
    private func acquireFetchSlot(for key: HostedImageKey) async -> Bool {
        if activeFetches < Self.maxConcurrentFetches {
            activeFetches += 1
            return true
        }
        if Task.isCancelled { return false }
        return await withCheckedContinuation {
            fetchWaiters.append((key, $0))
            onFetchQueued?(key)
        }
    }

    /// Hands the slot straight to the next waiter, so `activeFetches` stays counted.
    private func releaseFetchSlot() {
        if fetchWaiters.isEmpty {
            activeFetches -= 1
        } else {
            fetchWaiters.removeFirst().continuation.resume(returning: true)
        }
    }

    private func state(_ url: URL) -> HostedCatalogState? {
        catalogs.first { $0.url == url }
    }

    private func update(_ url: URL, _ change: (inout HostedCatalogState) -> Void) {
        let order = catalogURLs
        guard order.contains(url) else { return }
        var list = catalogs
        if let index = list.firstIndex(where: { $0.url == url }) {
            change(&list[index])
        } else {
            var fresh = HostedCatalogState(url: url, isBuiltIn: url == BackgroundCatalog.builtInURL)
            change(&fresh)
            list.append(fresh)
        }
        list.sort { (order.firstIndex(of: $0.url) ?? .max) < (order.firstIndex(of: $1.url) ?? .max) }
        setCatalogs(list)
    }

    private func setCatalogs(_ list: [HostedCatalogState]) {
        if list != catalogs { catalogs = list }
        let content = list.map(\.content)
        if content != contents {
            BackgroundImagesDiagnostics.shared.record("catalog contents write")
            contents = content
        }
    }

    private func setFetch(_ key: HostedImageKey, _ value: HostedFetchState?) {
        if fetches[key] != value {
            BackgroundImagesDiagnostics.shared.record("download state")
            fetches[key] = value
        }
    }

    private func insertAvailable(_ key: HostedImageKey) {
        if !available.contains(key) {
            BackgroundImagesDiagnostics.shared.record("download state")
            available.insert(key)
        }
    }
}
